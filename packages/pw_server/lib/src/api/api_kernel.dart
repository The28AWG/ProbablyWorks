import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_rate_limiter.dart';
import 'package:pw_server/src/api/api_token.dart';
import 'package:pw_server/src/api/client_handoff.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/companion_upload.dart';
import 'package:pw_server/src/api/device_pairing.dart';
import 'package:pw_server/src/api/draft_presence.dart';
import 'package:pw_server/src/api/guest_handoff.dart';
import 'package:pw_server/src/api/run_control.dart';
import 'package:pw_server/src/api/sse_replay.dart';
import 'package:pw_server/src/web/static_web.dart';

/// Общее состояние HTTP API: сессии, журнал SSE и ответы, нужные всем доменам.
///
/// Маршруты получают ядро и не ходят друг к другу. Доменные помощники и
/// жизненный цикл лежат в `support/`, а здесь остаются общие зависимости,
/// авторизация, лимиты, журнал и сборка ответов.
final class ApiKernel {
  ApiKernel(
    this.kBackend,
    this.kToken, {
    InternetAddress? address,
    this.kPort = 7787,
    ChatApi? chat,
    this.dataApi,
    HostsApi? hosts,
    ProjectsApi? projects,
    this.settingsApi,
    this.mcpApi,
    this.pluginApi,
    this.securityAuditApi,
    this.pushApi,
    this.speechApi,
    this.accessLog,
    this.web,
    this.allowedOrigins = const {},
    this.requireSession = true,
    this.maxConcurrentRequests = 32,
    this.requestTimeout = const Duration(minutes: 5),
    this.speechHelloTimeout = const Duration(seconds: 5),
    this.speechIdleTimeout = const Duration(seconds: 20),
    ApiRateLimiter? rateLimiter,
    ClientSessionRegistry? clientSessions,
    ClientHandoffRegistry? handoffs,
    DeviceRequestService? deviceRequests,
    CompanionUploadRegistry? companionUploads,
    CompanionUploadStore? companionUploadStore,
    GuestHandoffRegistry? guestHandoffs,
    RunControlRegistry? runControls,
    this.companionBaseUrl,
    this.localBootstrapToken,
    this.clientDevices,
    this.devicePush,
    this.devicePushApi,
    this.domainChanges,
    DevicePairingService? pairing,
    String? instanceId,
  }) : kAddress = address ?? InternetAddress.loopbackIPv4,
       kChatApi = chat,
       kHostsApi = hosts,
       kProjectsApi = projects,
       kRateLimiter = rateLimiter ?? ApiRateLimiter(),
       kClientSessions = clientSessions ?? ClientSessionRegistry(),
       kHandoffs = handoffs ?? ClientHandoffRegistry(),
       kDeviceRequests = deviceRequests ?? DeviceRequestService(),
       kOwnsDeviceRequests = deviceRequests == null,
       kCompanionUploads = companionUploads ?? CompanionUploadRegistry(),
       kCompanionStore = companionUploadStore ?? MemoryCompanionUploadStore(),
       kGuestHandoffs = guestHandoffs ?? GuestHandoffRegistry(),
       kRunControls = runControls ?? RunControlRegistry(),
       kPairing = pairing ?? DevicePairingService(),
       kJournal = SseEventJournal(),
       instanceId = instanceId ?? ApiTokenStore.generateApiToken(),
       assert(maxConcurrentRequests > 0),
       assert(requestTimeout > Duration.zero);

  static const kMaxBodyBytes = 8 << 20;
  static const kEventHeartbeat = Duration(seconds: 15);

  /// Предел одного ввода в PTY. Клавиатурный ввод и вставка много меньше;
  /// ограничение не даёт забить очередь сервера одной огромной строкой.
  static const kMaxTerminalInputBytes = 64 << 10;

  /// Сколько чатов переносить вместе с рабочей областью.
  ///
  /// Ограничение не даёт одному запросу прочитать сотни чатов и раздуть
  /// событие. Десятка хватает для реального контекста работы.
  static const kMaxWorkspaceChats = 12;

  /// Сколько символов надиктованного текста принимает одно окно.
  ///
  /// Ограничение защищает черновик и контекст модели от случайно включённой
  /// длинной диктовки. Двадцать тысяч символов — это несколько страниц.
  static const kCompanionMaxTextChars = 20000;

  /// Сколько чатов можно открыть одному окну deposit.
  ///
  /// Список нужен для выбора на телефоне, а не для навигации по всей истории:
  /// длинный список раздувает страницу и расширяет область записи ссылки.
  static const kCompanionMaxTargets = 20;

  /// Сколько последних сообщений отдаётся гостевому экрану.
  ///
  /// Телевизор или чужой браузер не должен скачивать всю переписку за год:
  /// для «продолжить с этого места» достаточно недавнего контекста.
  static const kGuestMaxMessages = 200;

  /// Версия протокола клиентских сессий. Одна на рукопожатие и проверку
  /// демона, чтобы клиент и сервер не разошлись в допущении.
  static const clientProtocol = 1;

  final AgentApi kBackend;
  final ChatApi? kChatApi;
  final DataApi? dataApi;
  final HostsApi? kHostsApi;
  final ProjectsApi? kProjectsApi;
  final AgentSettingsApi? settingsApi;
  final McpApi? mcpApi;
  final PluginApi? pluginApi;
  final SecurityAuditApi? securityAuditApi;
  final PushApi? pushApi;

  /// Локальное распознавание речи. null — сервер собран без диктовки
  /// (узкие тесты и старые сборки): маршрут отвечает `unsupported`.
  final SpeechApi? speechApi;

  /// Долгоживущий реестр устройств.
  ///
  /// `null` в узких тестах сервера: сессии и присутствие работают как раньше,
  /// а имя устройства остаётся подсказкой из заголовков.
  final ClientDeviceStore? clientDevices;

  /// Адресные push-настройки устройств.
  ///
  /// `null` в узких тестах сервера и старой сборке: снимок устройств не несёт
  /// push-поля, а маршруты настроек отвечают `not_supported`.
  final DevicePushStore? devicePush;

  /// Операции над адресным push: регистрация, политика, тест.
  ///
  /// Отдельно от [devicePush], потому что тест требует [PushService], а не
  /// только базы. `null` — маршруты записи недоступны.
  final DevicePushApi? devicePushApi;

  /// Снимок реестра для синхронной сборки JSON и SSE.
  ///
  /// Обращаться к базе из обработчика каждого события нельзя: `clientSessions`
  /// собирается синхронно, а база асинхронна. Кэш обновляется при старте,
  /// рукопожатии и переименовании.
  final kDeviceCache = <String, ClientDevice>{};

  /// Снимок push-настроек устройств для синхронной сборки JSON и SSE.
  ///
  /// Как и [kDeviceCache], обновляется при старте и после изменений. Токен в
  /// этот кэш не попадает: только политика, тихие часы, ревизия и `hasToken`.
  final kDevicePushCache = <String, DevicePushRegistration>{};

  /// Одноразовые коды сопряжения. Живут только в памяти процесса.
  final DevicePairingService kPairing;

  /// Владельцы терминалов запусков.
  ///
  /// Отдельно от handoff чата: терминал можно передать, не отдавая весь чат,
  /// а handoff чата не должен молча забирать ввод в PTY.
  final RunControlRegistry kRunControls;

  /// Требовать ли доверенное устройство для рукопожатия.
  ///
  /// Кэш нужен для синхронной сборки снимков и SSE. Источник истины —
  /// [ClientDeviceStore.trustConfig]; значение обновляется при старте и после
  /// изменения через API.
  var kTrustRequired = false;

  /// Ревизия настройки доверия.
  var kTrustRevision = 0;

  /// Есть ли хотя бы одно доверенное устройство.
  ///
  /// Нужно для восстановления: если настройка включена, а доверенных устройств
  /// не осталось (например, базу восстановили из старой копии), сервер не
  /// должен запирать владельца без объяснений. Рукопожатие в этом состоянии
  /// отклоняется с отдельным кодом `device_trust_degraded`, по которому
  /// интерфейс показывает, что доступ открывает только ключ восстановления.
  var kHasTrustedDevices = false;

  /// Задан ли одноразовый ключ восстановления.
  ///
  /// Кэш для снимков; сам ключ в базе не хранится, только хеш.
  var kRecoveryKeySet = false;

  final ApiAccessLog? accessLog;

  /// Статическая web-сборка. null — сервер работает только как API.
  final StaticWeb? web;
  final String kToken;
  final InternetAddress kAddress;
  final int kPort;
  final Set<String> allowedOrigins;

  /// Токен, которым локальный GUI подтверждает bootstrap политики.
  ///
  /// Лежит в `daemon.json` с правами `0600` и доступен только тому же
  /// пользователю на машине агента. Одного `remoteAddress` недостаточно:
  /// SSH-туннель, reverse proxy и relay приводят удалённый запрос к
  /// `127.0.0.1`, поэтому адрес не доказывает локальность. `null` или пустая
  /// строка отключают bootstrap.
  final String? localBootstrapToken;

  /// Требовать ли `X-Client-Session` для API, кроме health и handshake.
  ///
  /// Боевой демон работает с `true`: так сервер всегда знает, какое рабочее
  /// место сделало запрос. Тестовые фикстуры старых маршрутов могут явно
  /// отключить требование, но клиент всё равно шлёт сессию.
  final bool requireSession;

  /// Сколько ждать первого текстового фрейма `hello` в потоке диктовки.
  ///
  /// WebSocket уже авторизован токеном, но сессию клиент присылает отдельным
  /// фреймом: без него сервер не открывает модель и не держит worker.
  final Duration speechHelloTimeout;

  /// Сколько ждать хоть одного фрейма после `ready`.
  ///
  /// Пока идёт запись, PCM-чанки приходят постоянно. Если клиент завис или
  /// ушёл, поток закрывается и освобождает модель, а не висит до перезапуска.
  final Duration speechIdleTimeout;

  /// Идентификатор этого запуска сервера. Новый процесс — новый id.
  ///
  /// Не переживает перезапуск: по нему клиент отличает «тот же экземпляр»
  /// от «сервер поднялся заново». Сессии живут только в памяти и связаны
  /// именно с этим запуском.
  final String instanceId;

  final ClientSessionRegistry kClientSessions;

  /// Реестр handoff-записей. Живёт в памяти вместе с сессиями.
  final ClientHandoffRegistry kHandoffs;

  /// Запросы агента к конкретным устройствам.
  ///
  /// Живут рядом с сессиями: адресованы живому устройству, а результат
  /// возвращается агенту через будущее сервиса. Сервер только выбирает
  /// адресата по манифесту и проверяет доверие.
  final DeviceRequestService kDeviceRequests;

  /// Создан ли реестр запросов самим сервером.
  ///
  /// Демон передаёт общий `getIt`-синглтон, которым пользуется ещё и
  /// `ToolExecutor`. Закрывать чужой сервис при остановке сервера нельзя:
  /// встроенный агент остался бы с закрытым потоком и незавершёнными futures.
  final bool kOwnsDeviceRequests;

  /// Открытый доступ к реестру запросов для встроенного агента и тестов.

  /// Короткоживущие окна «Добавить с телефона».
  final CompanionUploadRegistry kCompanionUploads;

  /// Содержимое, загруженное с телефона. На него ссылаются черновики.
  final CompanionUploadStore kCompanionStore;

  /// Короткоживущие доступы к одному чату для неавторизованных экранов.
  ///
  /// Не путать с [ClientHandoffRegistry]: там передача управления между
  /// своими установками, здесь — узкая гостевая capability без `clientId`.
  final GuestHandoffRegistry kGuestHandoffs;

  /// Курсоры окон в общем черновике. Только память процесса: текст живёт в
  /// CRDT, а подсказка «где печатает другой экран» после перезапуска не нужна.
  final kDraftPresence = DraftPresenceRegistry();

  /// Внешний адрес сервера для QR.
  ///
  /// `null` — клиент строит ссылку из своего base URL. Явное значение нужно,
  /// когда демон за SSH-туннелем или обратным прокси: локальный адрес
  /// `127.0.0.1` телефону недоступен.
  final String? companionBaseUrl;
  late final StreamSubscription<void> kSessionChangesSub;
  late final StreamSubscription<DeviceRequestChange> kDeviceRequestSub;
  late final StreamSubscription<SharedResource>? kDomainChangesSub;
  StreamSubscription<void>? kSettingsChangesSub;

  /// Области, об изменении которых уже сообщили, но ещё не отправили событие.
  ///
  /// Всплеск `stateAreaChanged` склеивается: одно сообщение агента, смена
  /// заголовка и пересчёт проекта могут прийти почти одновременно, а окнам
  /// достаточно перечитать снимок один раз.
  final kPendingStateAreas = <String>{};

  /// Чаты, изменение которых уже случилось, но `chatChanged` ещё не отправлен.
  ///
  /// Копится в том же окне, что и [kPendingStateAreas], чтобы общий
  /// `stateAreaChanged` ушёл раньше: подписчики списков должны сначала
  /// увидеть изменение ресурса.
  final kPendingChatChanges = <String>{};
  Timer? kStateFlushTimer;

  /// Необязательный поток изменений доменных сервисов.
  ///
  /// В демоне это общий `DomainChangeBus`; тестовый сервер без него работает
  /// как раньше, а события `chatChanged`/`chatDeleted` по-прежнему приходят
  /// из конкретных маршрутов.
  final DomainChangeBus? domainChanges;

  /// Одновременные запросы ограничены, чтобы зависший backend не копил
  /// неограниченное число соединений.
  final int maxConcurrentRequests;

  /// Верхняя граница обработки одного запроса; SSE живёт по своему контракту.
  final Duration requestTimeout;

  final ApiRateLimiter kRateLimiter;
  var kActiveRequests = 0;

  HttpServer? httpServer;
  final kClients = <HttpResponse>{};

  /// Журнал событий для повтора после обрыва.
  ///
  /// Один на запуск сервера: он пополняется даже без подключённых окон, иначе
  /// события, случившиеся во время разрыва, неоткуда было бы взять.
  final SseEventJournal kJournal;
  StreamSubscription<Object>? kJournalSub;

  /// Удалось ли подписаться на общий поток событий.
  ///
  /// Без этого журнал пуст, и продолжать его нельзя: лучше честный `reset`,
  /// чем `replayed` без пропущенных событий.
  var kJournalReady = false;

  static final kRandom = Random.secure();
  static final kRequestIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');
  final kStateEvents = StreamController<Object>.broadcast();

  static const kClientSessionHeader = 'x-client-session';

  /// Версия прикладного протокола потока диктовки.
  static const kSpeechProtocol = 1;

  /// Закрытие сокета с ошибкой в запросе или неподходящей сессией.
  static const kSpeechCloseBadRequest = 4400;

  static const kSpeechCloseSession = 4401;

  /// Поток замолчал: клиент не прислал ни одного фрейма за отведённое время.
  static const kSpeechCloseIdle = 4408;

  /// Публикует изменение общей области, склеивая близкие всплески.
  ///
  /// Задержка в несколько десятков миллисекунд незаметна интерфейсу, но
  /// поток сообщений агента больше не заставляет каждое окно перечитывать
  /// список чатов на каждое сообщение.
  void kEmitState(String area) {
    if (kStateEvents.isClosed) return;
    kPendingStateAreas.add(area);
    kScheduleStateFlush();
  }

  /// Запускает общее окно отправки областей и отложенных `chatChanged`.
  void kScheduleStateFlush() {
    kStateFlushTimer ??= Timer(
      const Duration(milliseconds: 50),
      kFlushStateAreas,
    );
  }

  void kFlushStateAreas() {
    kStateFlushTimer?.cancel();
    kStateFlushTimer = null;
    if (kStateEvents.isClosed) return;
    final areas = [...kPendingStateAreas];
    kPendingStateAreas.clear();
    for (final area in areas) {
      if (kStateEvents.isClosed) return;
      kStateEvents.add(SseStateChanged(area));
    }
    // `chatChanged` идёт следом за областями: подписчики списков сначала
    // видят изменение ресурса, а затем уточнение по конкретному чату.
    final chatIds = [...kPendingChatChanges];
    kPendingChatChanges.clear();
    for (final chatId in chatIds) {
      if (kStateEvents.isClosed) return;
      kStateEvents.add(SseChatChanged(chatId));
    }
  }

  /// Сообщает всем клиентам, что чат удалён. Экран, где он был открыт,
  /// закрывает маршрут и очищает черновик, а не остаётся на пустой загрузке.
  void kEmitChatDeleted(String chatId) {
    if (!kStateEvents.isClosed) kStateEvents.add(SseChatDeleted(chatId));
  }

  /// Откладывает `chatChanged` в то же окно, что и `stateAreaChanged`.
  ///
  /// Общий список чатов должен сначала увидеть изменение ресурса, поэтому
  /// `chatChanged` отправляется в конце окна, после областей. Микрозадача
  /// здесь не подходит: `kEmitState` теперь откладывает области на таймер, и
  /// `chatChanged` обогнал бы их.
  void kScheduleChatChanged(String chatId) {
    if (kStateEvents.isClosed) return;
    kPendingChatChanges.add(chatId);
    kScheduleStateFlush();
  }

  /// Сессия, от имени которой пришёл запрос.
  ClientSession? kRequestSession(HttpRequest request) {
    final id = request.headers.value(kClientSessionHeader);
    if (id == null || id.isEmpty) return null;
    return kClientSessions.byId(id);
  }

  /// Идентификатор для уже выданного номера.
  String kEventIdForSeq(int seq) => '$instanceId:$seq';

  int? kRevisionOf(Map<String, dynamic> body) {
    final raw = body['expectedRevision'] ?? body['revision'];
    return raw is num ? raw.toInt() : null;
  }

  /// Ревизия, на которой основана форма полного объекта (хост, проект,
  /// MCP-сервер). Отсутствие `expectedRevision` — старый клиент или служебная
  /// запись: проверка не выполняется, иначе такая запись не смогла бы
  /// сохранить уже существующий объект.
  int? kExpectedRevisionOf(Map<String, dynamic> body) {
    final raw = body['expectedRevision'];
    return raw is num ? raw.toInt() : null;
  }

  int? kOptionalInt(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value == null) return null;
    if (value is! num || !value.isFinite) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'expected integer field "$key"',
      );
    }
    return value.toInt();
  }

  /// Решение о повторе по `Last-Event-ID` или `afterSeq`.
  ///
  /// `null` — клиент не просил продолжение: это обычное подключение, и
  /// ответный заголовок ему не нужен. Неизвестный или чужой `instanceId`,
  /// номер из будущего и вытесненный журнал дают `reset`: лучше перечитать
  /// снимки, чем молча потерять событие.
  SseReplayPlan? kSseReplayPlan(HttpRequest request) {
    final header = request.headers.value('last-event-id');
    final afterSeq = request.uri.queryParameters['afterSeq']?.trim();
    if ((header == null || header.isEmpty) &&
        (afterSeq == null || afterSeq.isEmpty)) {
      return null;
    }
    String? requestedInstance;
    int? requestedSeq;
    if (header != null && header.isNotEmpty) {
      // Формат `instanceId:seq`. `instanceId` — base64url без двоеточий,
      // поэтому разделение по нему однозначно.
      final parts = header.split(':');
      if (parts.length != 2) {
        // Голый номер без `instanceId` так же не отличает прошлый запуск от
        // текущего, как `afterSeq` без него; лишние `:` тоже невалидны.
        return const SseReplayReset('invalid');
      }
      requestedInstance = parts.first;
      requestedSeq = int.tryParse(parts[1]);
    } else {
      requestedSeq = int.tryParse(afterSeq!);
      requestedInstance = request.uri.queryParameters['instanceId'];
      // Без `instanceId` номер из `afterSeq` не отличить от нумерации
      // прошлого запуска: после рестарта сервер молча пропустил бы события
      // нового экземпляра с меньшими номерами. Лучше честный сброс.
      if (requestedInstance == null || requestedInstance.isEmpty) {
        return const SseReplayReset('invalid');
      }
    }
    if (requestedSeq == null) return const SseReplayReset('invalid');
    if (requestedInstance != instanceId) {
      return const SseReplayReset('instance_changed');
    }
    if (!kJournalReady) return const SseReplayReset('unavailable');
    return kJournal.resumeFrom(requestedSeq);
  }

  /// Видно ли событие из журнала этому окну.
  ///
  /// Повтор идёт через те же правила, что живой поток: адресные handoff и
  /// загрузки не должны попасть чужому экрану даже спустя время.
  bool kReplayEventVisible(
    Object event,
    String? sessionId,
    String? deviceKey,
    String? filterChatId,
    Set<String>? subscriptions,
  ) {
    if (event case SseHandoffEvent(:final targetSessionId)) {
      if (targetSessionId != null && targetSessionId != sessionId) return false;
    }
    if (event case SseCompanionEvent(:final targetSessionId)) {
      if (targetSessionId != sessionId) return false;
    }
    if (event case SseGuestHandoffEvent(:final targetSessionId)) {
      if (targetSessionId != sessionId) return false;
    }
    if (event case SseDeviceRequestEvent(:final targetDeviceKey)) {
      if (targetDeviceKey != deviceKey) return false;
    }
    if (!matchesChat(event, filterChatId)) return false;
    if (subscriptions != null && isHeavyChatEvent(event)) {
      final chatId = sseEventChatId(event);
      return chatId != null && subscriptions.contains(chatId);
    }
    return true;
  }

  /// Записывает событие из общего потока в журнал повтора.
  ///
  /// Дельты не журналируются: после переподключения клиент получает свежий
  /// `turnSnapshot`, а не склеенный хвост текста. По той же причине не
  /// журналируются полные CRDT-снимки и курсоры: снимок чата на
  /// переподключении уже содержит актуальное состояние, а поток курсоров
  /// слишком частый и вытеснял бы из журнала сообщения и карточки.
  void kRecordJournalEvent(Object event) {
    kJournal.record(
      event,
      // Снимок пульта перечитывается после переподключения: повторять все
      // промежуточные состояния дороже, чем один `GET /agent/overview`.
      replayable:
          event is! AgentTextDelta &&
          event is! AgentReasoningDelta &&
          event is! AgentOverview &&
          event is! SseDraftCrdtChanged &&
          event is! SseDraftPresenceChanged &&
          event is! SseDraftPresenceLeft,
      chatId: sseEventChatId(event),
      heavy: isHeavyChatEvent(event),
    );
    if (event is AgentRunChanged && !event.run.isActive) {
      // Терминала больше нет: не держим владельца и запросы до перезапуска.
      kRunControls.cleanupRun(event.run.id);
    }
  }

  /// Склеивает журнал и карточки в один поток для SSE.
  Stream<Object> kAllEvents() {
    final controller = StreamController<Object>();
    // Object, а не AgentApi: статический тип не знает о необязательном
    // интерфейсе, который реализует локальный адаптер.
    final Object backend = kBackend;
    final subscriptions = <StreamSubscription<dynamic>>[
      kBackend.events.listen(controller.add),
      kBackend.approvals.listen(controller.add),
      kBackend.questions.listen(controller.add),
      kBackend.editChanges.listen(controller.add),
      if (backend is InteractionEventsApi) ...[
        backend.resolutions.listen(controller.add),
        backend.interactionDrafts.listen(controller.add),
      ],
      if (backend is AgentOverviewApi)
        backend.agentOverviewChanges.listen(controller.add),
      if (backend is AttentionApi)
        backend.attentionChanges.listen(controller.add),
      if (backend is UndoApi)
        backend.undoChanges
            .map<SseUndoChanged>(SseUndoChanged.new)
            .listen(controller.add),
      if (backend is AttentionSnoozeApi)
        backend.attentionDue
            .map<SseAttentionDue>(SseAttentionDue.new)
            .listen(controller.add),
      if (backend is AttentionPauseApi)
        backend.pauseDigestDue
            .map<SseNotificationDigestDue>(SseNotificationDigestDue.new)
            .listen(controller.add),
      kStateEvents.stream.listen(controller.add),
      if (settingsApi case final api?) ...[
        api.modelRuntime.watchRuntime().listen(controller.add),
        api.localModels.watch().listen(controller.add),
      ],
    ];
    controller.onCancel = () async {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    };
    return controller.stream;
  }

  Future<Map<String, dynamic>> kBody(HttpRequest request) async {
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > kMaxBodyBytes) {
        throw const AgentApiException(
          HttpStatus.requestEntityTooLarge,
          'body_too_large',
          'request body is too large',
        );
      }
    }
    if (bytes.isEmpty) return const {};
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_json',
        'expected a JSON object',
      );
    }
    return Map<String, dynamic>.from(decoded);
  }

  Future<Uint8List> kReadBytes(HttpRequest request) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request) {
      bytes.add(chunk);
      if (bytes.length > kMaxBodyBytes) {
        throw const AgentApiException(
          HttpStatus.requestEntityTooLarge,
          'body_too_large',
          'request body is too large',
        );
      }
    }
    return bytes.takeBytes();
  }

  bool kAuthorized(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header != null && header.startsWith('Bearer ')) {
      if (kTokenMatches(header.replaceFirst('Bearer ', ''))) return true;
    }
    // Браузер не умеет задавать Authorization для WebSocket. Токен
    // передаётся запасным subprotocol-ом и не попадает в URL и журнал.
    if (request.method == 'GET' &&
        request.uri.path == '/api/v1/speech/stream') {
      final offered = request.headers.value('sec-websocket-protocol');
      for (final protocol in offered?.split(',') ?? const <String>[]) {
        final value = protocol.trim();
        const prefix = 'bearer.';
        if (value.startsWith(prefix) &&
            kTokenMatches(
              String.fromCharCodes(
                value.codeUnits,
                prefix.length,
                value.length,
              ),
            )) {
          return true;
        }
      }
    }
    return false;
  }

  bool kTokenMatches(String value) {
    if (value.length != kToken.length) return false;
    var different = 0;
    for (var i = 0; i < value.length; i++) {
      different |= value.codeUnitAt(i) ^ kToken.codeUnitAt(i);
    }
    return different == 0;
  }

  /// Необязательное целое неотрицательное поле.
  ///
  /// Возвращает `null` для отсутствующего поля и для отрицательного или
  /// нечислового значения: старое рукопожатие без ревизии и опечатка должны
  /// разбираться одинаково, не выдавая лишних прав.
  int? kNonNegativeInt(Object? value) {
    if (value is! num || !value.isFinite || value < 0) return null;
    return value.toInt();
  }

  String kString(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value is String && value.isNotEmpty) return value;
    throw AgentApiException(
      HttpStatus.badRequest,
      'missing_field',
      'expected non-empty string field "$key"',
    );
  }

  /// Необязательное строковое поле: пустая строка считается отсутствующей.
  String? kOptionalString(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value == null) return null;
    if (value is! String) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'expected string field "$key"',
      );
    }
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  void kJson(HttpResponse response, int status, Object body) {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    if (status != HttpStatus.noContent) response.write(jsonEncode(body));
  }

  void kError(
    HttpResponse response,
    int status,
    String code,
    String message, {
    String? requestId,
    Duration? retryAfter,
  }) {
    if (retryAfter != null) {
      response.headers.set(
        HttpHeaders.retryAfterHeader,
        '${retryAfterSeconds(retryAfter)}',
      );
    }
    kJson(response, status, {
      'error': {'code': code, 'message': message},
      'requestId': ?requestId,
    });
  }

  /// Случайный идентификатор HTTP-запроса или сессии WebSocket.
  String kNewRequestId() => [
    for (var i = 0; i < 8; i++)
      kRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// Обрезанный заголовок клиента. null, если заголовок не прислали.
  String? kClientHeader(HttpRequest request, String name) {
    final value = request.headers.value(name);
    if (value == null) return null;
    return String.fromCharCodes(value.codeUnits.take(120));
  }

  /// Стабильный id установки из `X-Client-Id`.
  String kClientId(HttpRequest request) {
    final raw = kClientHeader(request, 'x-client-id');
    if (raw == null) return '';
    final cleaned = raw.replaceAll(RegExp('[^A-Za-z0-9._-]'), '').trim();
    return cleaned.length <= 64
        ? cleaned
        : String.fromCharCodes(cleaned.codeUnits.take(64));
  }

  /// Короткий отпечаток заголовков `X-Client-*`.
  String kDeviceId(HttpRequest request) {
    final parts = [
      kClientHeader(request, 'x-client-app') ?? '',
      kClientHeader(request, 'x-client-package') ?? '',
      kClientHeader(request, 'x-client-version') ?? '',
      kClientHeader(request, 'x-client-build') ?? '',
      kClientHeader(request, 'x-client-platform') ?? '',
    ];
    final digest = sha256.convert(utf8.encode(parts.join('\u001f')));
    return String.fromCharCodes(digest.toString().codeUnits.take(16));
  }

  /// Подсказка имени устройства из `X-Client-Name`.
  String kClientName(HttpRequest request) {
    final raw = kClientHeader(request, 'x-client-name');
    if (raw == null) return '';
    String decoded;
    try {
      decoded = Uri.decodeComponent(raw);
    } on FormatException {
      decoded = raw;
    } on ArgumentError {
      decoded = raw;
    }
    return ClientDevice.sanitizeName(decoded);
  }

  /// Сводка клиента для рукопожатия и журнала.
  ClientSessionInfo kClientInfo(HttpRequest request) => ClientSessionInfo(
    deviceId: kDeviceId(request),
    clientId: kClientId(request),
    app: kClientHeader(request, 'x-client-app') ?? '',
    package: kClientHeader(request, 'x-client-package') ?? '',
    version: kClientHeader(request, 'x-client-version') ?? '',
    build: kClientHeader(request, 'x-client-build') ?? '',
    platform: kClientHeader(request, 'x-client-platform') ?? '',
    name: kClientName(request),
  );
}
