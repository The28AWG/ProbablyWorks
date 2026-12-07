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
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/run_terminal_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/attachments/attachment_loader_base.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/domain/mcp_server.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/security/security_audit.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_server/src/api/api_access_log.dart';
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
import 'package:pw_server/src/web/companion_page.dart';
import 'package:pw_server/src/web/guest_handoff_page.dart';
import 'package:pw_server/src/web/static_web.dart';

/// Локальный HTTP API поверх агента.
///
/// По умолчанию слушает loopback. Авторизация — `Authorization: Bearer <token>`.
/// API не запускает команды само: все действия идут через [AgentApi], а значит
/// через policy и карточки подтверждения.
final class ApiServer {
  ApiServer(
    this._backend,
    this._token, {
    InternetAddress? address,
    this._port = 7787,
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
  }) : _address = address ?? InternetAddress.loopbackIPv4,
       _chatApi = chat,
       _hostsApi = hosts,
       _projectsApi = projects,
       _rateLimiter = rateLimiter ?? ApiRateLimiter(),
       _clientSessions = clientSessions ?? ClientSessionRegistry(),
       _handoffs = handoffs ?? ClientHandoffRegistry(),
       _deviceRequests = deviceRequests ?? DeviceRequestService(),
       _ownsDeviceRequests = deviceRequests == null,
       _companionUploads = companionUploads ?? CompanionUploadRegistry(),
       _companionStore = companionUploadStore ?? MemoryCompanionUploadStore(),
       _guestHandoffs = guestHandoffs ?? GuestHandoffRegistry(),
       _runControls = runControls ?? RunControlRegistry(),
       _pairing = pairing ?? DevicePairingService(),
       _journal = SseEventJournal(),
       instanceId = instanceId ?? ApiTokenStore.generateApiToken(),
       assert(maxConcurrentRequests > 0),
       assert(requestTimeout > Duration.zero) {
    // Истёкший запрос исчезает сам: целевой экран иначе показывал бы баннер,
    // который уже нельзя подтвердить, а источник — «ждём ответа» навсегда.
    _handoffs.onExpired = (expired) {
      for (final request in expired) {
        _emitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: request.toSessionId,
          data: {
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': 'expired',
            'revision': _handoffs.revision,
          },
        );
        _emitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: request.fromSessionId,
          data: {
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': 'expired',
            'revision': _handoffs.revision,
          },
        );
      }
    };
    // Запросы к устройствам ищут адресата по живым сессиям и реестру.
    // Резолвер остаётся в сервере: сервис не должен знать про HTTP-слой.
    _deviceRequests
      ..resolveTarget = _resolveDeviceRequestTarget
      ..listTargets = _liveDeviceRequestTargets;
    // Запрос ушёл устройству или закрылся: событие адресовано только этому
    // устройству, поэтому данные собираются один раз, а доставку решает SSE.
    _deviceRequestSub = _deviceRequests.changes.listen((change) {
      if (_stateEvents.isClosed) return;
      _stateEvents.add(
        _DeviceRequestEvent(
          name: change.kind == DeviceRequestChangeKind.requested
              ? 'deviceRequested'
              : 'deviceRequestResolved',
          requestId: change.request.id,
          targetDeviceKey: change.request.deviceKey,
          chatId: change.request.chatId,
          data: {...change.request.toJson(), 'revision': change.revision},
        ),
      );
    });
    // Истёкшее или вытесненное окно загрузки больше не примет файл. Рабочий
    // экран убирает диалог с QR, чтобы пользователь не фотографировал в
    // мёртвую ссылку.
    _companionUploads.onExpired = (expired) {
      for (final window in expired) {
        _emitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'expired',
          },
        );
      }
    };
    // Ссылка на гостевой экран перестала действовать. Исходное устройство
    // убирает диалог с QR: подтверждать уже нечего.
    _guestHandoffs.onClosed = (grants, reason) {
      for (final grant in grants) {
        _emitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {'grantId': grant.id, 'chatId': grant.chatId, 'reason': reason},
        );
      }
    };
    // Lease терминала истёк: пользователь закрыл ноутбук, а ресурс должен
    // освободиться сам, иначе второе устройство не смогло бы взять ввод.
    _runControls.onExpired = (expired) {
      for (final lease in expired) {
        _emitRunClaimChanged(lease, reason: 'expired');
      }
    };
    // Сессия исчезает раньше следующего снимка: сохраняем её последнюю
    // активность в реестре устройств, иначе офлайн-устройство показывало бы
    // время рукопожатия вместо последнего запроса.
    _clientSessions.onSessionRemoved = (session) {
      final key = ClientSessionRegistry.deviceKeyOf(session);
      final cached = _deviceCache[key];
      if (cached != null && cached.lastSeenAt.isBefore(session.lastSeenAt)) {
        // Кэш обновляется сразу: снимок присутствия уходит синхронно, и
        // офлайн-устройство не должно показать время до последнего запроса.
        _deviceCache[key] = cached.copyWith(lastSeenAt: session.lastSeenAt);
      }
      final store = clientDevices;
      if (store != null) {
        unawaited(store.touch(key, session.lastSeenAt));
      }
      // Владелец чата и адресат запроса — живые представления. После их
      // исчезновения нельзя ни блокировать ввод навсегда, ни ждать
      // подтверждения от закрытого экрана.
      final cleanup = _handoffs.cleanupSession(session.id);
      _emitHandoffCleanup(cleanup, reason: 'session_gone');
      // Запрос к устройству адресован всем его экранам. Пока жив хотя бы
      // один, карточка остаётся; после последнего подтверждать некому.
      if (!_clientSessions.hasLiveDevice(key)) {
        _deviceRequests.cleanupDevice(key, reason: 'session_gone');
      }
      // Окно загрузки принадлежит рабочему экрану: после его закрытия QR не
      // должен продолжать писать в черновик.
      for (final window in _companionUploads.cleanupSession(session.id)) {
        _emitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'session_gone',
          },
        );
      }
      // Исходный экран исчез: гостевая ссылка не должна переживать его.
      for (final grant in _guestHandoffs.cleanupSession(session.id)) {
        _emitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {
            'grantId': grant.id,
            'chatId': grant.chatId,
            'reason': 'session_gone',
          },
        );
      }
      // Закрытый экран больше не может вводить в терминал. Освобождаем его
      // lease и снимаем его запросы, чтобы ввод не остался заблокированным.
      for (final lease in _runControls.cleanupSession(session.id)) {
        _emitRunClaimChanged(lease, reason: 'session_gone');
      }
      // Курсор закрытого окна не должен висеть в чужом черновике до TTL.
      for (final entry in _draftPresence.removeSession(session.id)) {
        if (!_stateEvents.isClosed) {
          _stateEvents.add(
            _DraftPresenceLeft(
              chatId: entry.chatId,
              sessionId: entry.sessionId,
            ),
          );
        }
      }
    };
    // Одна подписка на весь сервер: иначе каждая SSE-подписка добавляла бы
    // своё событие в общий _stateEvents и N клиентов получали бы N^2 копий.
    _sessionChangesSub = _clientSessions.changes.listen((_) {
      if (!_stateEvents.isClosed) {
        // Снимок уходит вместе с событием: иначе каждое окно после смены
        // присутствия делало бы отдельный GET /client/sessions, и нагрузка
        // росла бы вместе с числом экранов.
        final at = _clientSessions.now;
        final attentionKey = _clientSessions.attentionDeviceKeyAt(at);
        _stateEvents.add(
          _ClientSessionsChanged(
            [
              for (final session in _clientSessions.list())
                _clientSessionJson(
                  session,
                  current: false,
                  now: at,
                  attentionDeviceKey: attentionKey,
                ),
            ],
            _clientSessions.revision,
            _clientDevicesJson(currentSessionId: null),
            trustRequired: _trustRequired,
            trustRevision: _trustRevision,
            trustDegraded: _trustRequired && !_hasTrustedDevices,
            recoveryKeySet: _recoveryKeySet,
            canPairCurrentDevice: {
              for (final session in _clientSessions.list())
                ApiAccessLog.fingerprint(session.id): _canPairSession(session),
            },
            controlDeviceKey: _clientSessions.controlDeviceKey,
          ),
        );
      }
    });

    // Доменные сервисы публикуют изменения сами. Путь-`switch` больше не
    // решает, что синхронизировать: новый маршрут поверх сервиса получает
    // событие автоматически.
    _domainChangesSub = domainChanges?.changes.listen(
      (resource) => _emitState(resource.area),
    );
    // Настройки пишутся не только HTTP-маршрутами: агент меняет модели и
    // лимиты во время работы. Изменения kv-таблицы уже отфильтрованы от
    // счётчиков расхода, поэтому подписка не создаёт лишнего трафика.
    final settings = settingsApi;
    if (settings is SettingsChangeSource) {
      _settingsChangesSub = settings.settingsChanges.listen(
        (_) => _emitState(SharedResource.settings.area),
      );
    }
  }

  static const _maxBodyBytes = 8 << 20;
  static const _eventHeartbeat = Duration(seconds: 15);

  /// Предел одного ввода в PTY. Клавиатурный ввод и вставка много меньше;
  /// ограничение не даёт забить очередь сервера одной огромной строкой.
  static const _maxTerminalInputBytes = 64 << 10;

  /// Сколько чатов переносить вместе с рабочей областью.
  ///
  /// Ограничение не даёт одному запросу прочитать сотни чатов и раздуть
  /// событие. Десятка хватает для реального контекста работы.
  static const _maxWorkspaceChats = 12;

  /// Сколько символов надиктованного текста принимает одно окно.
  ///
  /// Ограничение защищает черновик и контекст модели от случайно включённой
  /// длинной диктовки. Двадцать тысяч символов — это несколько страниц.
  static const _companionMaxTextChars = 20000;

  /// Сколько чатов можно открыть одному окну deposit.
  ///
  /// Список нужен для выбора на телефоне, а не для навигации по всей истории:
  /// длинный список раздувает страницу и расширяет область записи ссылки.
  static const _companionMaxTargets = 20;

  /// Сколько последних сообщений отдаётся гостевому экрану.
  ///
  /// Телевизор или чужой браузер не должен скачивать всю переписку за год:
  /// для «продолжить с этого места» достаточно недавнего контекста.
  static const _guestMaxMessages = 200;

  /// Версия протокола клиентских сессий. Одна на рукопожатие и проверку
  /// демона, чтобы клиент и сервер не разошлись в допущении.
  static const clientProtocol = 1;

  final AgentApi _backend;
  final ChatApi? _chatApi;
  final DataApi? dataApi;
  final HostsApi? _hostsApi;
  final ProjectsApi? _projectsApi;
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
  final _deviceCache = <String, ClientDevice>{};

  /// Снимок push-настроек устройств для синхронной сборки JSON и SSE.
  ///
  /// Как и [_deviceCache], обновляется при старте и после изменений. Токен в
  /// этот кэш не попадает: только политика, тихие часы, ревизия и `hasToken`.
  final _devicePushCache = <String, DevicePushRegistration>{};

  /// Одноразовые коды сопряжения. Живут только в памяти процесса.
  final DevicePairingService _pairing;

  /// Владельцы терминалов запусков.
  ///
  /// Отдельно от handoff чата: терминал можно передать, не отдавая весь чат,
  /// а handoff чата не должен молча забирать ввод в PTY.
  final RunControlRegistry _runControls;

  /// Требовать ли доверенное устройство для рукопожатия.
  ///
  /// Кэш нужен для синхронной сборки снимков и SSE. Источник истины —
  /// [ClientDeviceStore.trustConfig]; значение обновляется при старте и после
  /// изменения через API.
  var _trustRequired = false;

  /// Ревизия настройки доверия.
  var _trustRevision = 0;

  /// Есть ли хотя бы одно доверенное устройство.
  ///
  /// Нужно для восстановления: если настройка включена, а доверенных устройств
  /// не осталось (например, базу восстановили из старой копии), сервер не
  /// должен запирать владельца без объяснений. Рукопожатие в этом состоянии
  /// отклоняется с отдельным кодом `device_trust_degraded`, по которому
  /// интерфейс показывает, что доступ открывает только ключ восстановления.
  var _hasTrustedDevices = false;

  /// Задан ли одноразовый ключ восстановления.
  ///
  /// Кэш для снимков; сам ключ в базе не хранится, только хеш.
  var _recoveryKeySet = false;

  final ApiAccessLog? accessLog;

  /// Статическая web-сборка. null — сервер работает только как API.
  final StaticWeb? web;
  final String _token;
  final InternetAddress _address;
  final int _port;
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

  final ClientSessionRegistry _clientSessions;

  /// Реестр handoff-записей. Живёт в памяти вместе с сессиями.
  final ClientHandoffRegistry _handoffs;

  /// Запросы агента к конкретным устройствам.
  ///
  /// Живут рядом с сессиями: адресованы живому устройству, а результат
  /// возвращается агенту через будущее сервиса. Сервер только выбирает
  /// адресата по манифесту и проверяет доверие.
  final DeviceRequestService _deviceRequests;

  /// Создан ли реестр запросов самим сервером.
  ///
  /// Демон передаёт общий `getIt`-синглтон, которым пользуется ещё и
  /// `ToolExecutor`. Закрывать чужой сервис при остановке сервера нельзя:
  /// встроенный агент остался бы с закрытым потоком и незавершёнными futures.
  final bool _ownsDeviceRequests;

  /// Открытый доступ к реестру запросов для встроенного агента и тестов.
  DeviceRequestService get deviceRequests => _deviceRequests;

  /// Короткоживущие окна «Добавить с телефона».
  final CompanionUploadRegistry _companionUploads;

  /// Содержимое, загруженное с телефона. На него ссылаются черновики.
  final CompanionUploadStore _companionStore;

  /// Короткоживущие доступы к одному чату для неавторизованных экранов.
  ///
  /// Не путать с [ClientHandoffRegistry]: там передача управления между
  /// своими установками, здесь — узкая гостевая capability без `clientId`.
  final GuestHandoffRegistry _guestHandoffs;

  /// Курсоры окон в общем черновике. Только память процесса: текст живёт в
  /// CRDT, а подсказка «где печатает другой экран» после перезапуска не нужна.
  final _draftPresence = DraftPresenceRegistry();

  /// Внешний адрес сервера для QR.
  ///
  /// `null` — клиент строит ссылку из своего base URL. Явное значение нужно,
  /// когда демон за SSH-туннелем или обратным прокси: локальный адрес
  /// `127.0.0.1` телефону недоступен.
  final String? companionBaseUrl;
  late final StreamSubscription<void> _sessionChangesSub;
  late final StreamSubscription<DeviceRequestChange> _deviceRequestSub;
  late final StreamSubscription<SharedResource>? _domainChangesSub;
  StreamSubscription<void>? _settingsChangesSub;

  /// Области, об изменении которых уже сообщили, но ещё не отправили событие.
  ///
  /// Всплеск `stateAreaChanged` склеивается: одно сообщение агента, смена
  /// заголовка и пересчёт проекта могут прийти почти одновременно, а окнам
  /// достаточно перечитать снимок один раз.
  final _pendingStateAreas = <String>{};

  /// Чаты, изменение которых уже случилось, но `chatChanged` ещё не отправлен.
  ///
  /// Копится в том же окне, что и [_pendingStateAreas], чтобы общий
  /// `stateAreaChanged` ушёл раньше: подписчики списков должны сначала
  /// увидеть изменение ресурса.
  final _pendingChatChanges = <String>{};
  Timer? _stateFlushTimer;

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

  final ApiRateLimiter _rateLimiter;
  var _activeRequests = 0;

  HttpServer? _server;
  final _clients = <HttpResponse>{};

  /// Журнал событий для повтора после обрыва.
  ///
  /// Один на запуск сервера: он пополняется даже без подключённых окон, иначе
  /// события, случившиеся во время разрыва, неоткуда было бы взять.
  final SseEventJournal _journal;
  StreamSubscription<Object>? _journalSub;

  /// Удалось ли подписаться на общий поток событий.
  ///
  /// Без этого журнал пуст, и продолжать его нельзя: лучше честный `reset`,
  /// чем `replayed` без пропущенных событий.
  var _journalReady = false;

  static final _random = Random.secure();
  static final _requestIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');
  final _stateEvents = StreamController<Object>.broadcast();

  /// Запускает сервер и возвращает фактический порт (0 превращается в выбранный ОС).
  Future<int> start() async {
    if (_server != null) throw StateError('API server is already running');
    await _loadDevices();
    // Журнал подписывается до приёма запросов: событие, пришедшее сразу после
    // старта, должно получить номер до первого SSE-подключения. Урезанный
    // бэкенд без потока событий журнал не получит; это не мешает остальным
    // маршрутам и видно в логе.
    _journal.clear();
    _journalReady = false;
    try {
      _journalSub ??= _allEvents().listen(
        _recordJournalEvent,
        onError: (Object error, StackTrace stack) {
          // Журнал больше не полный: продолжать его нельзя, пусть клиенты
          // перечитывают снимки через `reset`.
          _journalReady = false;
          AppLog.root.warning('SSE journal stream failed', error, stack);
        },
      );
      _journalReady = true;
    } on Object catch (error, stack) {
      AppLog.root.warning('SSE journal is unavailable', error, stack);
    }
    final server = await HttpServer.bind(_address, _port);
    _server = server;
    server
      ..idleTimeout = const Duration(seconds: 30)
      ..listen(_handle);
    return server.port;
  }

  Future<void> stop() async {
    await _flushDeviceActivity();
    for (final response in [..._clients]) {
      await response.close();
    }
    _clients.clear();
    await _sessionChangesSub.cancel();
    await _deviceRequestSub.cancel();
    await _domainChangesSub?.cancel();
    await _settingsChangesSub?.cancel();
    await _journalSub?.cancel();
    _journalSub = null;
    _stateFlushTimer?.cancel();
    _stateFlushTimer = null;
    _pendingStateAreas.clear();
    _pendingChatChanges.clear();
    _clientSessions.dispose();
    _handoffs.dispose();
    if (_ownsDeviceRequests) _deviceRequests.dispose();
    _companionUploads.dispose();
    _companionStore.dispose();
    _guestHandoffs.dispose();
    _runControls.dispose();
    await _stateEvents.close();
    await _server?.close(force: true);
    _server = null;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final stopwatch = Stopwatch()..start();
    final requestId = _requestId(request);
    response.headers.set('x-request-id', requestId);
    var audit = true;
    var auth = 'ok';
    String? token;
    String? clientSession;
    String? errorCode;
    var sse = false;
    try {
      if (_applyCors(request, response)) {
        audit = false;
        return;
      }

      // Статика публичная и не должна расходовать API rate limit или слоты
      // одновременных запросов. API-пути остаются ниже, под токеном. Страница
      // компаньона тоже публичная, но обслуживается ниже под rate limit:
      // она принимает секрет окна, а не Bearer-токен.
      if (web case final staticWeb?
          when !_isApiPath(request.uri.path) &&
              !_isCompanionPagePath(request.uri.path) &&
              !_isGuestPagePath(request.uri.path)) {
        audit = false;
        await staticWeb.serve(request, response);
        return;
      }

      final remote = request.connectionInfo?.remoteAddress.address ?? 'unknown';
      final limit = _rateLimiter.consume(remote);
      if (!limit.allowed) {
        errorCode = 'rate_limited';
        _error(
          response,
          HttpStatus.tooManyRequests,
          'rate_limited',
          'too many requests',
          requestId: requestId,
          retryAfter: limit.retryAfter,
        );
        return;
      }

      if (request.method == 'GET' && request.uri.path == '/api/v1/health') {
        audit = false;
        _json(response, HttpStatus.ok, {
          'ok': true,
          'version': '1',
          'instanceId': instanceId,
        });
        return;
      }

      // Лёгкая страница для телефона. Bearer-токен не нужен: ссылка несёт
      // узкое одноразовое окно, а секрет лежит во фрагменте URL.
      if (request.method == 'GET' && _isCompanionPagePath(request.uri.path)) {
        audit = false;
        _serveCompanionPage(request, response);
        return;
      }

      // Гостевой экран: один чат по ссылке из QR. Bearer-токена нет, секрет
      // лежит во фрагменте и проверяется публичным маршрутом.
      if (request.method == 'GET' && _isGuestPagePath(request.uri.path)) {
        audit = false;
        _serveGuestHandoffPage(request, response);
        return;
      }

      if (_activeRequests >= maxConcurrentRequests) {
        errorCode = 'server_busy';
        _error(
          response,
          HttpStatus.serviceUnavailable,
          'server_busy',
          'server is busy',
          requestId: requestId,
          retryAfter: const Duration(seconds: 1),
        );
        return;
      }

      _activeRequests++;
      try {
        final header = request.headers.value(HttpHeaders.authorizationHeader);
        if (header != null && header.startsWith('Bearer ')) {
          token = ApiAccessLog.fingerprint(header.replaceFirst('Bearer ', ''));
        }
        final companionRequest = _isCompanionApiPath(request.uri.path);
        final guestRequest = _isGuestApiPath(request.uri.path);
        if (!companionRequest && !guestRequest && !_authorized(request)) {
          auth = header == null ? 'missing' : 'invalid';
          errorCode = 'unauthorized';
          response.headers.set(
            HttpHeaders.wwwAuthenticateHeader,
            'Bearer realm="probablyworks"',
          );
          _error(
            response,
            HttpStatus.unauthorized,
            'unauthorized',
            'invalid token',
            requestId: requestId,
          );
          return;
        }
        if (companionRequest) {
          auth = 'companion';
        } else if (guestRequest) {
          auth = 'guest';
        }
        final sessionHeader = request.headers.value(_clientSessionHeader);
        if (!companionRequest && !guestRequest && !_sessionExempt(request)) {
          if (sessionHeader == null || sessionHeader.isEmpty) {
            if (requireSession) {
              errorCode = 'session_required';
              _error(
                response,
                HttpStatus.badRequest,
                'session_required',
                'X-Client-Session is required',
                requestId: requestId,
              );
              return;
            }
          } else {
            final lookup = _clientSessions.touch(sessionHeader);
            if (lookup.session case final session?) {
              clientSession = session.id;
              // Монитор — доска состояния, а не второй пульт. Проверка стоит
              // до маршрута, чтобы новый изменяющий маршрут не забыл её
              // повторить: исключения — только присутствие и транспортные
              // подписки, без которых сессия не живёт и не получает поток.
              if (session.isMonitor && !_monitorMayMutate(request)) {
                throw const AgentApiException(
                  HttpStatus.forbidden,
                  'monitor_read_only',
                  'monitor mode is read-only',
                );
              }
            } else {
              errorCode = 'session_expired';
              _error(
                response,
                HttpStatus.gone,
                errorCode,
                'session is unknown or expired',
                requestId: requestId,
              );
              return;
            }
          }
        }
        sse = request.method == 'GET' && request.uri.path == '/api/v1/events';
        final streaming =
            sse ||
            (request.method == 'GET' &&
                _isRunTerminalStreamPath(request.uri.path)) ||
            (request.method == 'GET' &&
                request.uri.path == '/api/v1/speech/stream');
        if (sse) {
          _writeAccess(
            request,
            requestId: requestId,
            event: 'api.sse.open',
            auth: auth,
            token: token,
            clientSession: clientSession,
            status: HttpStatus.ok,
            durationMs: 0,
          );
        }
        await _routeWithTimeout(request, sse: streaming);
      } finally {
        _activeRequests--;
      }
    } on TimeoutException {
      errorCode = 'request_timeout';
      _error(
        response,
        HttpStatus.gatewayTimeout,
        'request_timeout',
        'request timed out',
        requestId: requestId,
      );
    } on AgentApiException catch (error) {
      errorCode = error.code;
      _error(
        response,
        error.status,
        error.code,
        error.message,
        requestId: requestId,
      );
    } on SpeechException catch (error) {
      // Ожидаемые ошибки распознавания: неверная модель, офлайн-модель в
      // потоковом маршруте или отсутствующий рантайм — это ответ клиенту, а
      // не internal_error.
      errorCode = error.code;
      _error(
        response,
        _speechStatus(error.code),
        error.code,
        error.message,
        requestId: requestId,
      );
    } on FormatException catch (error) {
      errorCode = 'bad_json';
      _error(
        response,
        HttpStatus.badRequest,
        'bad_json',
        error.message,
        requestId: requestId,
      );
    } on Object catch (error, stack) {
      errorCode = 'internal_error';
      AppLog.root.warning('API request failed: $error', error, stack);
      _error(
        response,
        HttpStatus.internalServerError,
        'internal_error',
        'internal server error',
        requestId: requestId,
      );
    } finally {
      try {
        await response.close();
      } on Object {
        // Соединение уже закрыто клиентом (например, SSE).
      }
      if (audit) {
        _writeAccess(
          request,
          requestId: requestId,
          event: sse ? 'api.sse.close' : 'api.request',
          auth: auth,
          token: token,
          clientSession: clientSession,
          error: errorCode,
          status: response.statusCode,
          durationMs: stopwatch.elapsedMilliseconds,
        );
      }
    }
  }

  /// Выполняет маршрут под общим таймаутом. SSE не ограничивается: поток
  /// живёт до отключения клиента.
  Future<void> _routeWithTimeout(
    HttpRequest request, {
    required bool sse,
  }) async {
    final route = _route(request);
    if (sse) return route;
    try {
      await route.timeout(_routeTimeoutFor(request));
    } on TimeoutException {
      // Маршрут не отменяется силой: после ответа 504 его late-ошибка должна
      // попасть в лог, а не стать необработанным исключением.
      unawaited(
        route.catchError((Object error, StackTrace stack) {
          AppLog.root.warning('API route failed after timeout', error, stack);
        }),
      );
      rethrow;
    }
  }

  /// Таймаут одного маршрута.
  ///
  /// Перенос между хостами копирует рабочую папку целиком и может идти
  /// дольше обычного запроса. Общий лимит здесь сдвинулся бы ради одного
  /// маршрута, поэтому исключение точечное: только `POST .../host-handoff`.
  Duration _routeTimeoutFor(HttpRequest request) {
    if (request.method == 'POST' &&
        request.uri.path.endsWith('/host-handoff')) {
      const copyBudget = Duration(minutes: 20);
      return requestTimeout > copyBudget ? requestTimeout : copyBudget;
    }
    return requestTimeout;
  }

  /// Ставит CORS-заголовки только для разрешённых origin. Preflight
  /// завершается здесь и не требует токена: браузер ещё не отправил его.
  bool _applyCors(HttpRequest request, HttpResponse response) {
    final origin = request.headers.value('origin');
    if (origin == null || !allowedOrigins.contains(origin)) return false;
    response.headers
      ..set('Access-Control-Allow-Origin', origin)
      ..set('Vary', 'Origin')
      ..set(
        'Access-Control-Allow-Methods',
        'GET, POST, PUT, PATCH, DELETE, OPTIONS',
      )
      ..set(
        'Access-Control-Allow-Headers',
        'Authorization, Content-Type, x-request-id, Last-Event-ID, '
            'x-client-id, x-client-app, x-client-package, x-client-version, '
            'x-client-build, x-client-platform, x-client-name, '
            'x-client-session, x-handoff-grant',
      )
      ..set('Access-Control-Expose-Headers', 'x-request-id, x-sse-replay')
      ..set('Access-Control-Max-Age', '600');
    if (request.method != 'OPTIONS') return false;
    response.statusCode = HttpStatus.noContent;
    return true;
  }

  static String _requestId(HttpRequest request) {
    final supplied = request.headers.value('x-request-id');
    if (supplied != null && _requestIdPattern.hasMatch(supplied)) {
      return supplied;
    }
    return _newRequestId();
  }

  /// Пути API никогда не отдаются статикой, даже если файл с таким именем
  /// случайно оказался в web-каталоге.
  static bool _isApiPath(String path) =>
      path == '/api' || path.startsWith('/api/');

  /// Поток PTY живёт, пока команда выполняется, и не должен упираться в
  /// общий таймаут HTTP-запроса.
  static bool _isRunTerminalStreamPath(String path) {
    final segments = path.split('/');
    return segments.length == 8 &&
        segments[1] == 'api' &&
        segments[2] == 'v1' &&
        segments[3] == 'chats' &&
        segments[5] == 'runs' &&
        segments[7] == 'terminal';
  }

  /// Лёгкая страница «Добавить с телефона».
  static bool _isCompanionPagePath(String path) =>
      path == '/companion' || path == '/companion/';

  /// Публичные маршруты страницы компаньона.
  ///
  /// Только они обходятся без Bearer-токена. Неизвестный путь под тем же
  /// префиксом остаётся обычным API-маршрутом и требует токен.
  static bool _isCompanionApiPath(String path) =>
      path == '/api/v1/companion/claim' ||
      path == '/api/v1/companion/upload' ||
      path == '/api/v1/companion/text' ||
      path == '/api/v1/companion/deposit' ||
      path == '/api/v1/companion/complete';

  /// Лёгкая страница гостевого экрана.
  static bool _isGuestPagePath(String path) =>
      path == '/handoff' || path == '/handoff/';

  /// Публичные маршруты гостевого экрана.
  ///
  /// Только они обходятся без Bearer-токена и клиентской сессии. Всё остальное
  /// под тем же префиксом остаётся API и требует обычной авторизации.
  static bool _isGuestApiPath(String path) =>
      path == '/api/v1/handoff/claim' ||
      path == '/api/v1/handoff/status' ||
      path == '/api/v1/handoff/chat' ||
      path.startsWith('/api/v1/handoff/approvals/');

  /// Отдаёт страницу компаньона без кеширования.
  void _serveCompanionPage(HttpRequest request, HttpResponse response) {
    final language = request.headers.value(HttpHeaders.acceptLanguageHeader);
    final russian = language != null && language.toLowerCase().startsWith('ru');
    response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('referrer-policy', 'no-referrer')
      ..headers.set('x-content-type-options', 'nosniff')
      ..headers.set('x-frame-options', 'DENY')
      ..write(CompanionPage.render(russian: russian));
  }

  /// Отдаёт страницу гостевого экрана без кеширования.
  ///
  /// Страница не должна попадать в кеш и в историю: по ссылке можно открыть
  /// один чат, а после истечения доступа она уже бесполезна.
  void _serveGuestHandoffPage(HttpRequest request, HttpResponse response) {
    final language = request.headers.value(HttpHeaders.acceptLanguageHeader);
    final russian = language != null && language.toLowerCase().startsWith('ru');
    response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('referrer-policy', 'no-referrer')
      ..headers.set('x-content-type-options', 'nosniff')
      ..headers.set('x-frame-options', 'DENY')
      ..write(GuestHandoffPage.render(russian: russian));
  }

  static String? _clientHeader(HttpRequest request, String name) {
    final value = request.headers.value(name);
    if (value == null) return null;
    return String.fromCharCodes(value.codeUnits.take(120));
  }

  static String _newRequestId() => [
    for (var i = 0; i < 8; i++)
      _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  void _writeAccess(
    HttpRequest request, {
    required String requestId,
    required String event,
    required String auth,
    required int status,
    required int durationMs,
    String? token,
    String? clientSession,
    String? error,
  }) {
    final log = accessLog;
    if (log == null) return;
    final clientId = _clientId(request);
    log.write({
      'ts': DateTime.now().toUtc().toIso8601String(),
      'event': event,
      'requestId': requestId,
      'method': request.method,
      'path': request.uri.path,
      'status': status,
      'durationMs': durationMs,
      'remote': request.connectionInfo?.remoteAddress.address ?? '',
      'clientApp': _clientHeader(request, 'x-client-app'),
      'clientPackage': _clientHeader(request, 'x-client-package'),
      'clientVersion': _clientHeader(request, 'x-client-version'),
      'clientBuild': _clientHeader(request, 'x-client-build'),
      'clientPlatform': _clientHeader(request, 'x-client-platform'),
      'instanceId': instanceId,
      'deviceId': _deviceId(request),
      'clientId': clientId.isEmpty ? null : ApiAccessLog.fingerprint(clientId),
      'clientSession': clientSession == null
          ? null
          : ApiAccessLog.fingerprint(clientSession),
      'auth': auth,
      'token': token,
      'error': error,
    });
  }

  static const _clientSessionHeader = 'x-client-session';

  /// Health, проверка демона и рукопожатие не могут требовать сессию:
  /// health открыт, probe и handshake работают по Bearer-токену.
  bool _sessionExempt(HttpRequest request) =>
      (request.method == 'GET' && request.uri.path == '/api/v1/health') ||
      (request.method == 'GET' && request.uri.path == '/api/v1/client/probe') ||
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/handshake') ||
      // Погашение кода сопряжения не может требовать сессию: устройство
      // приходит без неё именно потому, что ещё не допущено. Запрос всё равно
      // требует Bearer-токен, как и рукопожатие.
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/pairing/claim') ||
      // Снятие требования одноразовым ключом работает без сессии: именно
      // когда все ключи устройств потеряны, сессию создать нечем.
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/trust/recover') ||
      // WebSocket браузера не умеет присылать X-Client-Session. Поток
      // диктовки авторизуется Bearer-токеном через subprotocol, а сессию
      // проверяет прикладной hello-фрейм до открытия модели.
      (request.method == 'GET' && request.uri.path == '/api/v1/speech/stream');

  /// Разрешено ли монитору менять запрос.
  ///
  /// Чтение открыто всегда. Из записи остаются только продление присутствия,
  /// подписки на тяжёлые события, обновление собственного манифеста и закрытие
  /// сессии: без них монитор либо истечёт, либо начнёт получать лишний трафик.
  /// Всё остальное меняет общее состояние и отклоняется кодом
  /// `monitor_read_only`; манифест — описание интерфейса, а не данные агента.
  static bool _monitorMayMutate(HttpRequest request) {
    if (request.method == 'GET' || request.method == 'HEAD') return true;
    final path = request.uri.path;
    if (request.method == 'DELETE' && path == '/api/v1/client/session') {
      return true;
    }
    return request.method == 'PUT' &&
        (path == '/api/v1/client/session' ||
            path == '/api/v1/client/subscriptions' ||
            // Манифест — описание интерфейса, а не общее состояние: доска
            // тоже может потерять или получить поверхность без права записи.
            path == '/api/v1/client/capabilities');
  }

  /// Стабильный id установки из `X-Client-Id`.
  ///
  /// Заголовок необязателен: старый клиент присылает только отпечаток
  /// `X-Client-*`, и тогда группировка идёт по `deviceId`. Значение
  /// ограничиваем безопасным набором символов, чтобы оно не ломало JSON и
  /// подписи интерфейса.
  static String _clientId(HttpRequest request) {
    final raw = _clientHeader(request, 'x-client-id');
    if (raw == null) return '';
    final cleaned = raw.replaceAll(RegExp('[^A-Za-z0-9._-]'), '').trim();
    return cleaned.length <= 64
        ? cleaned
        : String.fromCharCodes(cleaned.codeUnits.take(64));
  }

  /// Короткий отпечаток `X-Client-*`.
  ///
  /// Это не стабильный идентификатор устройства: две вкладки одного браузера
  /// обычно дают один отпечаток, а обновление приложения его меняет. Нужен
  /// только для группировки сессий и журнала.
  static String _deviceId(HttpRequest request) {
    final parts = [
      _clientHeader(request, 'x-client-app') ?? '',
      _clientHeader(request, 'x-client-package') ?? '',
      _clientHeader(request, 'x-client-version') ?? '',
      _clientHeader(request, 'x-client-build') ?? '',
      _clientHeader(request, 'x-client-platform') ?? '',
    ];
    final digest = sha256.convert(utf8.encode(parts.join('\u001f')));
    return String.fromCharCodes(digest.toString().codeUnits.take(16));
  }

  /// Подсказка имени устройства из `X-Client-Name`.
  ///
  /// Имя может быть на любом языке, поэтому фильтр отличается от `clientId`:
  /// убираются только управляющие символы, а длина ограничена так же, как в
  /// реестре устройств.
  static String _clientName(HttpRequest request) {
    final raw = _clientHeader(request, 'x-client-name');
    if (raw == null) return '';
    String decoded;
    try {
      // Клиент кодирует имя как компонент URL: HTTP-заголовок не рассчитан на
      // произвольный Unicode. Старый клиент мог прислать сырую ASCII-строку —
      // её тоже принимаем.
      decoded = Uri.decodeComponent(raw);
    } on FormatException {
      // Неполный UTF-8 в percent-последовательности.
      decoded = raw;
    } on ArgumentError {
      // Некорректный percent-код вроде `%` или `%ZZ`: заголовок не должен
      // превращать рукопожатие в 500.
      decoded = raw;
    }
    return ClientDevice.sanitizeName(decoded);
  }

  static ClientSessionInfo _clientInfo(HttpRequest request) =>
      ClientSessionInfo(
        deviceId: _deviceId(request),
        clientId: _clientId(request),
        app: _clientHeader(request, 'x-client-app') ?? '',
        package: _clientHeader(request, 'x-client-package') ?? '',
        version: _clientHeader(request, 'x-client-version') ?? '',
        build: _clientHeader(request, 'x-client-build') ?? '',
        platform: _clientHeader(request, 'x-client-platform') ?? '',
        name: _clientName(request),
      );

  /// Публикует изменение общей области, склеивая близкие всплески.
  ///
  /// Задержка в несколько десятков миллисекунд незаметна интерфейсу, но
  /// поток сообщений агента больше не заставляет каждое окно перечитывать
  /// список чатов на каждое сообщение.
  void _emitState(String area) {
    if (_stateEvents.isClosed) return;
    _pendingStateAreas.add(area);
    _scheduleStateFlush();
  }

  /// Запускает общее окно отправки областей и отложенных `chatChanged`.
  void _scheduleStateFlush() {
    _stateFlushTimer ??= Timer(
      const Duration(milliseconds: 50),
      _flushStateAreas,
    );
  }

  void _flushStateAreas() {
    _stateFlushTimer?.cancel();
    _stateFlushTimer = null;
    if (_stateEvents.isClosed) return;
    final areas = [..._pendingStateAreas];
    _pendingStateAreas.clear();
    for (final area in areas) {
      if (_stateEvents.isClosed) return;
      _stateEvents.add(_StateChanged(area));
    }
    // `chatChanged` идёт следом за областями: подписчики списков сначала
    // видят изменение ресурса, а затем уточнение по конкретному чату.
    final chatIds = [..._pendingChatChanges];
    _pendingChatChanges.clear();
    for (final chatId in chatIds) {
      if (_stateEvents.isClosed) return;
      _stateEvents.add(_ChatChanged(chatId));
    }
  }

  /// Сообщает всем клиентам, что чат удалён. Экран, где он был открыт,
  /// закрывает маршрут и очищает черновик, а не остаётся на пустой загрузке.
  void _emitChatDeleted(String chatId) {
    if (!_stateEvents.isClosed) _stateEvents.add(_ChatDeleted(chatId));
  }

  /// Откладывает `chatChanged` в то же окно, что и `stateAreaChanged`.
  ///
  /// Общий список чатов должен сначала увидеть изменение ресурса, поэтому
  /// `chatChanged` отправляется в конце окна, после областей. Микрозадача
  /// здесь не подходит: `_emitState` теперь откладывает области на таймер, и
  /// `chatChanged` обогнал бы их.
  void _scheduleChatChanged(String chatId) {
    if (_stateEvents.isClosed) return;
    _pendingChatChanges.add(chatId);
    _scheduleStateFlush();
  }

  Future<void> _route(HttpRequest request) async {
    final path = request.uri.pathSegments;
    if (path.length < 3 || path.first != 'api' || path[1] != 'v1') {
      throw const AgentApiException(
        HttpStatus.notFound,
        'not_found',
        'unknown endpoint',
      );
    }
    final rest = path.sublist(3);
    switch (path[2]) {
      case 'speech':
        return _routeSpeech(request, rest);
      case 'mcp':
        if (rest.isEmpty && request.method == 'GET') return _mcp(request);
        if (rest.firstOrNull == 'import' &&
            rest.length == 1 &&
            request.method == 'POST') {
          return _mcpImport(request);
        }
        if (rest.firstOrNull == 'export' &&
            rest.length == 1 &&
            request.method == 'GET') {
          return _mcpExport(request);
        }
        if (rest.firstOrNull == 'ready' &&
            rest.length == 1 &&
            request.method == 'POST') {
          return _mcpReady(request);
        }
        if (rest.length >= 2 && rest.first == 'servers') {
          final id = rest[1];
          if (rest.length == 2) {
            if (request.method == 'PUT') return _saveMcpServer(request, id);
            if (request.method == 'DELETE') {
              return _deleteMcpServer(request, id);
            }
          }
          if (rest.length == 3 &&
              rest[2] == 'restart' &&
              request.method == 'POST') {
            return _restartMcpServer(request, id);
          }
          if (rest.length == 4 &&
              rest[2] == 'tools' &&
              rest[3] == 'refresh' &&
              request.method == 'POST') {
            return _refreshMcpTools(request, id);
          }
        }
      case 'plugins':
        if (rest.isEmpty && request.method == 'GET') return _plugins(request);
        if (rest.length == 1 &&
            rest.first == 'enabled' &&
            request.method == 'PUT') {
          return _setPluginsEnabled(request);
        }
        if (rest.length == 1 &&
            rest.first == 'refresh' &&
            request.method == 'POST') {
          return _refreshPlugins(request);
        }
        if (rest.length == 2) {
          final id = rest.first;
          if (rest[1] == 'settings') {
            if (request.method == 'GET') return _pluginSettings(request, id);
            if (request.method == 'PUT') {
              return _savePluginSettings(request, id);
            }
          }
          if (rest[1] == 'missing-dependencies' && request.method == 'GET') {
            return _pluginMissing(request, id);
          }
          if (rest[1] == 'dependents' && request.method == 'GET') {
            return _pluginDependents(request, id);
          }
        }
        if (rest.length == 3 && rest[1] == 'secrets') {
          final id = rest.first;
          final name = rest[2];
          if (request.method == 'GET') {
            return _pluginSecretExists(request, id, name);
          }
          if (request.method == 'PUT') {
            return _savePluginSecret(request, id, name);
          }
        }
      case 'security':
        if (rest.length == 1 &&
            rest.first == 'audit' &&
            request.method == 'GET') {
          return _securityAudit(request);
        }
      case 'push':
        if (rest.isEmpty && request.method == 'GET') {
          return _pushSettings(request);
        }
        if (rest.isEmpty && request.method == 'PUT') {
          return _savePushSettings(request);
        }
        if (rest.length == 1 &&
            rest.first == 'test' &&
            request.method == 'POST') {
          return _testPush(request);
        }
      case 'hosts':
        if (rest.isEmpty && request.method == 'GET') return _hosts(request);
        if (rest.length == 1) {
          if (request.method == 'PUT') return _saveHost(request, rest.first);
          if (request.method == 'DELETE') {
            await _requireHostsApi().deleteHost(rest.first);
            return _json(request.response, HttpStatus.noContent, {});
          }
        }
        if (rest.length == 2 && rest[1] == 'test' && request.method == 'POST') {
          return _testHost(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'trust' && request.method == 'PUT') {
          return _trustHost(request, rest.first);
        }
      case 'projects':
        return _routeProjects(request, rest);
      case 'policy-profiles':
        if (rest.isEmpty && request.method == 'GET') {
          return _policyProfiles(request);
        }
        if (rest.length == 1) {
          if (request.method == 'PUT') {
            return _savePolicyProfile(request, rest.first);
          }
          if (request.method == 'DELETE') {
            await _requireProjectsApi().deletePolicyProfile(rest.first);
            return _json(request.response, HttpStatus.noContent, {});
          }
        }
      case 'data':
        if (rest.length == 1 &&
            rest.first == 'usage' &&
            request.method == 'GET') {
          return _dataUsage(request);
        }
        if (rest.length == 2 &&
            rest.first == 'history' &&
            rest[1] == 'clear' &&
            request.method == 'POST') {
          return _clearHistory(request);
        }
        if (rest.length == 2 &&
            rest.first == 'settings' &&
            rest[1] == 'reset' &&
            request.method == 'POST') {
          return _resetSettings(request);
        }
      case 'actions':
        return _routeActions(request, rest);
      case 'settings':
        if (rest.isEmpty && request.method == 'GET') return _settings(request);
        if (rest.isEmpty && request.method == 'PUT') {
          return _writeSettings(request);
        }
        if (rest.length == 1 &&
            rest.first == 'pinned' &&
            request.method == 'PUT') {
          return _savePinned(request);
        }
        if (rest.length == 1 &&
            rest.first == 'steps' &&
            request.method == 'PUT') {
          return _saveSteps(request);
        }
        if (rest.length == 1 &&
            rest.first == 'limits' &&
            request.method == 'PUT') {
          return _saveLimits(request);
        }
        if (rest.length == 1 &&
            rest.first == 'denylist' &&
            request.method == 'PUT') {
          return _saveDenylist(request);
        }
        if (rest.length == 1 &&
            rest.first == 'security-profile' &&
            request.method == 'PUT') {
          return _saveSecurityProfile(request);
        }
        if (rest.length == 1 && request.method == 'PUT') {
          return _saveSetting(request, rest.first);
        }
      case 'providers':
        if (rest.isEmpty && request.method == 'GET') {
          return _providerStatuses(request);
        }
        if (rest.length == 1 && request.method == 'GET') {
          return _providerStatus(request, rest.first);
        }
        if (rest.length == 1 && request.method == 'PUT') {
          return _saveProvider(request, rest.first);
        }
        if (rest.length == 2 &&
            rest[1] == 'check' &&
            request.method == 'POST') {
          return _checkProvider(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'key' && request.method == 'POST') {
          return _saveProviderApiKey(request, rest.first);
        }
        if (rest.length == 2 &&
            rest[1] == 'key' &&
            request.method == 'DELETE') {
          await _requireSettingsApi().deleteProviderApiKey(rest.first);
          return _json(request.response, HttpStatus.noContent, {});
        }
      case 'models':
        if (rest.isEmpty && request.method == 'GET') return _models(request);
        if (rest.length == 1 &&
            rest.first == 'runtime' &&
            request.method == 'GET') {
          return _modelRuntime(request);
        }
        if (rest.length == 2 &&
            rest.first == 'runtime' &&
            (rest[1] == 'load' || rest[1] == 'unload') &&
            request.method == 'POST') {
          return _modelRuntimeAction(request, rest[1]);
        }
        if (rest.length == 1 &&
            rest.first == 'remember' &&
            request.method == 'POST') {
          return _rememberModels(request);
        }
        if (rest.length == 1 &&
            rest.first == 'refresh' &&
            request.method == 'POST') {
          return _refreshModels(request);
        }
        if (rest.length == 1 &&
            rest.first == 'files' &&
            request.method == 'GET') {
          return _modelFiles(request);
        }
        if (rest.length == 2 && rest.first == 'files') {
          if (rest[1] == 'install' && request.method == 'POST') {
            return _installModelFile(request);
          }
          if (rest[1] == 'import' && request.method == 'POST') {
            return _importModelFile(request);
          }
          if (rest[1] == 'cancel' && request.method == 'POST') {
            return _cancelModelFile(request);
          }
          if (rest[1] == 'clear' && request.method == 'POST') {
            return _clearModelFiles(request);
          }
          if (rest[1] == 'auto-unload' && request.method == 'PUT') {
            return _saveModelAutoUnload(request);
          }
          if (request.method == 'PATCH') {
            return _updateModelFile(request, rest[1]);
          }
          if (request.method == 'DELETE') {
            return _deleteModelFile(request, rest[1]);
          }
        }
      case 'client':
        return _routeClient(request, rest);
      case 'companion':
        return _routeCompanion(request, rest);
      case 'handoff':
        return _routeGuestHandoff(request, rest);
      case 'search':
        if (rest.isEmpty && request.method == 'GET') return _search(request);
      case 'chats':
        return _routeChats(request, rest);
      case 'attention':
        return _routeAttention(request, rest);
      case 'agent':
        return _routeAgent(request, rest);
      case 'approvals':
        if (rest.length == 2 &&
            rest[1] == 'decision' &&
            request.method == 'PUT') {
          return _approval(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'draft' && request.method == 'PUT') {
          return _cardDraft(request, rest.first, _InteractionCard.approval);
        }
      case 'questions':
        if (rest.length == 2 &&
            rest[1] == 'answer' &&
            request.method == 'PUT') {
          return _answer(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'draft' && request.method == 'PUT') {
          return _cardDraft(request, rest.first, _InteractionCard.question);
        }
      case 'edit-file-changes':
        if (rest.length == 2 &&
            rest[1] == 'decision' &&
            request.method == 'PUT') {
          return _editFileChanges(request, rest.first);
        }
      case 'events':
        if (rest.isEmpty && request.method == 'GET') return _events(request);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown endpoint',
    );
  }

  /// Версия прикладного протокола потока диктовки.
  static const _speechProtocol = 1;

  /// Закрытие сокета с ошибкой в запросе или неподходящей сессией.
  static const _speechCloseBadRequest = 4400;
  static const _speechCloseSession = 4401;

  /// Поток замолчал: клиент не прислал ни одного фрейма за отведённое время.
  static const _speechCloseIdle = 4408;

  /// HTTP-код для доменной ошибки распознавания.
  ///
  /// Клиент показывает код, поэтому `model_missing` и `unsupported` должны
  /// отличаться от общей ошибки транскрипции.
  static int _speechStatus(String code) => switch (code) {
    'unknown_model' ||
    'model_missing' ||
    'huggingface_not_found' => HttpStatus.notFound,
    'model_not_ready' => HttpStatus.conflict,
    'incomplete_manifest' ||
    'invalid_model_id' ||
    'streaming_model_required' ||
    'huggingface_bad_repo' ||
    'huggingface_bad_response' => HttpStatus.badRequest,
    'validation_failed' ||
    'transcription_failed' => HttpStatus.unprocessableEntity,
    'edit_too_large' => HttpStatus.unprocessableEntity,
    'edit_failed' => HttpStatus.badGateway,
    'edit_unavailable' => HttpStatus.serviceUnavailable,
    'huggingface_auth' => HttpStatus.badGateway,
    'huggingface_unavailable' ||
    'huggingface_failed' => HttpStatus.serviceUnavailable,
    'unsupported' => HttpStatus.notImplemented,
    _ => HttpStatus.internalServerError,
  };

  Future<void> _routeSpeech(HttpRequest request, List<String> rest) async {
    final api = speechApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'speech_unsupported',
        'speech recognition is not available on this agent',
      );
    }
    if (rest.isEmpty && request.method == 'GET') {
      return _speechCatalog(request, api);
    }
    if (rest.length == 1 &&
        rest.first == 'hugging-face' &&
        request.method == 'POST') {
      final body = await _body(request);
      final repo = _string(body, 'repo');
      final repository = await api.inspectSpeechRepository(repo);
      return _json(request.response, HttpStatus.ok, repository.toJson());
    }
    if (rest.length == 1 &&
        rest.first == 'models' &&
        request.method == 'POST') {
      final body = await _body(request);
      final raw = body['manifest'] is Map ? body['manifest'] : body;
      if (raw is! Map) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_manifest',
          'speech model manifest is required',
        );
      }
      final manifest = SpeechModelManifest.forInstallation(
        Map<String, dynamic>.from(raw),
      );
      if (manifest.id.isEmpty || !manifest.isComplete) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_manifest',
          'model id and all required files are required',
        );
      }
      await api.saveSpeechModel(manifest);
      return _json(request.response, HttpStatus.created, {'id': manifest.id});
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'validate' &&
        request.method == 'POST') {
      await api.validateSpeechModel(rest[1]);
      return _json(request.response, HttpStatus.accepted, {
        'started': true,
        'id': rest[1],
      });
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'install' &&
        request.method == 'POST') {
      await api.installSpeechModel(rest[1]);
      return _json(request.response, HttpStatus.accepted, {
        'started': true,
        'id': rest[1],
      });
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'cancel' &&
        request.method == 'POST') {
      await api.cancelSpeechModelInstall(rest[1]);
      return _json(request.response, HttpStatus.ok, {'cancelled': true});
    }
    if (rest.length == 2 &&
        rest.first == 'models' &&
        request.method == 'DELETE') {
      await api.removeSpeechModel(rest[1]);
      return _json(request.response, HttpStatus.ok, {'removed': true});
    }
    if (rest.length == 1 && rest.first == 'model' && request.method == 'PUT') {
      final body = await _body(request);
      final id = _string(body, 'id');
      await api.selectSpeechModel(id);
      return _json(request.response, HttpStatus.ok, {'selectedId': id});
    }
    if (rest.length == 1 &&
        rest.first == 'transcribe' &&
        request.method == 'POST') {
      return _speechTranscribe(request, api);
    }
    if (rest.length == 1 && rest.first == 'edit' && request.method == 'POST') {
      return _speechEdit(request, api);
    }
    if (rest.length == 1 && rest.first == 'stream' && request.method == 'GET') {
      return _speechStream(request, api);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown speech endpoint',
    );
  }

  Future<void> _speechCatalog(HttpRequest request, SpeechApi api) async {
    final catalog = await api.speechCatalog();
    _json(request.response, HttpStatus.ok, {
      'supported': catalog.supported,
      'supportsModelManifests': catalog.supportsModelManifests,
      'supportsDictationEditing': catalog.supportsDictationEditing,
      'selectedId': catalog.selectedId,
      'error': catalog.error,
      'models': [
        for (final model in catalog.models)
          {
            'id': model.id,
            'title': model.title,
            'kind': model.kind.name,
            'family': model.manifest.family.name,
            'modelType': model.manifest.modelType,
            'languages': model.languages,
            'sizeBytes': model.sizeBytes,
            'status': model.status.name,
            'installed': model.installed,
            'installing': model.installing,
            'validating': model.validating,
            'filesComplete': model.filesComplete,
            'receivedBytes': model.receivedBytes,
            'error': model.error,
            'validationError': model.validationError,
            'validationLog': model.validationLog,
            'manifest': model.manifest.toJson(),
          },
      ],
    });
  }

  Future<void> _speechTranscribe(HttpRequest request, SpeechApi api) async {
    final model = request.uri.queryParameters['model'];
    if (model == null || model.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_model',
        'query parameter "model" is required',
      );
    }
    final sampleRate = _speechSampleRate(request);
    final bytes = await _readBytes(request);
    final text = await api.transcribeSpeech(
      modelId: model,
      pcm16: bytes,
      sampleRate: sampleRate,
    );
    _json(request.response, HttpStatus.ok, {'text': text});
  }

  /// Применяет новую фразу к черновику поля ввода.
  ///
  /// Редактор живёт на агенте: модель и ключи провайдера не покидают хост.
  /// Клиент присылает текущий черновик и историю решений, потому что сессией
  /// владеет экран, а не сервер.
  Future<void> _speechEdit(HttpRequest request, SpeechApi api) async {
    final body = await _body(request);
    final DictationEditRequest edit;
    try {
      edit = DictationEditRequest.fromJson(body);
    } on FormatException catch (error, stack) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.badRequest,
          'bad_dictation_edit',
          error.message,
        ),
        stack,
      );
    }
    if (edit.text.length > DictationEditLimits.maxTextChars) {
      throw const AgentApiException(
        HttpStatus.unprocessableEntity,
        'edit_too_large',
        'the draft is too large for a voice edit',
      );
    }
    if (edit.transcript.length > DictationEditLimits.maxTranscriptChars) {
      throw const AgentApiException(
        HttpStatus.unprocessableEntity,
        'edit_too_large',
        'the transcript is too large for a voice edit',
      );
    }
    final result = await api.editDictation(edit);
    _json(request.response, HttpStatus.ok, result.toJson());
  }

  /// Частота записи из запроса.
  ///
  /// Значение уходит в нативный декодер и в размер буфера тишины при
  /// завершении потока, поэтому мусор и отрицательные числа отсекаются на
  /// входе, а не падают внутри worker-изолята.
  int _speechSampleRate(HttpRequest request) {
    final raw = request.uri.queryParameters['sampleRate'];
    if (raw == null || raw.isEmpty) return 16000;
    final sampleRate = int.tryParse(raw);
    if (sampleRate == null || sampleRate < 8000 || sampleRate > 48000) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_sample_rate',
        'sampleRate must be between 8000 and 48000',
      );
    }
    return sampleRate;
  }

  Future<void> _speechStream(HttpRequest request, SpeechApi api) async {
    final model = request.uri.queryParameters['model'];
    if (model == null || model.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_model',
        'query parameter "model" is required',
      );
    }
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'websocket_required',
        'speech stream requires a WebSocket upgrade',
      );
    }
    final sampleRate = _speechSampleRate(request);
    final socket = await WebSocketTransformer.upgrade(
      request,
      protocolSelector: (protocols) =>
          protocols.contains('pw-speech-v1') ? 'pw-speech-v1' : null,
    );
    unawaited(_pumpSpeechSocket(socket, api, model, sampleRate));
  }

  /// Читает текстовый JSON-фрейм потока диктовки.
  Map<String, dynamic>? _decodeSpeechFrame(Object? message) {
    if (message is! String) return null;
    try {
      final decoded = jsonDecode(message);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  /// Ведёт прикладной протокол поверх WebSocket.
  ///
  /// Первый текстовый фрейм — `hello` с id клиентской сессии. Только после
  /// проверки сессии открывается модель и отправляется `ready`. Клиент может
  /// прислать `session` с новым id после повторного рукопожатия, не разрывая
  /// поток. Бинарные кадры — PCM16LE, `stop` завершает распознавание, а
  /// `cancel` закрывает без результата. Если после `ready` нет ни одного
  /// фрейма дольше [speechIdleTimeout], сокет закрывается с `idle_timeout`.
  Future<void> _pumpSpeechSocket(
    WebSocket socket,
    SpeechApi api,
    String model,
    int sampleRate,
  ) async {
    SpeechStreamHandle? handle;
    StreamSubscription<SpeechStreamEvent>? events;
    String? deviceKey;
    String? wsSessionId;
    Timer? hello;
    Timer? idle;

    void send(Map<String, Object?> message) {
      if (socket.readyState == WebSocket.open) socket.add(jsonEncode(message));
    }

    void sendError(String code, String message) {
      send({'type': 'error', 'code': code, 'message': message});
    }

    Future<void> closeWith(int code, String reason) async {
      if (socket.readyState == WebSocket.open) {
        await socket.close(code, reason);
      }
    }

    void resetIdle() {
      idle?.cancel();
      idle = Timer(speechIdleTimeout, () {
        sendError('idle_timeout', 'no frames received');
        unawaited(closeWith(_speechCloseIdle, 'idle_timeout'));
      });
    }

    hello = Timer(speechHelloTimeout, () {
      sendError('hello_timeout', 'hello frame is required');
      unawaited(closeWith(_speechCloseBadRequest, 'hello_timeout'));
    });

    try {
      await for (final message in socket) {
        if (handle == null) {
          hello?.cancel();
          hello = null;
          final decoded = _decodeSpeechFrame(message);
          final sessionId = decoded?['sessionId'];
          final protocol = decoded?['protocol'];
          if (decoded == null ||
              decoded['type'] != 'hello' ||
              (protocol != null &&
                  (protocol is! num || protocol.toInt() != _speechProtocol)) ||
              sessionId is! String ||
              sessionId.isEmpty) {
            sendError('bad_hello', 'first frame must be hello');
            await closeWith(_speechCloseBadRequest, 'bad_hello');
            return;
          }
          final lookup = _clientSessions.touch(sessionId);
          final session = lookup.session;
          if (session == null) {
            final code = lookup.problem == ClientSessionProblem.expired
                ? 'session_expired'
                : 'session_unknown';
            sendError(code, 'client session is not active');
            await closeWith(_speechCloseSession, code);
            return;
          }
          deviceKey = ClientSessionRegistry.deviceKeyOf(session);
          try {
            handle = await api.openSpeechStream(model, sampleRate: sampleRate);
          } on SpeechException catch (error) {
            sendError(error.code, error.message);
            await closeWith(WebSocketStatus.internalServerError, error.code);
            return;
          } on Object catch (error, stack) {
            AppLog.root.warning('cannot open speech stream', error, stack);
            sendError('recognition_failed', '$error');
            await closeWith(
              WebSocketStatus.internalServerError,
              'recognition_failed',
            );
            return;
          }
          if (socket.readyState != WebSocket.open) return;
          final stream = handle;
          events = stream.events.listen(
            (event) {
              if (socket.readyState != WebSocket.open) return;
              socket.add(
                jsonEncode({
                  'type': switch (event.type) {
                    SpeechStreamEventType.partial => 'partial',
                    SpeechStreamEventType.segmentFinal => 'segment',
                    SpeechStreamEventType.finalText => 'final',
                    SpeechStreamEventType.error => 'error',
                  },
                  'text': event.text,
                  'message': event.error,
                }),
              );
            },
            onError: (Object error) {
              sendError('recognition_failed', '$error');
            },
          );
          wsSessionId = 'ws-${_newRequestId()}';
          send({
            'type': 'ready',
            'protocol': _speechProtocol,
            'wsSessionId': wsSessionId,
            'idleTimeoutMs': speechIdleTimeout.inMilliseconds,
          });
          resetIdle();
          continue;
        }

        resetIdle();
        if (message is List<int>) {
          handle.addPcm16(Uint8List.fromList(message));
          continue;
        }
        if (message is! String) continue;
        final decoded = _decodeSpeechFrame(message);
        if (decoded == null) continue;
        switch (decoded['type']) {
          case 'session':
            final nextSessionId = decoded['sessionId'];
            if (nextSessionId is! String || nextSessionId.isEmpty) {
              sendError('bad_session', 'sessionId is required');
              await closeWith(_speechCloseBadRequest, 'bad_session');
              return;
            }
            final lookup = _clientSessions.touch(nextSessionId);
            final session = lookup.session;
            if (session == null) {
              final code = lookup.problem == ClientSessionProblem.expired
                  ? 'session_expired'
                  : 'session_unknown';
              sendError(code, 'client session is not active');
              await closeWith(_speechCloseSession, code);
              return;
            }
            final nextDeviceKey = ClientSessionRegistry.deviceKeyOf(session);
            if (deviceKey != null && nextDeviceKey != deviceKey) {
              sendError(
                'session_mismatch',
                'session belongs to another device',
              );
              await closeWith(_speechCloseSession, 'session_mismatch');
              return;
            }
            deviceKey = nextDeviceKey;
            send({
              'type': 'session-ok',
              'sessionId': session.id,
              'wsSessionId': wsSessionId,
            });
          case 'stop':
            idle?.cancel();
            final text = await handle.finish();
            if (socket.readyState == WebSocket.open) {
              socket.add(jsonEncode({'type': 'final', 'text': text}));
              await socket.close(WebSocketStatus.normalClosure);
            }
            return;
          case 'cancel':
            idle?.cancel();
            await handle.cancel();
            await closeWith(WebSocketStatus.normalClosure, 'cancelled');
            return;
        }
      }
    } on Object catch (error, stack) {
      AppLog.root.warning('speech websocket failed', error, stack);
    } finally {
      hello?.cancel();
      idle?.cancel();
      await events?.cancel();
      await handle?.cancel();
    }
  }

  Future<void> _routeClient(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 && rest.first == 'probe' && request.method == 'GET') {
      return _probe(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handshake' &&
        request.method == 'POST') {
      return _handshake(request);
    }
    if (rest.length == 1 &&
        rest.first == 'session' &&
        request.method == 'PUT') {
      return _heartbeat(request);
    }
    if (rest.length == 1 &&
        rest.first == 'session' &&
        request.method == 'DELETE') {
      return _deleteSession(request);
    }
    if (rest.length == 2 &&
        rest.first == 'sessions' &&
        request.method == 'DELETE') {
      return _deleteOtherSession(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'sessions' &&
        request.method == 'GET') {
      return _clientSessionList(request);
    }
    if (rest.length == 1 &&
        rest.first == 'capabilities' &&
        request.method == 'PUT') {
      return _updateCapabilities(request);
    }
    if (rest.length == 1 &&
        rest.first == 'devices' &&
        request.method == 'GET') {
      return _clientDeviceList(request);
    }
    if (rest.length == 2 &&
        rest.first == 'devices' &&
        rest[1] == 'trust' &&
        request.method == 'PUT') {
      return _setTrustRequired(request);
    }
    if (rest.length == 2 &&
        rest.first == 'trust' &&
        rest[1] == 'recover' &&
        request.method == 'POST') {
      return _recoverTrust(request);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[1] == 'self' &&
        rest[2] == 'pair' &&
        request.method == 'POST') {
      return _pairCurrentDevice(request);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'approval-policy' &&
        request.method == 'PUT') {
      return _setApprovalPolicy(request, rest[1]);
    }
    if (rest.length == 2 && rest.first == 'devices') {
      if (request.method == 'PATCH') {
        return _renameClientDevice(request, rest[1]);
      }
    }
    if (rest.length == 3 && rest.first == 'devices' && rest[2] == 'control') {
      if (request.method == 'PUT') {
        return _takeControl(request, rest[1]);
      }
      if (request.method == 'DELETE') {
        return _releaseControl(request, rest[1]);
      }
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'trust' &&
        request.method == 'DELETE') {
      return _revokeDeviceTrust(request, rest[1]);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'sessions' &&
        request.method == 'DELETE') {
      return _deleteClientDeviceSessions(request, rest[1]);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        rest[1] == 'claim' &&
        request.method == 'POST') {
      return _claimPairing(request);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        rest[1] == 'start' &&
        request.method == 'POST') {
      return _startPairing(request);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        request.method == 'DELETE') {
      return _cancelPairing(request, rest[1]);
    }
    if (rest.length == 3 && rest.first == 'devices' && rest[2] == 'push') {
      return _routeDevicePush(request, rest[1]);
    }
    if (rest.length == 4 &&
        rest.first == 'devices' &&
        rest[2] == 'push' &&
        rest[3] == 'test' &&
        request.method == 'POST') {
      return _testDevicePush(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'subscriptions' &&
        request.method == 'PUT') {
      return _updateChatSubscriptions(request);
    }
    if (rest.length == 1 &&
        rest.first == 'follow' &&
        request.method == 'DELETE') {
      return _stopFollowing(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handoffs' &&
        request.method == 'GET') {
      return _listHandoffs(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handoff' &&
        request.method == 'POST') {
      return _requestHandoff(request);
    }
    // Гостевая ссылка на чат: отдельная модель, не сессия и не handoff
    // управления. Маршруты стоят рядом, чтобы клиент видел одну область API.
    if (rest.length == 2 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        request.method == 'POST') {
      return _startGuestHandoff(request);
    }
    if (rest.length == 4 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        rest[3] == 'confirm' &&
        request.method == 'POST') {
      return _confirmGuestHandoff(request, rest[2]);
    }
    if (rest.length == 3 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        request.method == 'DELETE') {
      return _revokeGuestHandoff(request, rest[2]);
    }
    if (rest.length == 3 && rest.first == 'handoff') {
      if (rest[2] == 'accept' && request.method == 'POST') {
        return _acceptHandoff(request, rest[1]);
      }
      if (rest[2] == 'decline' && request.method == 'POST') {
        return _declineHandoff(request, rest[1]);
      }
    }
    if (rest.length == 2 &&
        rest.first == 'handoff' &&
        request.method == 'DELETE') {
      return _cancelHandoff(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'device-requests' &&
        request.method == 'GET') {
      return _listDeviceRequests(request);
    }
    if (rest.length == 1 &&
        rest.first == 'device-requests' &&
        request.method == 'POST') {
      return _createDeviceRequest(request);
    }
    if (rest.length == 3 && rest.first == 'device-requests') {
      if (rest[2] == 'accept' && request.method == 'POST') {
        return _acceptDeviceRequest(request, rest[1]);
      }
      if (rest[2] == 'decline' && request.method == 'POST') {
        return _declineDeviceRequest(request, rest[1]);
      }
    }
    if (rest.length == 2 &&
        rest.first == 'companion' &&
        rest[1] == 'grants' &&
        request.method == 'POST') {
      return _startCompanionGrant(request);
    }
    if (rest.length == 3 &&
        rest.first == 'companion' &&
        rest[1] == 'grants' &&
        request.method == 'DELETE') {
      return _revokeCompanionGrant(request, rest[2]);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown client endpoint',
    );
  }

  /// Проверка живого демона и токена без создания клиентской сессии.
  ///
  /// Нужна локальному GUI: discovery-файл подтверждает только адрес, а
  /// настоящий запрос к API без сессии получает `400 session_required`.
  /// Создавать сессию ради проверки и сразу удалять её — лишние события
  /// присутствия для остальных окон.
  Future<void> _probe(HttpRequest request) {
    _json(request.response, HttpStatus.ok, {
      'ok': true,
      'protocol': clientProtocol,
      'instanceId': instanceId,
      // Новый сервер продолжает SSE по `Last-Event-ID`, а не только
      // перечитывает снимки. Старый клиент поле игнорирует.
      'supportsSseReplay': true,
      'supportsUndo': _supportsUndo,
      'supportsRunControl': _supportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      'supportsMonitor': true,
    });
    return Future<void>.value();
  }

  /// Рукопожатие: сервер сам выдаёт сессию, клиент её только сохраняет.
  ///
  /// `previousSessionId` и `previousSessionSecret` — подсказка для
  /// непрерывности после reload, а не доказательство. Без секрета, выданного
  /// этой же сессии, id не переиспользуется: список сессий не должен
  /// позволять одному окну «усыновить» другое.
  Future<void> _handshake(HttpRequest request) async {
    final body = await _body(request);
    final protocol = body['protocol'] is num
        ? (body['protocol'] as num).toInt()
        : clientProtocol;
    if (protocol != clientProtocol) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'unsupported_protocol',
        'unsupported client protocol',
      );
    }
    final previous = body['previousSessionId'] is String
        ? body['previousSessionId'] as String
        : null;
    final previousSecret = body['previousSessionSecret'] is String
        ? body['previousSessionSecret'] as String
        : null;
    final info = _clientInfo(request);
    // Манифест необязателен: старый клиент поля не присылает, и сервер
    // сохраняет для него прежнее поведение. Явно присланный объект читается
    // строго, поэтому опечатка не расширяет возможности устройства.
    final capabilities = DeviceCapabilities.fromJson(body['capabilities']);
    // Ревизия необязательна вместе с манифестом. Старый клиент её не
    // присылает, а без манифеста номер не имеет смысла.
    final capabilitiesRevision = _nonNegativeInt(body['capabilitiesRevision']);
    // Режим необязателен: старый клиент его не присылает и остаётся обычным
    // экраном. Неизвестное значение тоже считается обычным, чтобы опечатка не
    // превращала рабочую область в монитор без ввода.
    final mode = ClientSessionMode.parse(body['mode']);
    // Доверие проверяется до записи устройства: отклонённое рукопожатие не
    // должно выглядеть в реестре как успешное подключение. Требование
    // действует для всех интерфейсов, включая loopback: неявных исключений
    // нет. Если все ключи потеряны, доступ открывает только одноразовый ключ
    // восстановления.
    final deviceKey = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    final deviceToken = body['deviceToken'];
    final store = clientDevices;
    var trusted = false;
    if (store != null &&
        deviceKey.isNotEmpty &&
        deviceToken is String &&
        deviceToken.isNotEmpty) {
      try {
        trusted = await store.verifyTrust(
          deviceKey,
          _deviceCredentialHash(deviceToken),
        );
      } on Object catch (error, stackTrace) {
        // Сбой хранилища — не отказ ключу: клиент по `device_not_trusted`
        // стирает сохранённый секрет, и временная ошибка базы стоила бы
        // повторного сопряжения. Отдельный код оставляет ключ на месте.
        AppLog.root.warning('cannot verify device credential', error);
        Error.throwWithStackTrace(
          const AgentApiException(
            HttpStatus.serviceUnavailable,
            'device_store_unavailable',
            'cannot verify the device credential',
          ),
          stackTrace,
        );
      }
    }
    if (_trustRequired && !trusted) {
      // Если доверенных устройств не осталось, пускать некуда и некого:
      // клиент по этому коду показывает, что доступ открывает только ключ
      // восстановления, вместо невнятного «устройство не сопряжено».
      if (!_hasTrustedDevices) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'device_trust_degraded',
          'no trusted device is left; open access with a recovery key',
        );
      }
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_trusted',
        'this device is not paired with the agent',
      );
    }
    // Устройство записывается до создания сессии: событие присутствия уже
    // должно нести сохранённое имя, иначе первое подключение показывало бы
    // подпись без имени до следующего heartbeat.
    final device = await _recordDevice(
      info,
      capabilities: capabilities,
      capabilitiesRevision: capabilitiesRevision,
    );
    // Манифест сессии — описание конкретного окна, поэтому авторитетен
    // присланный набор, а не сохранённый в реестре. Ревизия продолжает общий
    // номер устройства: после перезапуска клиент начинает нумерацию с нуля,
    // и без подъёма до сохранённого его следующее обновление выглядело бы
    // устаревшим.
    final deviceRevision = device?.capabilitiesRevision ?? 0;
    final effectiveRevision = capabilities == null
        ? null
        : max(capabilitiesRevision ?? 0, deviceRevision);
    final session = _clientSessions.handshake(
      info: info,
      capabilities: capabilities,
      capabilitiesRevision: effectiveRevision,
      previousSessionId: previous,
      previousSessionSecret: previousSecret,
      trusted: trusted,
      mode: mode,
    );
    _json(request.response, HttpStatus.ok, {
      'sessionId': session.id,
      // Секрет продолжения не попадает в список сессий: клиент хранит его
      // рядом с sessionId и присылает только в рукопожатии.
      'resumeSecret': session.resumeSecret,
      'instanceId': instanceId,
      'deviceId': session.deviceId,
      'clientId': session.clientId,
      'deviceName': device?.name ?? session.clientName,
      'protocol': clientProtocol,
      // Эхо режима: клиент проверяет, что сервер понял `monitor`, а не
      // оставил страницу обычным экраном с правом записи.
      'mode': session.mode.name,
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      'heartbeatIntervalMs': _clientSessions.heartbeatInterval.inMilliseconds,
      // Клиент продолжает нумерацию присутствия с этого значения. Без него
      // reload начинал бы ревизии заново, и сервер отклонял бы новые
      // обновления как устаревшие.
      'presenceRevision': session.presenceRevision,
      // Клиент продолжает нумерацию манифеста с этого значения: reload не
      // должен начинать ревизии заново и получать отказ как устаревший.
      'capabilitiesRevision': session.capabilitiesRevision,
      // Новый сервер принимает обновление манифеста без рукопожатия.
      'supportsCapabilitiesUpdate': true,
      // Новый сервер хранит отдельную политику подтверждений устройства.
      // Старый клиент поле просто не читает.
      'supportsApprovalPolicy': true,
      // Политика конкретного устройства: не выводится из `trusted` и
      // управляется отдельным маршрутом.
      'approvalPolicy': device?.approvalPolicy.wireName ?? 'none',
      'approvalPolicyRevision': device?.approvalPolicyRevision ?? 0,
      // Новый сервер умеет ручной выбор основного устройства. Старый клиент
      // просто не показывает действие, если поля нет.
      'supportsControl': true,
      'controlDeviceKey': _clientSessions.controlDeviceKey,
      // Новый сервер умеет транзакцию handoff. Старый клиент просто не
      // показывает действие, если поля нет.
      'supportsHandoff': true,
      // Новый сервер умеет переносить рабочую область, а не один чат.
      'supportsWorkspace': true,
      // Новый сервер умеет режим слежения вторым экраном.
      'supportsFollow': true,
      // Новый сервер умеет доску состояния без присутствия и права записи.
      'supportsMonitor': true,
      // Новый сервер умеет открыть окно «Добавить с телефона».
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      // Новый сервер продолжает SSE по `Last-Event-ID` и сообщает об этом
      // заголовком `x-sse-replay`.
      'supportsSseReplay': true,
      'supportsUndo': _supportsUndo,
      'supportsRunControl': _supportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      // Новый сервер умеет боковые ветки от сообщения. Старый клиент просто
      // не показывает действие, если поля нет.
      'supportsSideChats': _supportsSideChats,
      // Новый сервер умеет переносить чат на другой Host вместе с папкой.
      'supportsHostHandoff': _supportsHostHandoff,
      // Эхо принятого манифеста. Новый клиент уже знает свои возможности, но
      // ответ позволяет отличить сервер, который понял поле, от старого.
      'capabilities': session.capabilities?.toJson(),
      // Доверие конкретного представления и общая настройка. Клиент по ним
      // решает, показывать ли «сопряжено» и предлагать ли ввод кода.
      'trusted': session.trusted,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
      // Сопряжено ли это представление: клиент потерял ключ — значит, нет,
      // даже если на агенте запись устройства ещё доверенная. По этому полю
      // интерфейс показывает «устройство сопряжено» и предлагает самопарение.
      'devicePaired': session.trusted,
      'canPairCurrentDevice': _canPairSession(session),
    });
  }

  /// Heartbeat и необязательное присутствие: фокус и открытый чат.
  Future<void> _heartbeat(HttpRequest request) async {
    final sessionId = request.headers.value(_clientSessionHeader);
    if (sessionId == null || sessionId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final body = await _body(request);
    // Браузер присылает closing из pagehide. Это не мгновенное удаление:
    // сессия закроется через closeGrace, если reload не успеет вернуться.
    if (body['closing'] == true) {
      final closing = _clientSessions.markClosing(sessionId);
      if (closing == null) {
        throw const AgentApiException(
          HttpStatus.gone,
          'session_expired',
          'session is unknown or expired',
        );
      }
      _json(request.response, HttpStatus.ok, {
        'expiresAt': closing.expiresAt.toUtc().toIso8601String(),
      });
      return;
    }
    final hasActiveChatId = body.containsKey('activeChatId');
    final focused = body['focused'];
    final revision = body['presenceRevision'];
    // Неизвестное значение не должно сделать устройство навсегда неактивным:
    // считаем его отсутствующим и сохраняем прежнее поведение по `focused`.
    final rawVisibility = body['visibility'];
    final visibility = switch (rawVisibility) {
      'foreground' || 'background' || 'locked' => rawVisibility as String,
      _ => null,
    };
    final hasVisibility = visibility != null;
    // Клиент присылает возраст последнего взаимодействия, а не абсолютное
    // время: часы устройства и сервера могут расходиться. Сервер переводит
    // возраст в свою отметку.
    final idleMs = body['idleMs'];
    final hasInteraction = idleMs is num && idleMs.isFinite && idleMs >= 0;
    DateTime? lastInteractionAt;
    if (hasInteraction) {
      // Ограничение защищает от абсурдного значения в теле и переполнения
      // Duration: для решения «активно или нет» достаточно суток.
      final idle = idleMs
          .toDouble()
          .clamp(0.0, const Duration(days: 1).inMilliseconds.toDouble())
          .toInt();
      lastInteractionAt = _clientSessions.now.subtract(
        Duration(milliseconds: idle),
      );
    }
    final atEnd = body['activeChatAtEnd'];
    // Рабочая область необязательна: старый клиент присылает только
    // activeChatId, и для него остаётся прежнее поведение. Список читается
    // строго: неверный тип не должен сбрасывать уже принятый набор.
    final rawOpenChatIds = body['openChatIds'];
    final hasOpenChatIds = rawOpenChatIds is List;
    final openChatIds = <String>{};
    if (hasOpenChatIds) {
      for (final item in rawOpenChatIds) {
        if (item is String && item.isNotEmpty) openChatIds.add(item);
      }
    }
    final activeArea = ClientWorkspaceArea.parse(body['activeArea']);
    final hasActiveArea = activeArea != null;
    final hasActiveProject = body.containsKey('activeProjectId');
    final activeProjectId = body['activeProjectId'];
    // Follow — короткий fingerprint источника. Явный null выключает режим
    // наблюдения, отсутствие поля сохраняет прежнее значение.
    final hasFollowSession = body.containsKey('followSession');
    final followSession = body['followSession'];
    // Верхнее видимое сообщение источника. Явный null означает «у конца
    // ленты»; отсутствие поля не затирает уже опубликованную позицию.
    final hasVisibleSeq = body.containsKey('lastVisibleSeq');
    final rawVisibleSeq = body['lastVisibleSeq'];
    final lastVisibleSeq =
        rawVisibleSeq is num && rawVisibleSeq.isFinite && rawVisibleSeq >= 0
        ? rawVisibleSeq.toInt()
        : null;
    final session = _clientSessions.updatePresence(
      sessionId,
      focused: focused is bool ? focused : null,
      activeChatId: hasActiveChatId && body['activeChatId'] is String
          ? body['activeChatId'] as String
          : null,
      activeChatIdSpecified: hasActiveChatId,
      visibility: visibility,
      visibilitySpecified: hasVisibility,
      lastInteractionAt: lastInteractionAt,
      interactionSpecified: hasInteraction,
      activeChatAtEnd: atEnd is bool ? atEnd : null,
      openChatIds: hasOpenChatIds ? openChatIds : null,
      openChatIdsSpecified: hasOpenChatIds,
      activeArea: activeArea?.name,
      activeAreaSpecified: hasActiveArea,
      activeProjectId: activeProjectId is String && activeProjectId.isNotEmpty
          ? activeProjectId
          : null,
      activeProjectIdSpecified: hasActiveProject,
      followSession: followSession is String && followSession.isNotEmpty
          ? followSession
          : null,
      followSessionSpecified: hasFollowSession,
      lastVisibleSeq: lastVisibleSeq,
      lastVisibleSeqSpecified: hasVisibleSeq,
      revision: revision is num && revision.isFinite ? revision.toInt() : null,
    );
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    _json(request.response, HttpStatus.ok, {
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      // Принятая ревизия. Если клиент отстал (сессию делит другая вкладка),
      // его снимок отклонён как устаревший, и по этому значению он догоняет
      // сервер, а не остаётся незамеченным до перезагрузки.
      'presenceRevision': session.presenceRevision,
    });
  }

  /// Обновляет манифест возможностей без нового рукопожатия.
  ///
  /// Манифест применяется к сессии по её собственной ревизии: у каждого окна
  /// свой номер, и запоздавший запрос этого окна не возвращает отозванную
  /// камеру или кнопки. Общий номер устройства ведёт реестр: сохранённый
  /// манифест меняется только более высокой ревизией и переживает окна без
  /// сессий. Ответ всегда несёт состояние сессии, а номер поднят до
  /// сохранённого, чтобы следующие обновления окна не оказались устаревшими.
  Future<void> _updateCapabilities(HttpRequest request) async {
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'session_required',
        'client session is required',
      );
    }
    final body = await _body(request);
    final revision = _nonNegativeInt(body['capabilitiesRevision']);
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_capabilities_revision',
        'capabilitiesRevision must be a non-negative integer',
      );
    }
    final capabilities = DeviceCapabilities.fromJson(body['capabilities']);
    if (capabilities == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_capabilities',
        'capabilities must be an object',
      );
    }
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    // Ревизия сессии монотонна для этого окна. Ревизия устройства в реестре
    // не должна отклонять манифест отставшего окна: иначе вторая вкладка
    // навсегда теряла бы свои изменения после обновления первой.
    var changed =
        _clientSessions.updateCapabilities(
          session.id,
          capabilities,
          revision,
        ) ??
        false;
    if (changed) {
      // Сначала сохраняем манифест, потом рассылаем снимок: иначе соседнее
      // окно успело бы прочитать событие со старой записью реестра.
      await _persistSessionCapabilities(session);
    }
    // Реестр мог уйти вперёд отдельным запросом соседнего окна. Поднимаем
    // номер сессии до сохранённого, не подменяя её манифест: следующее
    // обновление этого окна тогда сохранится, а не будет отброшено как
    // устаревшее.
    final significantRevision =
        _deviceCache[deviceKey]?.capabilitiesRevision ?? 0;
    if (significantRevision > session.capabilitiesRevision) {
      changed =
          (_clientSessions.updateCapabilities(
                session.id,
                session.capabilities ?? capabilities,
                significantRevision,
              ) ??
              false) ||
          changed;
    }
    if (changed) _clientSessions.notifyChanged();
    _json(request.response, HttpStatus.ok, {
      'accepted': changed,
      'capabilitiesRevision': session.capabilitiesRevision,
      'capabilities': session.capabilities?.toJson(),
    });
  }

  /// Сохраняет принятый манифест сессии в реестр устройств.
  ///
  /// Ошибка хранилища не отменяет обновление в памяти: сессия уже работает с
  /// новым набором, а адресный push сохранит его при следующем рукопожатии.
  Future<void> _persistSessionCapabilities(ClientSession session) async {
    final store = clientDevices;
    final capabilities = session.capabilities;
    if (store == null || capabilities == null) return;
    final key = ClientSessionRegistry.deviceKeyOf(session);
    if (key.isEmpty) return;
    try {
      final device = await store.updateCapabilities(
        id: key,
        capabilities: capabilities,
        revision: session.capabilitiesRevision,
        at: session.lastSeenAt,
      );
      if (device != null) _deviceCache[device.id] = device;
    } on Object catch (error) {
      AppLog.root.warning('cannot persist device capabilities', error);
    }
  }

  Future<void> _deleteSession(HttpRequest request) {
    final sessionId = request.headers.value(_clientSessionHeader);
    if (sessionId != null && sessionId.isNotEmpty) {
      _clientSessions.remove(sessionId);
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Убирает другое подключение по fingerprint из `GET /client/sessions`.
  ///
  /// Это не отзыв доступа: Bearer-токен и возможность пройти рукопожатие
  /// заново остаются. Действие нужно для зависших экранов, которые уже не
  /// держат SSE, но ещё видны в списке до истечения TTL. Сырой `sessionId` в
  /// списке не раскрывается, поэтому поиск идёт по тому же короткому
  /// fingerprint. Повторное удаление и несовпадение fingerprint безопасны:
  /// ответ всегда `204`, чтобы устаревший список не давал ошибку.
  Future<void> _deleteOtherSession(HttpRequest request, String fingerprint) {
    final at = _clientSessions.now;
    for (final session in _clientSessions.list()) {
      if (!session.isExpiredAt(at) &&
          ApiAccessLog.fingerprint(session.id) == fingerprint) {
        _clientSessions.remove(session.id);
        break;
      }
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Ручной выбор не является авторизацией: он только направляет внимание на
  /// конкретное устройство, пока у него есть живой экран. Устройство без
  /// экранов выбрать нельзя, иначе уведомления уходили бы в никуда.
  Future<void> _takeControl(HttpRequest request, String deviceKey) {
    if (!_clientSessions.hasLiveDevice(deviceKey)) {
      final known =
          _deviceCache.containsKey(deviceKey) ||
          _devicePushCache.containsKey(deviceKey);
      throw AgentApiException(
        known ? HttpStatus.conflict : HttpStatus.notFound,
        known ? 'device_offline' : 'device_not_found',
        known
            ? 'the device has no live screens'
            : 'the device is not connected',
      );
    }
    _clientSessions.setControlDevice(deviceKey);
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимает ручной выбор основного устройства.
  ///
  /// Идемпотентно: повторное отпускание и отпускание с другого устройства
  /// возвращают `204`, чтобы устаревший список не показывал ошибку.
  Future<void> _releaseControl(HttpRequest request, String deviceKey) {
    _clientSessions.clearControlDevice(deviceKey);
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок клиентских сессий для диагностики и UI.
  ///
  /// Сырой `sessionId` и `resumeSecret` наружу не отдаются: для списка
  /// достаточно fingerprint. Иначе соседнее окно могло бы попытаться
  /// продолжить чужую сессию, а для UI хватает короткой подписи.
  Future<void> _clientSessionList(HttpRequest request) {
    final current = request.headers.value(_clientSessionHeader);
    final at = _clientSessions.now;
    final sessions = _clientSessions.list();
    final attentionKey = _clientSessions.attentionDeviceKeyAt(at);
    _json(request.response, HttpStatus.ok, {
      'currentSessionId': current == null
          ? null
          : ApiAccessLog.fingerprint(current),
      'instanceId': instanceId,
      'presenceRevision': _clientSessions.revision,
      'supportsControl': true,
      'supportsHandoff': true,
      'supportsWorkspace': true,
      'supportsFollow': true,
      // Новый сервер умеет доску состояния без присутствия и права записи.
      'supportsMonitor': true,
      // Новый сервер хранит политику подтверждений отдельно от доверия.
      'supportsApprovalPolicy': true,
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      'supportsSseReplay': true,
      'supportsUndo': _supportsUndo,
      'supportsRunControl': _supportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      'supportsSideChats': _supportsSideChats,
      // Новый сервер умеет переносить чат на другой Host вместе с папкой.
      'supportsHostHandoff': _supportsHostHandoff,
      'controlDeviceKey': _clientSessions.controlDeviceKey,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
      'devicePaired': _isSessionDevicePaired(_requestSession(request)),
      'canPairCurrentDevice': _canPairCurrentDevice(request),
      'sessions': [
        for (final session in sessions)
          _clientSessionJson(
            session,
            current: session.id == current,
            now: at,
            attentionDeviceKey: attentionKey,
          ),
      ],
      'devices': _clientDevicesJson(currentSessionId: current),
    });
    return Future<void>.value();
  }

  /// Снимок реестра устройств.
  ///
  /// В отличие от списка сессий, здесь остаются и устройства без активных
  /// экранов: последняя активность и имя переживают перезапуск. Маршрут нужен
  /// интерфейсу для офлайн-устройств и будущей адресной доставке уведомлений.
  Future<void> _clientDeviceList(HttpRequest request) {
    final current = request.headers.value(_clientSessionHeader);
    _json(request.response, HttpStatus.ok, {
      'devices': _clientDevicesJson(currentSessionId: current),
      'presenceRevision': _clientSessions.revision,
      'supportsControl': true,
      'supportsHandoff': true,
      'supportsWorkspace': true,
      'supportsFollow': true,
      // Новый сервер умеет доску состояния без присутствия и права записи.
      'supportsMonitor': true,
      // Новый сервер хранит политику подтверждений отдельно от доверия.
      'supportsApprovalPolicy': true,
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      'supportsSseReplay': true,
      'supportsUndo': _supportsUndo,
      'supportsRunControl': _supportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      'supportsSideChats': _supportsSideChats,
      // Новый сервер умеет переносить чат на другой Host вместе с папкой.
      'supportsHostHandoff': _supportsHostHandoff,
      'controlDeviceKey': _clientSessions.controlDeviceKey,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
      'devicePaired': _isSessionDevicePaired(_requestSession(request)),
      'canPairCurrentDevice': _canPairCurrentDevice(request),
    });
    return Future<void>.value();
  }

  /// Переименовывает устройство в реестре.
  ///
  /// Это операция над подписью, а не над доступом: `clientId` не даёт прав, и
  /// переименование не меняет сессии. Устройство без записи в реестре не
  /// угадывается: клиент должен сначала подключиться, чтобы сервер узнал его
  /// платформу и приложение.
  Future<void> _renameClientDevice(HttpRequest request, String deviceId) async {
    final store = clientDevices;
    if (store == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final body = await _body(request);
    final raw = body['name'];
    if (raw is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_name',
        'name must be a string',
      );
    }
    final problem = ClientDevice.validateName(raw);
    if (problem != null) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'bad_device_name',
        switch (problem) {
          ClientDeviceNameProblem.empty => 'name must not be empty',
          ClientDeviceNameProblem.tooLong =>
            'name must not be longer than ${ClientDevice.maxNameLength} '
                'characters',
        },
      );
    }
    final name = ClientDevice.normalizeName(raw);
    final device = await store.rename(deviceId, name);
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    _deviceCache[device.id] = device;
    // Снимок присутствия несёт имена устройств: без нового события открытые
    // списки показывали бы старое имя до следующего heartbeat.
    _clientSessions.notifyChanged();
    _json(
      request.response,
      HttpStatus.ok,
      _clientDeviceJson(
        key: device.id,
        cached: device,
        sessions: _sessionsOfDevice(device.id),
        currentSessionId: request.headers.value(_clientSessionHeader),
        now: _clientSessions.now,
      ),
    );
  }

  /// Отключает все экраны устройства, кроме текущего представления.
  ///
  /// Это уборка зависших представлений, а не отзыв доступа: открытый экран
  /// пройдёт рукопожатие заново. Текущую сессию не трогаем, иначе нажатие на
  /// собственном устройстве закрыло бы окно, из которого его нажали.
  Future<void> _deleteClientDeviceSessions(
    HttpRequest request,
    String deviceId,
  ) {
    final current = request.headers.value(_clientSessionHeader);
    for (final session in _clientSessions.list()) {
      if (session.id == current) continue;
      if (ClientSessionRegistry.deviceKeyOf(session) == deviceId) {
        _clientSessions.remove(session.id);
      }
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  List<ClientSession> _sessionsOfDevice(String deviceId) => [
    for (final session in _clientSessions.list())
      if (ClientSessionRegistry.deviceKeyOf(session) == deviceId) session,
  ];

  /// Проверяет, что реестр устройств доступен.
  ClientDeviceStore _requireDeviceStore() {
    final store = clientDevices;
    if (store == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    return store;
  }

  /// Сессия, от имени которой пришёл запрос.
  ClientSession? _requestSession(HttpRequest request) {
    final id = request.headers.value(_clientSessionHeader);
    if (id == null || id.isEmpty) return null;
    return _clientSessions.byId(id);
  }

  /// Подпись действия для текущего HTTP-запроса.
  ///
  /// Источник — сессия рукопожатия, а не тело запроса: клиент не должен
  /// выбирать, с какого устройства он выглядит. Запрос без сессии получает
  /// пользовательский origin без устройства: встроенный режим не различает
  /// экраны, а боевой демон с обязательной сессией такого запроса не пустит.
  ActionOrigin _actionOrigin(HttpRequest request) {
    final session = _requestSession(request);
    if (session == null) {
      return ActionOrigin(actor: ActionActor.user, at: DateTime.now().toUtc());
    }
    return ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: ApiAccessLog.fingerprint(session.id),
      deviceKey: ClientSessionRegistry.deviceKeyOf(session),
      clientId: session.clientId,
      deviceName: _deviceNameFor(session),
      at: DateTime.now().toUtc(),
    );
  }

  /// Идентификатор для уже выданного номера.
  String _eventIdForSeq(int seq) => '$instanceId:$seq';

  /// Сопряжено ли представление, от которого пришёл запрос.
  ///
  /// Опираемся на признак сессии, а не на запись в реестре: секрет есть только
  /// у клиента, предъявившего его в рукопожатии. Запись в реестре может быть
  /// доверенной, а клиент — уже без ключа (переустановка, сброс хранилища
  /// секретов), и интерфейсу нужно предлагать сопряжение, а не «сопряжено».
  bool _isSessionDevicePaired(ClientSession? session) =>
      session?.trusted ?? false;

  /// Можно ли сопрячь текущее устройство без кода.
  ///
  /// Пока требование выключено, устройство без действующего ключа может
  /// поставить себе ключ. После включения забора самопарение закрыто: новые
  /// устройства приглашают кодом, а если все ключи потеряны — используется
  /// ключ восстановления, который сначала снимает требование.
  bool _canPairSession(ClientSession? session) {
    if (session == null || _trustRequired) return false;
    return !_isSessionDevicePaired(session);
  }

  /// Можно ли сопрячь текущее устройство из этого запроса.
  bool _canPairCurrentDevice(HttpRequest request) =>
      _canPairSession(_requestSession(request));

  /// SHA-256 одноразового ключа восстановления в hex.
  static String _recoveryHash(String key) =>
      sha256.convert(utf8.encode(key)).toString();

  /// SHA-256 секрета устройства в hex.
  ///
  /// В реестре хранится только хеш: утечка базы не даёт подключиться как
  /// доверенное устройство.
  static String _deviceCredentialHash(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  /// Открывает окно сопряжения и показывает одноразовый код.
  ///
  /// Код может выдать только само сопряжённое устройство. Несопряжённое
  /// сначала ставит первый ключ (только до включения требования), а дальше
  /// получает код от доверенного устройства. При включённом требовании
  /// самопарение закрыто: если все ключи потеряны, используется ключ
  /// восстановления.
  Future<void> _startPairing(HttpRequest request) async {
    final store = _requireDeviceStore();
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    if (!await store.isTrusted(deviceKey)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_paired',
        'pair this device before adding another',
      );
    }
    if (!session.trusted) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'pairing can be started from a trusted device only',
      );
    }
    final grant = _pairing.start();
    _json(request.response, HttpStatus.ok, {
      'id': grant.id,
      'code': grant.code,
      'createdAt': grant.createdAt.toUtc().toIso8601String(),
      'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      'ttlSeconds': _pairing.ttl.inSeconds,
    });
  }

  /// Сопрягает текущее устройство без одноразового кода.
  ///
  /// Доступно, пока требование доверенного устройства выключено: это первый
  /// шаг на новом агенте и одновременно восстановление после потери ключа
  /// (переустановка, сброс хранилища секретов) — новый ключ заменяет старый.
  /// Код для другого устройства после этого выдаёт уже сопряжённое.
  Future<void> _pairCurrentDevice(HttpRequest request) async {
    final store = _requireDeviceStore();
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    if (!_canPairSession(session)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_not_allowed',
        'this device must be paired with a code from a trusted device',
      );
    }
    final info = _clientInfo(request);
    final recorded = await _recordDevice(info);
    if (recorded == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final token = ApiTokenStore.generateApiToken();
    final device = await store.setTrust(
      id: recorded.id,
      credentialHash: _deviceCredentialHash(token),
      at: _clientSessions.now,
    );
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    _deviceCache[device.id] = device;
    _hasTrustedDevices = true;
    _clientSessions.setDeviceTrusted(device.id, true);
    _json(request.response, HttpStatus.ok, {
      'deviceId': device.id,
      'deviceToken': token,
      'trustedAt': (_clientSessions.now).toUtc().toIso8601String(),
      'devicePaired': true,
      'canPairCurrentDevice': false,
      'recoveryKeySet': _recoveryKeySet,
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'supportsApprovalPolicy': true,
    });
  }

  /// Отменяет открытое окно сопряжения.
  Future<void> _cancelPairing(HttpRequest request, String pairingId) {
    _requireDeviceStore();
    _pairing.cancel(pairingId);
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Погашает одноразовый код и выдаёт устройству его секрет.
  ///
  /// Маршрут не требует сессии: устройство ещё не допущено. Bearer-токен при
  /// этом обязателен, как и для рукопожатия. Сам секрет возвращается один раз
  /// и в реестре остаётся только его хеш.
  Future<void> _claimPairing(HttpRequest request) async {
    final store = _requireDeviceStore();
    final body = await _body(request);
    final rawCode = body['code'];
    if (rawCode is! String || rawCode.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_pairing_code',
        'pairing code must be a non-empty string',
      );
    }
    final info = _clientInfo(request);
    final deviceKey = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    if (deviceKey.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'client_id_required',
        'X-Client-Id is required for pairing',
      );
    }
    if (_pairing.find(rawCode) == null) {
      // Неизвестный, истёкший и уже использованный код выглядят одинаково:
      // иначе можно было бы отличить «почти угадал» от «не угадал».
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_code_invalid',
        'pairing code is invalid or expired',
      );
    }
    // Устройство могло ещё ни разу не появляться в реестре: записываем его
    // описание до выдачи ключа, иначе доверять будет нечему. Код гасим только
    // после этого: сбой записи не должен сжигать единственную попытку.
    final recorded = await _recordDevice(info);
    if (recorded == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final claim = _pairing.claim(rawCode, deviceKey);
    if (claim == null) {
      // Окно закрыли или погасили параллельным запросом, пока мы записывали
      // устройство.
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_code_invalid',
        'pairing code is invalid or expired',
      );
    }
    final token = ApiTokenStore.generateApiToken();
    final device = await store.setTrust(
      id: deviceKey,
      credentialHash: _deviceCredentialHash(token),
      at: _clientSessions.now,
    );
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    _deviceCache[device.id] = device;
    _hasTrustedDevices = true;
    // Сопряжённое устройство может уже держать живое окно: обновляем признак
    // у всех его сессий, чтобы интерфейс не ждал нового рукопожатия.
    _clientSessions.setDeviceTrusted(deviceKey, true);
    // Устройство, которое показывало код, сразу узнаёт об успехе. Событие
    // глобальное, но интерфейс сопоставляет его по id окна сопряжения.
    if (!_stateEvents.isClosed) {
      final name = device.name.isNotEmpty
          ? device.name
          : ClientDevice.fallbackName(app: info.app, platform: info.platform);
      _stateEvents.add(
        _DevicePaired(
          pairingId: claim.grant.id,
          deviceId: deviceKey,
          deviceName: name,
          trustedAt: _clientSessions.now,
        ),
      );
    }
    _json(request.response, HttpStatus.ok, {
      'deviceId': deviceKey,
      'deviceToken': token,
      'trustedAt': (_clientSessions.now).toUtc().toIso8601String(),
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'recoveryKeySet': _recoveryKeySet,
    });
  }

  /// Открывает окно «Добавить с телефона».
  ///
  /// Секрет и короткий код возвращаются один раз: в реестре лежит только хеш.
  /// Телефон получает узкое разрешение дополнить выбранные черновики, а не
  /// доступ к API. Поэтому окно не заменяет ни Bearer-токен, ни сопряжение
  /// устройства. В режиме `deposit` рабочий экран передаёт список чатов,
  /// которые телефону разрешено видеть и дополнять.
  Future<void> _startCompanionGrant(HttpRequest request) async {
    final session = _requireHandoffSession(request);
    final body = await _body(request);
    final chatId = _string(body, 'chatId');
    _requireChatOwner(request, chatId);
    final chat = await _backend.chat(chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final allowText = body['allowText'] != false;
    final allowAttachments = body['allowAttachments'] != false;
    if (!allowText && !allowAttachments) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_companion_scope',
        'the upload link must allow text or attachments',
      );
    }
    final deposit = body['deposit'] == true || body['mode'] == 'deposit';
    final targets = deposit
        ? await _companionTargets(request, primaryId: chatId, body: body)
        : <CompanionUploadChat>[
            CompanionUploadChat(id: chat.id, title: chat.title),
          ];
    final limits = await _chatApi?.limits() ?? AppLimits.defaults;
    final started = _companionUploads.start(
      chatId: targets.first.id,
      chatTitle: targets.first.title,
      sessionId: session.id,
      maxBytes: limits.attachmentMaxBytes,
      maxAttachments: limits.attachmentsPerMessage,
      allowText: allowText,
      allowAttachments: allowAttachments,
      mode: deposit ? CompanionUploadMode.deposit : CompanionUploadMode.draft,
      targets: targets,
      initialAttachments: chat.draft.attachments.length,
    );
    final window = started.window;
    // Старые загрузки не должны занимать диск вечно: окно — естественная
    // точка, где о них вспомнили.
    _companionStore.sweep();
    _json(request.response, HttpStatus.ok, {
      ..._companionJson(window),
      'secret': started.secret,
      'path': '/companion',
      'baseUrl': companionBaseUrl,
    });
  }

  /// Закрывает окно загрузки. Идемпотентно: уже истёкшее окно не ошибка.
  Future<void> _revokeCompanionGrant(HttpRequest request, String id) {
    final session = _requireHandoffSession(request);
    final window = _companionUploads.revoke(id, session.id);
    if (window != null) {
      _emitCompanionEvent(
        name: 'companionGrantClosed',
        chatId: window.chatId,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': window.chatId,
          'reason': 'revoked',
        },
      );
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Публичные маршруты страницы компаньона.
  Future<void> _routeCompanion(HttpRequest request, List<String> rest) async {
    if (rest.length != 1 || request.method != 'POST') {
      throw const AgentApiException(
        HttpStatus.notFound,
        'not_found',
        'unknown companion endpoint',
      );
    }
    switch (rest.first) {
      case 'claim':
        return _claimCompanionGrant(request);
      case 'upload':
        return _companionUpload(request);
      case 'text':
        return _companionText(request);
      case 'deposit':
        return _companionDeposit(request);
      case 'complete':
        return _companionComplete(request);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown companion endpoint',
    );
  }

  /// Проверяет секрет из QR и отдаёт параметры окна странице телефона.
  Future<void> _claimCompanionGrant(HttpRequest request) async {
    final body = await _body(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidCompanionGrant();
    }
    final window = _companionUploads.find(secret);
    if (window == null) throw _invalidCompanionGrant();
    _json(request.response, HttpStatus.ok, _companionJson(window));
  }

  /// Принимает файл с телефона и дописывает его во вложения черновика.
  Future<void> _companionUpload(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowAttachments) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_attachments_disabled',
        'this link does not allow attachments',
      );
    }
    final body = await _body(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = _optionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    final previous = window.recentUploads[receiptKey];
    if (previous != null) {
      final chat = await _requireChatApi().chatStore.chat(target.id);
      _json(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'attachmentId': previous,
        'chatId': target.id,
        'revision': chat?.draftRevision,
        'attachmentsLeft': window.attachmentsLeft,
      });
      return;
    }
    if (window.attachmentsLeft <= 0) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_limit_reached',
        'no more attachments can be added to this draft',
      );
    }
    final rawName = body['name'];
    final name = rawName is String
        ? _safeCompanionName(rawName)
        : 'attachment-${window.attachmentsUsed + 1}';
    final rawBytes = body['bytes'];
    if (rawBytes is! String || rawBytes.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_attachment',
        'bytes must be a non-empty base64 string',
      );
    }
    Uint8List? decoded;
    try {
      decoded = Uint8List.fromList(base64Decode(rawBytes));
    } on FormatException {
      decoded = null;
    }
    if (decoded == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_attachment',
        'bytes must be valid base64',
      );
    }
    final bytes = decoded;
    if (bytes.length > window.maxBytes) {
      throw AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'attachment_too_large',
        'file must not be larger than ${window.maxBytes} bytes',
      );
    }
    final classified = classifyAttachmentBytes(name, bytes);
    final rawMime = body['mimeType'];
    final mime = rawMime is String && rawMime.isNotEmpty ? rawMime : null;
    final attachmentRef =
        classified.ref ??
        (mime != null && binaryMimeTypes.containsValue(mime)
            ? AttachmentRef(
                name: name,
                mode: AttachmentMode.file,
                mimeType: mime,
                sizeBytes: bytes.length,
              )
            : null);
    if (attachmentRef == null) {
      throw const AgentApiException(
        HttpStatus.unsupportedMediaType,
        'attachment_unsupported',
        'this file type is not supported',
      );
    }
    final attachmentId = await _companionStore.put(bytes);
    final attachment = AttachmentRef(
      id: attachmentId,
      name: attachmentRef.name,
      mode: attachmentRef.mode,
      mimeType: attachmentRef.mimeType,
      sizeBytes: bytes.length,
    );
    try {
      final mutation = await _appendDraftAttachment(
        target.id,
        attachment,
        maxAttachments: window.maxAttachments,
      );
      window.attachmentsUsed++;
      window.rememberUpload(clientUploadId, attachmentId, chatId: target.id);
      _emitCompanionEvent(
        name: 'companionUploadReceived',
        chatId: target.id,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': target.id,
          'kind': 'attachment',
          'name': attachment.name,
          'sizeBytes': attachment.sizeBytes,
          'revision': mutation.revision,
          'attachmentsLeft': window.attachmentsLeft,
        },
      );
      _json(request.response, HttpStatus.ok, {
        'ok': true,
        'attachmentId': attachmentId,
        'chatId': target.id,
        'name': attachment.name,
        'sizeBytes': attachment.sizeBytes,
        'revision': mutation.revision,
        'attachmentsLeft': window.attachmentsLeft,
      });
    } on Object {
      // Черновик не принял вложение: файл не должен остаться сиротой.
      await _companionStore.delete(attachmentId);
      rethrow;
    }
  }

  /// Принимает надиктованный или набранный текст и дописывает его в черновик.
  Future<void> _companionText(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowText) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_text_disabled',
        'this link does not allow text',
      );
    }
    final body = await _body(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = _optionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    if (window.recentUploads.containsKey(receiptKey)) {
      final chat = await _requireChatApi().chatStore.chat(target.id);
      _json(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'chatId': target.id,
        'revision': chat?.draftRevision,
      });
      return;
    }
    final raw = body['text'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_text',
        'text must be a non-empty string',
      );
    }
    // Текст не маскируем: пользователь должен видеть в черновике то, что
    // продиктовал. Секреты вырезает Redactor при сборке контекста модели.
    final text = raw.trim();
    if (text.length > _companionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'companion_text_too_large',
        'text is too long',
      );
    }
    if (window.textChars + text.length > _companionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_text_limit_reached',
        'the link cannot accept more text',
      );
    }
    final mutation = await _appendDraftText(target.id, text);
    window
      ..textChars += text.length
      ..rememberUpload(clientUploadId, 'text', chatId: target.id);
    _emitCompanionEvent(
      name: 'companionUploadReceived',
      chatId: target.id,
      targetSessionId: window.createdBySessionId,
      data: {
        'grantId': window.id,
        'chatId': target.id,
        'kind': 'text',
        'chars': text.length,
        'revision': mutation.revision,
      },
    );
    _json(request.response, HttpStatus.ok, {
      'ok': true,
      'chatId': target.id,
      'revision': mutation.revision,
      'textChars': window.textChars,
    });
  }

  /// Принимает контекст с телефона и кладёт его цитатой в выбранный чат.
  ///
  /// Тип (`text`, `url`, `selection`) нужен телефону и событиям, но в черновик
  /// попадает одна и та же цитата: пользователь видит её до отправки и может
  /// отредактировать. Ответ идемпотентен по паре «чат + clientUploadId».
  Future<void> _companionDeposit(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowText) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_text_disabled',
        'this link does not allow text',
      );
    }
    final body = await _body(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = _optionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    if (window.recentUploads.containsKey(receiptKey)) {
      final chat = await _requireChatApi().chatStore.chat(target.id);
      _json(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'chatId': target.id,
        'revision': chat?.draftRevision,
      });
      return;
    }
    final raw = body['text'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_text',
        'text must be a non-empty string',
      );
    }
    // Тип не влияет на содержимое черновика, но проверяется: неизвестное
    // значение означает ошибку страницы, а не новый вид контекста.
    final kind = _optionalString(body, 'kind') ?? 'text';
    if (kind != 'text' && kind != 'url' && kind != 'selection') {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_deposit_kind',
        'kind must be text, url or selection',
      );
    }
    final text = raw.trim();
    if (text.length > _companionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'companion_text_too_large',
        'text is too long',
      );
    }
    if (window.textChars + text.length > _companionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_text_limit_reached',
        'the link cannot accept more text',
      );
    }
    final mutation = await _appendDraftDeposit(target.id, text);
    window
      ..textChars += text.length
      ..rememberUpload(clientUploadId, 'deposit', chatId: target.id);
    _emitCompanionEvent(
      name: 'companionUploadReceived',
      chatId: target.id,
      targetSessionId: window.createdBySessionId,
      data: {
        'grantId': window.id,
        'chatId': target.id,
        'kind': kind,
        'chars': text.length,
        'revision': mutation.revision,
      },
    );
    _json(request.response, HttpStatus.ok, {
      'ok': true,
      'chatId': target.id,
      'kind': kind,
      'revision': mutation.revision,
      'textChars': window.textChars,
    });
  }

  /// Закрывает окно со страницы телефона после добавления материала.
  Future<void> _companionComplete(HttpRequest request) async {
    final body = await _body(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidCompanionGrant();
    }
    final window = _companionUploads.complete(secret);
    if (window == null) throw _invalidCompanionGrant();
    _emitCompanionEvent(
      name: 'companionGrantClosed',
      chatId: window.chatId,
      targetSessionId: window.createdBySessionId,
      data: {
        'grantId': window.id,
        'chatId': window.chatId,
        'reason': 'completed',
      },
    );
    _json(request.response, HttpStatus.ok, const {'ok': true});
  }

  /// Окно, на которое указывает заголовок `X-Companion-Grant`.
  CompanionUploadWindow _requireCompanionWindow(HttpRequest request) {
    final secret = request.headers.value('x-companion-grant');
    final window = secret == null ? null : _companionUploads.find(secret);
    if (window == null) throw _invalidCompanionGrant();
    return window;
  }

  /// Один и тот же ответ для неизвестного, истёкшего и закрытого окна.
  AgentApiException _invalidCompanionGrant() => const AgentApiException(
    HttpStatus.forbidden,
    'companion_grant_invalid',
    'the upload link is invalid or has expired',
  );

  /// Разрешает чат из тела запроса телефона.
  ///
  /// Телефон не может подставить произвольный id: цель должна быть в списке
  /// окна. Дополнительно проверяется передача управления: если чат уже ушёл
  /// другому экрану, окно не пишет в него за спиной владельца.
  CompanionUploadChat _requireCompanionTarget(
    CompanionUploadWindow window,
    Map<String, dynamic> body,
  ) {
    final requested = _optionalString(body, 'chatId');
    final chatId = requested ?? window.defaultTarget?.id;
    if (chatId == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_no_target',
        'the upload link has no chats left',
      );
    }
    final target = window.targets
        .where((candidate) => candidate.id == chatId)
        .firstOrNull;
    if (target == null) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_chat_not_allowed',
        'this chat is not allowed by the upload link',
      );
    }
    final owner = _handoffs.ownerOf(chatId);
    if (owner != null && owner.ownerSessionId != window.createdBySessionId) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_handed_off',
        'the chat is controlled by another screen',
      );
    }
    return target;
  }

  /// Собирает и проверяет список чатов для окна deposit.
  ///
  /// Основной чат всегда первый: ссылка, открытая из конкретного чата, должна
  /// по умолчанию писать в него. Повторы и пустые id отбрасываются.
  Future<List<CompanionUploadChat>> _companionTargets(
    HttpRequest request, {
    required String primaryId,
    required Map<String, dynamic> body,
  }) async {
    final raw = body['chatIds'];
    final ids = <String>[];
    if (raw == null) {
      ids.add(primaryId);
    } else if (raw is List) {
      for (final item in raw) {
        if (item is! String) {
          throw const AgentApiException(
            HttpStatus.badRequest,
            'bad_field',
            'chatIds must contain strings',
          );
        }
        final id = item.trim();
        if (id.isNotEmpty) ids.add(id);
      }
    } else {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'chatIds must be a list of strings',
      );
    }
    // Основной чат не теряется, даже если клиент прислал только соседей.
    ids
      ..remove(primaryId)
      ..insert(0, primaryId);
    final unique = <String>[];
    for (final id in ids) {
      if (!unique.contains(id)) unique.add(id);
    }
    if (unique.length > _companionMaxTargets) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'too_many_companion_targets',
        'an upload link can target at most $_companionMaxTargets chats',
      );
    }
    final targets = <CompanionUploadChat>[];
    for (final id in unique) {
      _requireChatOwner(request, id);
      final chat = await _backend.chat(id);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $id not found',
        );
      }
      // Скрытые чаты субагентов и боковые ветки не входят в основной список:
      // окно с телефона не должно открывать к ним запись.
      if (chat.kind != ChatKind.main) {
        throw AgentApiException(
          HttpStatus.badRequest,
          'companion_target_not_main',
          'chat $id is not a main chat',
        );
      }
      targets.add(CompanionUploadChat(id: chat.id, title: chat.title));
    }
    return targets;
  }

  /// Дописывает вложение в текущий черновик, повторяя чтение при конфликте.
  Future<_CompanionDraftMutation> _appendDraftAttachment(
    String chatId,
    AttachmentRef attachment, {
    required int maxAttachments,
  }) => _mutateCompanionDraft(chatId, (draft) {
    if (draft.attachments.length >= maxAttachments) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_limit_reached',
        'no more attachments can be added to this draft',
      );
    }
    return ChatDraft(
      text: draft.text,
      attachments: [...draft.attachments, attachment],
      mentions: draft.mentions,
    );
  });

  /// Дописывает текст в черновик, не затирая то, что уже набрано на десктопе.
  Future<_CompanionDraftMutation> _appendDraftText(
    String chatId,
    String text,
  ) => _mutateCompanionDraft(chatId, (draft) {
    final separator = draft.text.isEmpty || draft.text.endsWith('\n')
        ? ''
        : '\n';
    return ChatDraft(
      text: '${draft.text}$separator$text',
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
  });

  /// Дописывает контекст с телефона цитатой.
  ///
  /// Цитата видна в композере и остаётся черновиком: пользователь проверяет её
  /// и отправляет сам. Так контекст не попадает в модель без просмотра, а
  /// многострочный текст не смешивается с набранным на десктопе.
  Future<_CompanionDraftMutation> _appendDraftDeposit(
    String chatId,
    String text,
  ) => _mutateCompanionDraft(chatId, (draft) {
    final quote = [for (final line in text.split('\n')) '> $line'].join('\n');
    // Цитата должна начинаться с начала строки. Если черновик уже кончается
    // переводом строки, добавляем только пустую строку, а не два перевода.
    final separator = draft.text.isEmpty
        ? ''
        : draft.text.endsWith('\n')
        ? '\n'
        : '\n\n';
    return ChatDraft(
      text: '${draft.text}$separator$quote',
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
  });

  /// Изменяет черновик с ожидаемой ревизией.
  ///
  /// Несколько фото могут прийти подряд: второе чтение после конфликта
  /// увидит первое. Ограничение попыток не даёт живому набору текста на
  /// десктопе крутить бесконечный цикл — тогда телефон получает понятный
  /// `draft_conflict`.
  Future<_CompanionDraftMutation> _mutateCompanionDraft(
    String chatId,
    ChatDraft Function(ChatDraft draft) mutate,
  ) async {
    final store = _requireChatApi().chatStore;
    for (var attempt = 0; attempt < 3; attempt++) {
      final chat = await store.chat(chatId);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $chatId not found',
        );
      }
      final next = mutate(chat.draft);
      try {
        final revision = await store.saveDraft(
          chatId,
          next,
          expectedRevision: chat.draftRevision,
        );
        _publishDraft(chatId, revision);
        unawaited(_publishCurrentCrdt(chatId, draftRevision: revision));
        return _CompanionDraftMutation(
          revision: revision,
          attachments: next.attachments.length,
        );
      } on AgentApiException catch (error) {
        if (error.code != 'draft_conflict' || attempt == 2) rethrow;
      }
    }
    throw const AgentApiException(
      HttpStatus.conflict,
      'draft_conflict',
      'the draft is changing on another screen',
    );
  }

  /// Ограничивает имя файла и убирает управляющие символы.
  static String _safeCompanionName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[\u0000-\u001f\u007f]'), '').trim();
    final name = cleaned.isEmpty ? 'attachment' : cleaned;
    return name.length <= 200
        ? name
        : String.fromCharCodes(name.codeUnits.take(200));
  }

  /// JSON окна. Секрет сюда не входит: его добавляет только создание.
  Map<String, Object?> _companionJson(CompanionUploadWindow window) => {
    'grantId': window.id,
    'chatId': window.defaultTarget?.id ?? window.chatId,
    'chatTitle': window.defaultTarget?.title ?? window.chatTitle,
    'mode': window.mode.name,
    'chats': [for (final target in window.targets) target.toJson()],
    'code': window.code,
    'createdAt': window.createdAt.toUtc().toIso8601String(),
    'expiresAt': window.expiresAt.toUtc().toIso8601String(),
    // Остаток срока считает сервер: телефон может прийти с расхождением
    // часов, а страница должна показать реальное окно.
    'expiresInMs': max(
      0,
      window.expiresAt.difference(_companionUploads.now).inMilliseconds,
    ),
    'maxBytes': window.maxBytes,
    'maxAttachments': window.maxAttachments,
    'attachmentsLeft': window.attachmentsLeft,
    'allowText': window.allowText,
    'allowAttachments': window.allowAttachments,
    'textChars': window.textChars,
    'textCharsLeft': max(0, _companionMaxTextChars - window.textChars),
  };

  /// Сообщает рабочему экрану о событии окна загрузки.
  void _emitCompanionEvent({
    required String name,
    required String chatId,
    required String targetSessionId,
    required Map<String, Object?> data,
  }) {
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _CompanionEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }

  /// Открывает гостевую ссылку на один чат.
  ///
  /// Секрет и QR живут только в ответе: в реестре остаётся хеш. Гостевой экран
  /// не получает Bearer-токен и не становится клиентской сессией — у него
  /// отдельная узкая capability.
  Future<void> _startGuestHandoff(HttpRequest request) async {
    final session = _requireHandoffSession(request);
    final body = await _body(request);
    final chatId = _string(body, 'chatId');
    _requireChatOwner(request, chatId);
    final scope = GuestHandoffScope.parse(
      body['scope'] ?? GuestHandoffScope.read.name,
    );
    if (scope == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_guest_handoff_scope',
        'scope must be "read" or "approve"',
      );
    }
    final chat = await _backend.chat(chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final started = _guestHandoffs.start(
      chatId: chatId,
      chatTitle: chat.title,
      sessionId: session.id,
      scope: scope,
    );
    final grant = started.grant;
    _json(request.response, HttpStatus.ok, {
      'grantId': grant.id,
      'chatId': grant.chatId,
      'chatTitle': grant.chatTitle,
      'scope': grant.scope.name,
      'secret': started.secret,
      'path': '/handoff',
      'baseUrl': companionBaseUrl,
      'createdAt': grant.createdAt.toUtc().toIso8601String(),
      'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      'expiresInMs': max(
        0,
        grant.expiresAt.difference(_guestHandoffs.now).inMilliseconds,
      ),
    });
  }

  /// Подтверждает гостевой экран кодом, который он показал.
  ///
  /// Код привязан к конкретной записи: подменённый QR приведёт к другому
  /// grant, и код с чужого экрана не подойдёт к этой ссылке.
  Future<void> _confirmGuestHandoff(HttpRequest request, String id) async {
    final session = _requireHandoffSession(request);
    final body = await _body(request);
    final code = body['code'];
    if (code is! String || code.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_guest_handoff_code',
        'code must be a non-empty string',
      );
    }
    final result = _guestHandoffs.confirm(
      id: id,
      code: code,
      sessionId: session.id,
    );
    final grant = result.grant;
    if (grant == null) {
      throw switch (result.failure) {
        GuestHandoffConfirmFailure.wrongCode => const AgentApiException(
          HttpStatus.badRequest,
          'guest_handoff_code_invalid',
          'the code does not match this link',
        ),
        GuestHandoffConfirmFailure.attemptsExhausted => const AgentApiException(
          HttpStatus.forbidden,
          'guest_handoff_attempts_exhausted',
          'too many wrong codes; open a new link',
        ),
        _ => const AgentApiException(
          HttpStatus.notFound,
          'guest_handoff_unavailable',
          'the guest link is no longer available',
        ),
      };
    }
    _emitGuestHandoffEvent(
      name: 'guestHandoffApproved',
      chatId: grant.chatId,
      targetSessionId: grant.createdBySessionId,
      data: {
        'grantId': grant.id,
        'chatId': grant.chatId,
        'chatTitle': grant.chatTitle,
        'scope': grant.scope.name,
        'deviceName': grant.targetName,
        'generation': grant.generation,
        'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      },
    );
    _json(request.response, HttpStatus.ok, {
      'ok': true,
      'grantId': grant.id,
      'scope': grant.scope.name,
      'generation': grant.generation,
      'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
    });
  }

  /// Закрывает гостевой доступ досрочно. Идемпотентно.
  Future<void> _revokeGuestHandoff(HttpRequest request, String id) {
    final session = _requireHandoffSession(request);
    final grant = _guestHandoffs.revoke(id, session.id);
    if (grant != null) {
      _emitGuestHandoffEvent(
        name: 'guestHandoffClosed',
        chatId: grant.chatId,
        targetSessionId: grant.createdBySessionId,
        data: {
          'grantId': grant.id,
          'chatId': grant.chatId,
          'reason': 'revoked',
        },
      );
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Публичные маршруты гостевого экрана.
  Future<void> _routeGuestHandoff(
    HttpRequest request,
    List<String> rest,
  ) async {
    if (rest.length == 1 && rest.first == 'claim' && request.method == 'POST') {
      return _claimGuestHandoff(request);
    }
    if (rest.length == 1 &&
        rest.first == 'status' &&
        request.method == 'POST') {
      return _guestHandoffStatus(request);
    }
    if (rest.length == 1 && rest.first == 'chat' && request.method == 'GET') {
      return _guestChat(request);
    }
    if (rest.length == 2 &&
        rest.first == 'approvals' &&
        request.method == 'PUT') {
      return _guestApproval(request, rest[1]);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown guest handoff endpoint',
    );
  }

  /// Проверяет секрет из QR и отдаёт гостевому экрану код и параметры.
  Future<void> _claimGuestHandoff(HttpRequest request) async {
    final body = await _body(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidGuestHandoff();
    }
    final grant = _guestHandoffs.find(secret);
    if (grant == null) throw _invalidGuestHandoff();
    final name = body['name'];
    if (name is String) {
      _guestHandoffs.rememberTarget(grant, ClientDevice.sanitizeName(name));
    }
    _json(
      request.response,
      HttpStatus.ok,
      _guestHandoffJson(grant, includeCode: true),
    );
  }

  /// Опрос статуса. После подтверждения отдаёт capability для запросов гостя.
  Future<void> _guestHandoffStatus(HttpRequest request) async {
    final body = await _body(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidGuestHandoff();
    }
    final grant = _guestHandoffs.find(secret);
    if (grant == null) throw _invalidGuestHandoff();
    _json(request.response, HttpStatus.ok, {
      ..._guestHandoffJson(grant, includeCode: true),
      if (grant.status == GuestHandoffStatus.approved)
        'capability': grant.capability,
      'generation': grant.generation,
    });
  }

  /// Снимок одного чата для гостя.
  ///
  /// Отдаётся только то, что нужно для просмотра: история без черновика,
  /// вложений и служебных полей. Размер ограничен, чтобы телевизор не
  /// скачивал всю переписку за год.
  Future<void> _guestChat(HttpRequest request) async {
    final grant = _requireGuestGrant(request);
    final chat = await _backend.chat(grant.chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat ${grant.chatId} not found',
      );
    }
    final messages = await _backend.messages(grant.chatId);
    final start = messages.length > _guestMaxMessages
        ? messages.length - _guestMaxMessages
        : 0;
    final visible = messages.sublist(start);
    final approvals = grant.scope == GuestHandoffScope.approve
        ? await _backend.pendingApprovals(grant.chatId)
        : const <ApprovalRequest>[];
    _json(request.response, HttpStatus.ok, {
      'grantId': grant.id,
      'chatId': grant.chatId,
      'chatTitle': chat.title,
      'scope': grant.scope.name,
      'generation': grant.generation,
      'running': _backend.runningChatIds.contains(chat.id),
      'waiting': _backend.waitingChatIds.contains(chat.id),
      'truncated': start > 0,
      'messages': [for (final message in visible) _guestMessageJson(message)],
      'approvals': [
        for (final approval in approvals)
          if (approval.chatId == grant.chatId)
            {
              'id': approval.id,
              'toolName': approval.toolName,
              'summary': approval.summary,
              'reason': approval.reason,
              'risk': approval.risk.name,
              // Гость не является доверенным устройством: опасное действие
              // он сможет только отклонить.
              'requiresTrustedDevice':
                  approval.risk == ApprovalRisk.destructive,
            },
      ],
    });
  }

  /// Решение по карточке подтверждения с гостевого экрана.
  ///
  /// Разрешены только «один раз» и отказ. `allowTurn`/`allowChat` расширяют
  /// политику чата и остаются на основном устройстве.
  Future<void> _guestApproval(HttpRequest request, String id) async {
    final grant = _requireGuestGrant(request);
    if (grant.scope != GuestHandoffScope.approve) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'guest_handoff_scope_denied',
        'this guest link cannot approve actions',
      );
    }
    final body = await _body(request);
    final action = switch (_string(body, 'action')) {
      'allowOnce' => ApprovalAction.allowOnce,
      'deny' => ApprovalAction.deny,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_action',
        'guest approval allows only allowOnce or deny: $value',
      ),
    };
    final pending = _requireApprovalLookup(_backend).pendingApproval(id);
    if (pending == null || pending.chatId != grant.chatId) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'approval_not_found',
        'the approval request is no longer waiting in this chat',
      );
    }
    // Решение меняет общий чат, поэтому с экрана, которому чат не принадлежит,
    // оно отклоняется так же, как правка сообщения. Отказ — исключение: это
    // остановка, а не изменение, и она должна работать с любого экрана, как и
    // в обычном маршруте подтверждений.
    if (action != ApprovalAction.deny) {
      final owner = _handoffs.ownerOf(grant.chatId);
      if (owner != null && owner.ownerSessionId != grant.createdBySessionId) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'chat_handed_off',
          'the chat is controlled by another screen',
        );
      }
    }
    if (action == ApprovalAction.allowOnce &&
        pending.risk == ApprovalRisk.destructive) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'approval_requires_trusted_device',
        'destructive actions can be approved from a trusted device only',
      );
    }
    await _backend.resolveApproval(
      id,
      action,
      origin: ActionOrigin(
        actor: ActionActor.user,
        deviceName: grant.targetName,
        at: DateTime.now().toUtc(),
      ),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Гость по capability из заголовка. Неизвестный и истёкший токен
  /// неразличимы: подбор не должен подтверждаться разными ответами.
  GuestHandoffGrant _requireGuestGrant(HttpRequest request) {
    final token = request.headers.value('x-handoff-grant');
    final grant = token == null ? null : _guestHandoffs.byCapability(token);
    if (grant == null) throw _invalidGuestHandoff();
    return grant;
  }

  AgentApiException _invalidGuestHandoff() => const AgentApiException(
    HttpStatus.forbidden,
    'guest_handoff_invalid',
    'the guest link is invalid or has expired',
  );

  /// JSON записи для гостевого экрана. [includeCode] выключен при создании:
  /// код должен прийти с чужого экрана, а не из ответа исходному устройству.
  Map<String, Object?> _guestHandoffJson(
    GuestHandoffGrant grant, {
    required bool includeCode,
  }) => {
    'grantId': grant.id,
    'chatId': grant.chatId,
    'chatTitle': grant.chatTitle,
    'scope': grant.scope.name,
    'status': grant.status.name,
    if (includeCode) 'code': grant.code,
    'createdAt': grant.createdAt.toUtc().toIso8601String(),
    'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
    'expiresInMs': max(
      0,
      grant.expiresAt.difference(_guestHandoffs.now).inMilliseconds,
    ),
  };

  /// Компактное сообщение для гостевого экрана.
  Map<String, Object?> _guestMessageJson(ChatMessage message) => {
    'seq': message.seq,
    'role': message.role.name,
    'text': message.text,
    'toolNames': [for (final call in message.toolCalls) call.name],
    'createdAt': message.createdAt.toUtc().toIso8601String(),
  };

  /// Сообщает исходному экрану о состоянии гостевой ссылки.
  void _emitGuestHandoffEvent({
    required String name,
    required String chatId,
    required String targetSessionId,
    required Map<String, Object?> data,
  }) {
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _GuestHandoffEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }

  /// Достаёт из хранилища байты вложений, загруженных с телефона.
  ///
  /// Десктоп получает в черновике только id и не скачивает байты через SSE.
  /// При отправке сервер подставляет содержимое и отдаёт агенту обычное
  /// вложение. Если файл уже истёк, ответ — ошибка, а не потерянный снимок.
  Future<List<AttachmentRef>> _resolveCompanionAttachments(
    List<AttachmentRef> attachments,
  ) async {
    final result = <AttachmentRef>[];
    for (final attachment in attachments) {
      final id = attachment.id;
      if (id == null || id.isEmpty) {
        result.add(attachment);
        continue;
      }
      if (attachment.mode == AttachmentMode.file && attachment.bytes != null) {
        result.add(attachment);
        continue;
      }
      if (attachment.mode == AttachmentMode.attach &&
          attachment.content != null) {
        result.add(attachment);
        continue;
      }
      final bytes = await _companionStore.read(id);
      if (bytes == null) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'attachment_unavailable',
          'the uploaded attachment has expired; attach the file again',
        );
      }
      result.add(
        AttachmentRef(
          name: attachment.name,
          mode: attachment.mode,
          mimeType: attachment.mimeType,
          sizeBytes: bytes.length,
          content: attachment.mode == AttachmentMode.attach
              ? _decodeCompanionText(bytes)
              : null,
          bytes: attachment.mode == AttachmentMode.file ? bytes : null,
        ),
      );
    }
    return result;
  }

  static String _decodeCompanionText(Uint8List bytes) {
    String? text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = null;
    }
    if (text == null) {
      throw const AgentApiException(
        HttpStatus.unsupportedMediaType,
        'attachment_unavailable',
        'the uploaded text attachment is damaged',
      );
    }
    return text;
  }

  /// Включает или выключает требование доверенного устройства.
  ///
  /// Включить требование может только сопряжённое устройство: забор ставит
  /// тот, кто уже внутри. При включении сервер выдаёт одноразовый ключ
  /// восстановления — единственный способ снять требование, если все ключи
  /// устройств потеряны. Выключение стирает старый ключ: следующее включение
  /// выдаст новый.
  Future<void> _setTrustRequired(HttpRequest request) async {
    final store = _requireDeviceStore();
    final body = await _body(request);
    final required = body['required'];
    if (required is! bool) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_trust_setting',
        'required must be a boolean',
      );
    }
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    if (required && !_isSessionDevicePaired(session)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_paired',
        'pair this device before requiring trusted devices',
      );
    }
    if ((required || _hasTrustedDevices) && !session.trusted) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'trust settings can be changed from a trusted device only',
      );
    }
    if (required && !await store.hasTrustedDevices()) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'no_trusted_devices',
        'pair a device before requiring trusted devices',
      );
    }
    final expected = body['expectedRevision'];
    final expectedRevision = expected is num && expected.isFinite
        ? expected.toInt()
        : null;
    // Ключ восстановления выдаётся один раз — при включении, если его ещё нет.
    final issueRecoveryKey = required && !await store.hasRecoveryKey();
    final recoveryKey = issueRecoveryKey
        ? ApiTokenStore.generateApiToken()
        : null;
    final DeviceTrustConfig config;
    try {
      config = await store.setTrustRequired(
        required: required,
        expectedRevision: expectedRevision,
        recoveryHash: recoveryKey == null ? null : _recoveryHash(recoveryKey),
        // Выключение инвалидирует старую калитку: следующее включение
        // выдаст новый ключ.
        clearRecovery: !required,
      );
    } on DeviceTrustRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'trust_revision_conflict',
          'trust setting has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    _trustRequired = config.required;
    _trustRevision = config.revision;
    _recoveryKeySet = config.recoveryKeySet;
    _hasTrustedDevices = await store.hasTrustedDevices();
    if (required) {
      // Ранее подключённые непроверенные окна больше не должны работать:
      // устройство без ключа сможет вернуться только после сопряжения.
      for (final item in _clientSessions.list()) {
        if (!item.trusted) _clientSessions.remove(item.id);
      }
    }
    _clientSessions.notifyChanged();
    _json(request.response, HttpStatus.ok, {
      'required': _trustRequired,
      'revision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
      // Сырой ключ возвращается только в момент выпуска. Клиент показывает
      // его один раз; в базе остаётся только хеш.
      'recoveryKey': recoveryKey,
      'devicePaired': _isSessionDevicePaired(_requestSession(request)),
      'canPairCurrentDevice': _canPairCurrentDevice(request),
    });
  }

  /// Снимает требование сопряжения по одноразовому ключу восстановления.
  ///
  /// Маршрут не требует сессии: он нужен именно тогда, когда ни одно
  /// устройство не может пройти рукопожатие. Bearer-токен обязателен, ключ
  /// сравнивается с хешем в базе. После успеха ключ стирается, а следующее
  /// включение требования выдаст новый.
  Future<void> _recoverTrust(HttpRequest request) async {
    final store = _requireDeviceStore();
    final body = await _body(request);
    final raw = body['recoveryKey'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_recovery_key',
        'recoveryKey must be a non-empty string',
      );
    }
    final valid = await store.verifyRecoveryKey(_recoveryHash(raw.trim()));
    if (!valid) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'recovery_key_invalid',
        'recovery key is invalid or already used',
      );
    }
    final DeviceTrustConfig config;
    try {
      config = await store.setTrustRequired(
        required: false,
        clearRecovery: true,
      );
    } on DeviceTrustRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'trust_revision_conflict',
          'trust setting has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    _trustRequired = false;
    _trustRevision = config.revision;
    _recoveryKeySet = false;
    _hasTrustedDevices = await store.hasTrustedDevices();
    AppLog.root.warning(
      'device trust requirement disabled with a recovery key',
    );
    _clientSessions.notifyChanged();
    _json(request.response, HttpStatus.ok, {
      'required': false,
      'revision': _trustRevision,
      'trustDegraded': false,
      'recoveryKeySet': false,
    });
  }

  /// Меняет политику подтверждений устройства.
  ///
  /// Повышение до `destructive` разрешено только устройству, у которого эта
  /// политика уже есть: украденный Bearer-токен и самопарение не должны сами
  /// выдавать право на команды. Понижение доступно любому устройству, которое
  /// вообще подтверждает действия. Локальный `bootstrap` — единственное
  /// исключение: только для текущего устройства, только по loopback и только
  /// с токеном из `daemon.json`, который читает лишь приложение на машине
  /// агента. Удалённый запрос не получает ни адреса, ни токена.
  Future<void> _setApprovalPolicy(HttpRequest request, String deviceId) async {
    final store = _requireDeviceStore();
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final body = await _body(request);
    final policy = switch (body['approvalPolicy']) {
      'none' => DeviceApprovalPolicy.none,
      'safe' => DeviceApprovalPolicy.safe,
      'destructive' => DeviceApprovalPolicy.destructive,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_approval_policy',
        'unknown approval policy: $value',
      ),
    };
    final rawRevision = body['expectedRevision'];
    if (rawRevision is! num || !rawRevision.isFinite) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_revision',
        'expectedRevision must be a number',
      );
    }
    final expectedRevision = rawRevision.toInt();
    final existing = _deviceCache[deviceId];
    if (existing == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    final sourceKey = ClientSessionRegistry.deviceKeyOf(session);
    final sourcePolicy = _approvalPolicyFor(session);
    final bootstrap = body['bootstrap'] == true;
    if (bootstrap) {
      // Адрес проверяется как дополнительный признак, но границей доверия
      // служит токен из `daemon.json`: туннель или reverse proxy тоже
      // приходит с `127.0.0.1` и не должен получать право на bootstrap.
      final loopback =
          request.connectionInfo?.remoteAddress.isLoopback ?? false;
      final localToken = localBootstrapToken ?? '';
      final tokenMatches =
          localToken.isNotEmpty && body['localToken'] == localToken;
      if (!loopback || deviceId != sourceKey || !tokenMatches) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'bootstrap_local_required',
          'approval bootstrap is available only from the local app',
        );
      }
      if (policy != DeviceApprovalPolicy.destructive) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_bootstrap_policy',
          'bootstrap can grant destructive approvals only',
        );
      }
      if (!existing.trusted) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'device_not_paired',
          'pair this device before granting approvals',
        );
      }
    } else {
      // Подтверждать и менять политику может устройство, которому это
      // разрешено. `none` видит статус, но не управляет правами.
      if (!sourcePolicy.allowsApprovals) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'approval_policy_forbidden',
          'this device cannot change approval policies',
        );
      }
      if (policy.isAtLeast(DeviceApprovalPolicy.destructive) &&
          !sourcePolicy.allowsDestructiveApprovals) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'approval_policy_forbidden',
          'destructive approvals can be granted from a destructive device only',
        );
      }
      if (policy != DeviceApprovalPolicy.none && !existing.trusted) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'device_not_paired',
          'pair this device before granting approvals',
        );
      }
    }
    final ClientDevice updated;
    try {
      final device = await store.setApprovalPolicy(
        id: deviceId,
        policy: policy,
        expectedRevision: expectedRevision,
      );
      if (device == null) {
        throw const AgentApiException(
          HttpStatus.notFound,
          'device_not_found',
          'device is not registered',
        );
      }
      updated = device;
    } on DeviceApprovalPolicyRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'approval_policy_revision_conflict',
          'approval policy has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    _deviceCache[updated.id] = updated;
    // Политика видна в карточках и списке устройств: снимок нужно разослать
    // сразу, не дожидаясь следующего heartbeat.
    _clientSessions.notifyChanged();
    _json(request.response, HttpStatus.ok, {
      'id': updated.id,
      'approvalPolicy': updated.approvalPolicy.wireName,
      'approvalPolicyRevision': updated.approvalPolicyRevision,
      'trusted': updated.trusted,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
    });
  }

  /// Отзывает доверие устройства и закрывает его окна.
  ///
  /// Последнее доверенное устройство нельзя отозвать, пока действует
  /// требование: это заперло бы владельца снаружи. Сначала нужно выключить
  /// требование или сопрячь другое устройство.
  Future<void> _revokeDeviceTrust(HttpRequest request, String deviceId) async {
    final store = _requireDeviceStore();
    final session = _requestSession(request);
    if (_hasTrustedDevices && !(session?.trusted ?? false)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'devices can be revoked from a trusted device only',
      );
    }
    final existing = _deviceCache[deviceId];
    if (existing != null && existing.trusted && _trustRequired) {
      final remaining = await store.hasTrustedDevices(exceptId: deviceId);
      if (!remaining) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'last_trusted_device',
          'cannot revoke the last trusted device while trust is required',
        );
      }
    }
    final device = await store.revokeTrust(deviceId);
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    _deviceCache[device.id] = device;
    _hasTrustedDevices = await store.hasTrustedDevices();
    // Отзыв должен действовать сразу: закрываем все окна устройства, а не
    // ждём, пока они истекут по TTL.
    _clientSessions
      ..removeDeviceSessions(deviceId)
      ..notifyChanged();
    _json(request.response, HttpStatus.ok, {
      'id': device.id,
      'trusted': false,
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'trustRequired': _trustRequired,
      'trustRevision': _trustRevision,
      'trustDegraded': _trustRequired && !_hasTrustedDevices,
      'recoveryKeySet': _recoveryKeySet,
      'devicePaired': _isSessionDevicePaired(_requestSession(request)),
      'canPairCurrentDevice': _canPairCurrentDevice(request),
    });
  }

  /// Чтение и изменение push-настроек одного устройства.
  ///
  /// Токен регистрируется телом `PUT`; политика и тихие часы приходят
  /// отдельным `PATCH`, чтобы повторная регистрация токена при старте не
  /// перетирала выбор пользователя. Пустой `id` в пути — ошибка запроса, а не
  /// пустая запись: хранилище на пустой ключ ответило бы необработанным
  /// `ArgumentError` и 500.
  Future<void> _routeDevicePush(HttpRequest request, String deviceId) async {
    final api = _requireDevicePushApi();
    final id = _devicePushId(deviceId);
    if (request.method == 'GET') {
      return _json(
        request.response,
        HttpStatus.ok,
        _devicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'PUT') {
      final body = await _body(request);
      final rawToken = body['token'];
      if (rawToken is! String) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_push_token',
          'token must be a string',
        );
      }
      final problem = DevicePushRegistration.validateToken(rawToken);
      if (problem != null) {
        throw AgentApiException(
          HttpStatus.badRequest,
          problem,
          'push token is not valid',
        );
      }
      await api.registerDevicePushToken(
        id,
        rawToken,
        // Пустая подпись сохраняет платформу, уже известную устройству:
        // повторная регистрация без поля не должна её стирать.
        platform: body['platform'] is String ? body['platform'] as String : '',
        utcOffsetMinutes: _devicePushOffset(body['utcOffsetMinutes']),
      );
      await _afterDevicePushChanged(id);
      return _json(
        request.response,
        HttpStatus.ok,
        _devicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'PATCH') {
      final body = await _body(request);
      final existing = await api.devicePush(id);
      final current = existing ?? DevicePushRegistration(deviceId: id);
      final rawPolicy = body['policy'];
      final policy = rawPolicy == null
          ? current.policy
          : _devicePushPolicy(rawPolicy);
      final quiet = _deviceQuietHours(body['quietHours'], current.quietHours);
      await api.saveDevicePushPreferences(
        id,
        policy: policy,
        quietHours: quiet,
        expectedRevision: _revisionOf(body),
      );
      await _afterDevicePushChanged(id);
      return _json(
        request.response,
        HttpStatus.ok,
        _devicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'DELETE') {
      await api.revokeDevicePushToken(id);
      await _afterDevicePushChanged(id);
      return _json(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.methodNotAllowed,
      'method_not_allowed',
      'device push supports GET, PUT, PATCH and DELETE',
    );
  }

  /// Проверяет идентификатор устройства из пути.
  ///
  /// Пустая строка после декодирования означает битый URL, а не «устройство
  /// без имени»: репозиторий отвергает такой ключ необработанным
  /// `ArgumentError`.
  String _devicePushId(String deviceId) {
    final id = deviceId.trim();
    if (id.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_id',
        'device id must not be empty',
      );
    }
    return id;
  }

  /// Необязательное смещение зоны устройства из тела `PUT`.
  ///
  /// Приходит вместе с токеном от устройства, которое знает свою зону.
  /// Отсутствие поля — не ошибка: тогда сохраняется прежнее смещение.
  int? _devicePushOffset(Object? raw) {
    if (raw == null) return null;
    if (raw is! num) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_quiet_offset',
        'utcOffsetMinutes must be a number',
      );
    }
    final offset = raw.toInt();
    if (offset.abs() > DeviceQuietHours.maxOffsetMinutes) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'quiet_offset_out_of_range',
        'quiet hours offset is out of range',
      );
    }
    return offset;
  }

  /// Тестовое уведомление только этому устройству.
  Future<void> _testDevicePush(HttpRequest request, String deviceId) async {
    await _requireDevicePushApi().testDevicePush(_devicePushId(deviceId));
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Обновляет кэш и рассылает изменение настроек устройства.
  ///
  /// Снимок присутствия несёт push-поля, поэтому открытый список устройств
  /// обновляется без отдельного запроса. `push` в общем bus нужен разделу
  /// настроек другого окна.
  Future<void> _afterDevicePushChanged(String deviceId) async {
    final api = devicePushApi;
    if (api == null) return;
    final updated = await api.devicePush(deviceId);
    if (updated == null) {
      _devicePushCache.remove(deviceId);
    } else {
      _devicePushCache[deviceId] = updated;
    }
    domainChanges?.publish(SharedResource.push);
    _clientSessions.notifyChanged();
  }

  Map<String, Object?> _devicePushEnvelope(
    String deviceId,
    DevicePushRegistration? registration,
  ) => {'deviceId': deviceId, 'push': _devicePushJson(registration)};

  DevicePushPolicy _devicePushPolicy(Object? value) => switch (value) {
    'all' => DevicePushPolicy.all,
    'decisions' => DevicePushPolicy.decisions,
    'off' => DevicePushPolicy.off,
    _ => throw const AgentApiException(
      HttpStatus.badRequest,
      'bad_device_push_policy',
      'policy must be all, decisions or off',
    ),
  };

  /// Разбирает тихие часы из необязательного вложенного объекта.
  ///
  /// Отсутствующее поле сохраняет текущее значение: `PATCH` может менять
  /// только политику или только окно, не пересылая остальную форму.
  DeviceQuietHours _deviceQuietHours(Object? raw, DeviceQuietHours current) {
    if (raw == null) return current;
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_quiet_hours',
        'quietHours must be an object',
      );
    }
    final enabled = raw['enabled'] is bool
        ? raw['enabled'] as bool
        : current.enabled;
    final start = raw['startMinutes'] is num
        ? (raw['startMinutes'] as num).toInt()
        : current.startMinutes;
    final end = raw['endMinutes'] is num
        ? (raw['endMinutes'] as num).toInt()
        : current.endMinutes;
    final offset = raw['utcOffsetMinutes'] is num
        ? (raw['utcOffsetMinutes'] as num).toInt()
        : current.utcOffsetMinutes;
    final problem = DeviceQuietHours.validate(
      startMinutes: start,
      endMinutes: end,
      utcOffsetMinutes: offset,
    );
    if (problem != null) {
      throw AgentApiException(
        HttpStatus.badRequest,
        problem,
        'quiet hours are not valid',
      );
    }
    return DeviceQuietHours(
      enabled: enabled,
      startMinutes: start,
      endMinutes: end,
      utcOffsetMinutes: offset,
    );
  }

  DevicePushApi _requireDevicePushApi() {
    final api = devicePushApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'device push API is not available',
      );
    }
    return api;
  }

  /// Подписка экрана на тяжёлые события открытых чатов.
  ///
  /// Клиент присылает список при открытии и закрытии чата. Пока список не
  /// пришёл, сессия получает все события как старый клиент; после первого
  /// запроса сервер отдаёт дельты, очередь и сообщения только для указанных
  /// чатов. Карточки, удаление чата и присутствие остаются глобальными.
  Future<void> _updateChatSubscriptions(HttpRequest request) async {
    final body = await _body(request);
    final raw = body['chatIds'];
    final chatIds = <String>{};
    if (raw != null) {
      if (raw is! List) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_subscriptions',
          'chatIds must be a list of strings',
        );
      }
      for (final item in raw) {
        if (item is String && item.isNotEmpty) chatIds.add(item);
      }
    }
    final sessionId = request.headers.value(_clientSessionHeader);
    if (sessionId != null && sessionId.isNotEmpty) {
      final session = _clientSessions.updateChatSubscriptions(
        sessionId,
        chatIds,
      );
      if (session == null) {
        throw const AgentApiException(
          HttpStatus.gone,
          'session_expired',
          'session is unknown or expired',
        );
      }
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Выключает режим слежения на текущем экране.
  ///
  /// Идемпотентно: экран, который не следил, получает тот же `204`. Ввод снова
  /// доступен, только если чат не передан другому экрану: follow и `move` —
  /// разные ограничения и проверяются независимо.
  Future<void> _stopFollowing(HttpRequest request) {
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    _clientSessions.stopFollowing(session.id);
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок handoff для текущего представления.
  ///
  /// Входящие запросы нужны целевому экрану для баннера, исходящие — источнику
  /// для «ждём подтверждения», а принятые передачи — всем: по ним каждое окно
  /// понимает, почему чат стал доступен только для чтения.
  Future<void> _listHandoffs(HttpRequest request) {
    final session = _requireHandoffSession(request);
    _json(request.response, HttpStatus.ok, _handoffSnapshotJson(session));
    return Future<void>.value();
  }

  /// Создаёт запрос «продолжить чат на другом экране».
  ///
  /// Это ещё не передача: целевой экран должен подтвердить. Сервер проверяет
  /// живую сессию, возможность принять handoff и текущего владельца чата,
  /// чтобы устаревшее окно не отняло управление у нового.
  Future<void> _requestHandoff(HttpRequest request) async {
    final session = _requireHandoffSession(request);
    // Наблюдатель не распоряжается чужим вниманием: чтобы передать чат или
    // позвать второй экран, он должен сначала выйти из слежения.
    _requireNotFollowing(session);
    final body = await _body(request);
    final chatId = _string(body, 'chatId');
    final targetFingerprint = _string(body, 'targetSession');
    final mode = HandoffMode.parse(body['mode'] ?? HandoffMode.move.name);
    if (mode == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_handoff_mode',
        'mode must be "move" or "mirror"',
      );
    }
    final chat = await _backend.chat(chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final target = _sessionByFingerprint(targetFingerprint);
    if (target == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'handoff_target_not_found',
        'the target screen is not connected',
      );
    }
    if (target.id == session.id) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'handoff_same_session',
        'the chat is already open on this screen',
      );
    }
    // Старый клиент не покажет баннер подтверждения. Отправлять ему запрос
    // бессмысленно: он либо молча проигнорирует событие, либо откроет чат без
    // подтверждения, чего транзакция как раз должна избегать.
    if (target.capabilities?.handoff != true) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_not_supported',
        'the target screen cannot accept a handoff',
      );
    }
    final owner = _handoffs.ownerOf(chatId);
    if (owner != null && owner.ownerSessionId != session.id) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_handed_off',
        'the chat is controlled by another screen',
      );
    }
    final wantsWorkspace = body['workspace'] == true;
    ClientWorkspace? workspace;
    if (wantsWorkspace) {
      // Старый клиент не умеет открыть остальные чаты: он показал бы только
      // один и оставил остальные висеть в источнике. Поэтому нужен отдельный
      // манифест, а не только `handoff`.
      if (target.capabilities?.workspace != true) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'workspace_not_supported',
          'the target screen cannot restore a workspace',
        );
      }
      workspace = await _buildWorkspace(session, chatId, chat: chat);
      final foreign = _foreignOwnedChatIds(workspace, session.id);
      if (foreign.isNotEmpty) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'chat_handed_off',
          'one of the workspace chats is controlled by another screen',
        );
      }
    }
    final anchor = body['anchorSeq'];
    final requestRecord = _handoffs.request(
      chatId: chatId,
      chatTitle: chat.title,
      fromSessionId: session.id,
      toSessionId: target.id,
      mode: mode,
      anchorSeq: anchor is num && anchor.isFinite && anchor >= 0
          ? anchor.toInt()
          : null,
      workspace: workspace,
    );
    if (requestRecord == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_in_progress',
        'another handoff for this chat is already waiting',
      );
    }
    _emitHandoffEvent(
      name: 'handoffRequested',
      chatId: chatId,
      targetSessionId: target.id,
      data: _handoffRequestJson(requestRecord),
    );
    _json(
      request.response,
      HttpStatus.accepted,
      _handoffRequestJson(requestRecord),
    );
  }

  /// Собирает снимок рабочей области источника.
  ///
  /// Набор берётся из присутствия: клиент присылает открытые чаты, а активный
  /// чат всегда входит в него. Заголовки читаются из агента: целевой экран
  /// мог ещё не загрузить список, а показывать «3 чата» без названий неудобно.
  /// Размер ограничен: десять-двадцать вкладок — уже не контекст, а свалка.
  Future<ClientWorkspace> _buildWorkspace(
    ClientSession source,
    String activeChatId, {
    Chat? chat,
  }) async {
    final ids = <String>[activeChatId];
    for (final id in source.workspaceChatIds) {
      if (id.isEmpty || ids.contains(id)) continue;
      if (ids.length >= _maxWorkspaceChats) break;
      ids.add(id);
    }
    final chats = <ClientWorkspaceChat>[];
    for (var index = 0; index < ids.length; index++) {
      final id = ids[index];
      final resolved = index == 0 && chat != null && chat.id == id
          ? chat
          : await _backend.chat(id);
      if (resolved == null) continue;
      chats.add(ClientWorkspaceChat(id: id, title: resolved.title));
    }
    return ClientWorkspace(
      chats: chats,
      activeChatId: activeChatId,
      activeArea: ClientWorkspaceArea.parse(source.activeArea),
      activeProjectId: source.activeProjectId,
    );
  }

  /// Чаты рабочей области, которыми уже управляет другой экран.
  ///
  /// Перенос всей области не должен отнимать чат, открытый на третьем экране:
  /// иначе один пользователь получил бы два владельца и гонку, от которой
  /// защищает транзакция.
  List<String> _foreignOwnedChatIds(
    ClientWorkspace workspace,
    String sourceSessionId,
  ) {
    final result = <String>[];
    for (final chat in workspace.chats) {
      final owner = _handoffs.ownerOf(chat.id);
      if (owner != null && owner.ownerSessionId != sourceSessionId) {
        result.add(chat.id);
      }
    }
    return result;
  }

  /// Подтверждает входящий запрос от имени целевого экрана.
  Future<void> _acceptHandoff(HttpRequest request, String id) {
    final session = _requireHandoffSession(request);
    final accepted = _handoffs.accept(id, session.id);
    if (accepted == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff request is no longer available',
      );
    }
    // `mirror` — не передача управления, а второй экран. Если целевой клиент
    // умеет follow, после подтверждения он становится наблюдателем: следует
    // за активным чатом и позицией источника, а сервер отклоняет его
    // изменения. Старый клиент с одним `handoff` открывает чат как раньше и
    // остаётся полноценным экраном. Владение чатом не меняется.
    final target = _clientSessions.byId(accepted.toSessionId);
    if (accepted.mode == HandoffMode.mirror &&
        target?.capabilities?.follow == true) {
      _clientSessions.startFollowing(
        accepted.toSessionId,
        accepted.fromSessionId,
        chatId: accepted.chatId,
      );
    }
    _emitHandoffAccepted(accepted);
    _json(request.response, HttpStatus.ok, _handoffAcceptedJson(accepted));
    return Future<void>.value();
  }

  /// Отклоняет входящий запрос. Источник сразу узнаёт ответ.
  Future<void> _declineHandoff(HttpRequest request, String id) {
    final session = _requireHandoffSession(request);
    final declined = _handoffs.decline(id, session.id);
    if (declined == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff request is no longer available',
      );
    }
    _emitHandoffEvent(
      name: 'handoffDeclined',
      chatId: declined.chatId,
      targetSessionId: declined.fromSessionId,
      data: {
        'handoffId': declined.id,
        'chatId': declined.chatId,
        'revision': _handoffs.revision,
      },
    );
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Отменяет запрос или уже принятую передачу.
  ///
  /// Источник может передумать до подтверждения, а любой участник — отпустить
  /// управление после. В обоих случаях чат снова доступен для ввода.
  Future<void> _cancelHandoff(HttpRequest request, String id) {
    final session = _requireHandoffSession(request);
    final cancelled = _handoffs.cancel(id, session.id);
    if (cancelled == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff is no longer active',
      );
    }
    final record = cancelled.request;
    _emitHandoffEvent(
      name: 'handoffCancelled',
      chatId: record.chatId,
      targetSessionId: record.fromSessionId == session.id
          ? record.toSessionId
          : record.fromSessionId,
      data: {
        'handoffId': record.id,
        'chatId': record.chatId,
        'reason': 'cancelled',
        'revision': _handoffs.revision,
      },
    );
    if (cancelled.releasedOwners.isNotEmpty) {
      for (final owner in cancelled.releasedOwners) {
        _emitHandoffEnded(owner, reason: 'cancelled');
      }
    } else if (cancelled.released case final owner?) {
      _emitHandoffEnded(owner, reason: 'cancelled');
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок запросов, адресованных устройству текущего экрана.
  Future<void> _listDeviceRequests(HttpRequest request) {
    final session = _requireHandoffSession(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    _json(request.response, HttpStatus.ok, {
      'revision': _deviceRequests.revision,
      'supportsDeviceRequests': true,
      'pending': [
        for (final item in _deviceRequests.pendingForDevice(deviceKey))
          {...item.toJson(), 'revision': _deviceRequests.revision},
      ],
    });
    return Future<void>.value();
  }

  /// Создаёт адресный запрос агента к устройству.
  ///
  /// Маршрут нужен агентским интеграциям и контрактным тестам: встроенный
  /// инструмент модели вызывает тот же сервис напрямую. Возможность выбирает
  /// сервер по манифесту, а риск действия — по его имени, а не по телу
  /// запроса.
  Future<void> _createDeviceRequest(HttpRequest request) async {
    final session = _requireHandoffSession(request);
    _requireNotFollowing(session);
    final body = await _body(request);
    final action = DeviceRequestAction.parse(body['action']);
    if (action == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_request_action',
        'action must be a known device action',
      );
    }
    final declared = body['targetCapability'] == null
        ? null
        : DeviceRequestCapability.parse(body['targetCapability']);
    if (declared == null && body['targetCapability'] != null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_capability',
        'targetCapability must be a known capability',
      );
    }
    final chatId = _optionalString(body, 'chatId');
    if (chatId != null) {
      _requireChatOwner(request, chatId);
      final chat = await _backend.chat(chatId);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $chatId not found',
        );
      }
    }
    final ttl = _deviceRequestTtl(body['expiresInMs']);
    try {
      final start = _deviceRequests.request(
        action: action,
        origin: ActionOrigin(
          actor: ActionActor.agent,
          sessionFingerprint: ApiAccessLog.fingerprint(session.id),
          deviceKey: ClientSessionRegistry.deviceKeyOf(session),
          clientId: session.clientId,
          deviceName: _deviceNameFor(session),
          at: _clientSessions.now,
        ),
        requestId: _optionalString(body, 'requestId'),
        deviceKey: _optionalString(body, 'deviceId'),
        deviceHint:
            _optionalString(body, 'device') ??
            _optionalString(body, 'deviceName'),
        chatId: chatId,
        title: _optionalString(body, 'title'),
        payload: _deviceRequestMap(body['payload']),
        expiresIn: ttl,
        declaredCapability: declared,
      );
      _json(request.response, HttpStatus.accepted, {
        'revision': _deviceRequests.revision,
        'request': {
          ...start.request.toJson(),
          'revision': _deviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(_deviceRequestFailure(error), stack);
    }
  }

  /// Подтверждает запрос с экрана адресованного устройства.
  Future<void> _acceptDeviceRequest(HttpRequest request, String id) async {
    final session = _requireHandoffSession(request);
    // Следящий экран — наблюдатель, а не второй пульт: подтверждение меняет
    // состояние запроса и может дать агенту право продолжить опасный шаг.
    _requireNotFollowing(session);
    final body = await _body(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    try {
      final outcome = _deviceRequests.accept(
        id,
        deviceKey: deviceKey,
        capabilities:
            _deviceRequestCapabilitiesFor(deviceKey) ?? session.capabilities,
        trusted: _isDeviceTrustedNow(session, deviceKey),
        mayApproveDestructive: _approvalPolicyFor(session)
            .allowsDestructiveApprovals,
        result: _deviceRequestMap(body['result']),
        reason: _optionalString(body, 'reason'),
      );
      _json(request.response, HttpStatus.ok, {
        'revision': _deviceRequests.revision,
        'request': {
          ...outcome.request.toJson(),
          'revision': _deviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(_deviceRequestFailure(error), stack);
    }
  }

  /// Отклоняет запрос. Отказ доступен с любого экрана устройства.
  Future<void> _declineDeviceRequest(HttpRequest request, String id) async {
    final session = _requireHandoffSession(request);
    final body = await _body(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    try {
      final outcome = _deviceRequests.decline(
        id,
        deviceKey: deviceKey,
        reason: _optionalString(body, 'reason'),
      );
      _json(request.response, HttpStatus.ok, {
        'revision': _deviceRequests.revision,
        'request': {
          ...outcome.request.toJson(),
          'revision': _deviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(_deviceRequestFailure(error), stack);
    }
  }

  /// Переводит доменную причину в HTTP-ошибку.
  AgentApiException _deviceRequestFailure(DeviceRequestException error) {
    final (status, code) = switch (error.problem) {
      DeviceRequestProblem.invalidAction => (
        HttpStatus.badRequest,
        'bad_device_request_action',
      ),
      DeviceRequestProblem.noCapableDevice => (
        HttpStatus.conflict,
        'no_capable_device',
      ),
      DeviceRequestProblem.deviceNotFound => (
        HttpStatus.notFound,
        'device_not_found',
      ),
      DeviceRequestProblem.deviceOffline => (
        HttpStatus.conflict,
        'device_offline',
      ),
      DeviceRequestProblem.capabilityUnsupported => (
        HttpStatus.conflict,
        'device_capability_not_supported',
      ),
      DeviceRequestProblem.untrustedDevice => (
        HttpStatus.forbidden,
        'device_not_trusted',
      ),
      DeviceRequestProblem.destructiveForbidden => (
        HttpStatus.forbidden,
        'device_destructive_forbidden',
      ),
      DeviceRequestProblem.alreadyResolved => (
        HttpStatus.conflict,
        'device_request_unavailable',
      ),
      DeviceRequestProblem.payloadTooLarge => (
        HttpStatus.requestEntityTooLarge,
        'device_request_payload_too_large',
      ),
      DeviceRequestProblem.wrongDevice => (
        HttpStatus.forbidden,
        'device_request_wrong_device',
      ),
    };
    final detail = error.detail.isEmpty ? error.problem.name : error.detail;
    return AgentApiException(status, code, detail);
  }

  /// Ищет живое устройство под запрос.
  DeviceRequestTargetResult _resolveDeviceRequestTarget(
    DeviceRequestTargetQuery query,
  ) {
    final targets = _liveDeviceRequestTargets();
    final key = query.deviceKey?.trim() ?? '';
    if (key.isNotEmpty) {
      for (final target in targets) {
        if (target.deviceKey != key) continue;
        if (!target.supports(query.capability)) {
          return const DeviceRequestTargetResult.failure(
            DeviceRequestProblem.capabilityUnsupported,
          );
        }
        return DeviceRequestTargetResult.found(target);
      }
      // Устройство могло быть известно раньше и просто закрыть все окна.
      final known =
          _deviceCache.containsKey(key) ||
          _clientSessions.list().any(
            (session) => ClientSessionRegistry.deviceKeyOf(session) == key,
          );
      return DeviceRequestTargetResult.failure(
        known
            ? DeviceRequestProblem.deviceOffline
            : DeviceRequestProblem.deviceNotFound,
      );
    }
    final hint = query.deviceHint?.trim().toLowerCase() ?? '';
    final filtered = hint.isEmpty
        ? targets
        : [
            for (final target in targets)
              if (target.deviceKey.toLowerCase().contains(hint) ||
                  target.deviceName.toLowerCase().contains(hint))
                target,
          ];
    for (final target in filtered) {
      if (target.supports(query.capability)) {
        return DeviceRequestTargetResult.found(target);
      }
    }
    if (filtered.isNotEmpty) {
      return const DeviceRequestTargetResult.failure(
        DeviceRequestProblem.capabilityUnsupported,
      );
    }
    return const DeviceRequestTargetResult.failure(
      DeviceRequestProblem.noCapableDevice,
    );
  }

  /// Живые устройства без досок состояния.
  ///
  /// Монитор только читает и не может подтвердить запрос, поэтому адресатом
  /// он не становится. Порядок ставит основное устройство и текущее внимание
  /// вперёд: запрос без явного адресата должен попасть туда, где пользователь
  /// действительно работает.
  List<DeviceRequestTarget> _liveDeviceRequestTargets() {
    final at = _clientSessions.now;
    final preferred =
        _clientSessions.controlDeviceKey ??
        _clientSessions.attentionDeviceKeyAt(at);
    final byKey = <String, DeviceRequestTarget>{};
    for (final session in _clientSessions.list()) {
      if (session.isMonitor || session.isExpiredAt(at)) continue;
      final key = ClientSessionRegistry.deviceKeyOf(session);
      if (key.isEmpty) continue;
      final existing = byKey[key];
      final capabilities =
          _deviceRequestCapabilitiesFor(key) ?? session.capabilities;
      final trusted = _isDeviceTrustedNow(session, key);
      byKey[key] = DeviceRequestTarget(
        deviceKey: key,
        deviceName: _deviceNameFor(session),
        // Манифест одного окна не должен скрывать возможность соседнего:
        // effectiveCapabilitiesOfDevice уже объединяет живые экраны.
        capabilities: capabilities ?? existing?.capabilities,
        trusted: trusted || (existing?.trusted ?? false),
        // Trusted — это сопряжение, а не право на опасные действия. Второй
        // флаг читает сохранённую политику устройства; без него код,
        // сопряжённый по коду, получил бы destructive-запрос с политикой safe.
        mayApproveDestructive:
            _approvalPolicyFor(session).allowsDestructiveApprovals ||
            (existing?.mayApproveDestructive ?? false),
      );
    }
    return [...byKey.values]..sort((a, b) {
      final aPreferred = a.deviceKey == preferred ? 0 : 1;
      final bPreferred = b.deviceKey == preferred ? 0 : 1;
      if (aPreferred != bPreferred) return aPreferred - bPreferred;
      return a.deviceName.compareTo(b.deviceName);
    });
  }

  /// Доверие конкретного представления или записи устройства.
  bool _isDeviceTrustedNow(ClientSession session, String deviceKey) =>
      session.trusted || (_deviceCache[deviceKey]?.trusted ?? false);

  /// Возможности живых экранов устройства без досок состояния.
  ///
  /// Монитор не может подтвердить запрос, поэтому его `diffView` не должен
  /// делать устройство адресатом: иначе карточка пришла бы телефону, который
  /// эту поверхность не показывает. `combine` сохраняет прежний OR по окнам и
  /// возвращает `null`, если манифеста не было ни у одного экрана.
  DeviceCapabilities? _deviceRequestCapabilitiesFor(String deviceKey) {
    final at = _clientSessions.now;
    final manifests = <DeviceCapabilities?>[];
    for (final session in _clientSessions.list()) {
      if (session.isMonitor || session.isExpiredAt(at)) continue;
      if (ClientSessionRegistry.deviceKeyOf(session) != deviceKey) continue;
      manifests.add(session.capabilities);
    }
    return DeviceCapabilities.combine(manifests);
  }

  /// Ограничивает срок запроса разумным окном.
  Duration? _deviceRequestTtl(Object? raw) {
    if (raw is! num || !raw.isFinite || raw <= 0) return null;
    return Duration(milliseconds: raw.toInt());
  }

  /// JSON-объект из тела запроса.
  Map<String, Object?> _deviceRequestMap(Object? raw) {
    if (raw is! Map) return const {};
    return {
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }

  /// Сессия, от имени которой пришёл запрос handoff.
  ClientSession _requireHandoffSession(HttpRequest request) {
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    return session;
  }

  /// Находит живое представление по короткому fingerprint из списка экранов.
  ClientSession? _sessionByFingerprint(String fingerprint) {
    if (fingerprint.isEmpty) return null;
    for (final session in _clientSessions.list()) {
      if (ApiAccessLog.fingerprint(session.id) == fingerprint) return session;
    }
    return null;
  }

  /// Снимок handoff вместе с ревизией.
  Map<String, Object?> _handoffSnapshotJson(ClientSession session) => {
    'revision': _handoffs.revision,
    'supportsHandoff': true,
    'supportsWorkspace': true,
    'supportsFollow': true,
    'pending': [
      for (final request in _handoffs.pendingForSession(session.id))
        _handoffRequestJson(request),
    ],
    'outgoing': [
      for (final request in _handoffs.pendingFrom(session.id))
        _handoffRequestJson(request),
    ],
    'active': [
      for (final owner in _handoffs.owners())
        _handoffOwnerJson(owner, currentSessionId: session.id),
    ],
  };

  /// JSON запроса. Сырые id сессий наружу не отдаются, только fingerprint.
  Map<String, Object?> _handoffRequestJson(ClientHandoffRequest request) {
    final from = _clientSessions.byId(request.fromSessionId);
    return {
      'revision': _handoffs.revision,
      'handoffId': request.id,
      'chatId': request.chatId,
      'chatTitle': request.chatTitle,
      'fromSessionId': ApiAccessLog.fingerprint(request.fromSessionId),
      'fromDeviceName': from == null ? '' : _deviceNameFor(from),
      'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
      'mode': request.mode.name,
      'anchorSeq': request.anchorSeq,
      'workspace': request.workspace?.toJson(),
      'createdAt': request.createdAt.toUtc().toIso8601String(),
      'expiresAt': request.expiresAt.toUtc().toIso8601String(),
    };
  }

  /// JSON принятой передачи.
  Map<String, Object?> _handoffAcceptedJson(ClientHandoffRequest request) {
    final target = _clientSessions.byId(request.toSessionId);
    return {
      'revision': _handoffs.revision,
      'handoffId': request.id,
      'chatId': request.chatId,
      'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
      'toDeviceName': target == null ? '' : _deviceNameFor(target),
      'mode': request.mode.name,
      'generation': request.generation ?? 0,
      'workspace': request.workspace?.toJson(),
    };
  }

  /// JSON владельца чата.
  Map<String, Object?> _handoffOwnerJson(
    ClientHandoffOwner owner, {
    required String currentSessionId,
  }) {
    final session = _clientSessions.byId(owner.ownerSessionId);
    return {
      'revision': _handoffs.revision,
      'handoffId': owner.handoffId,
      'chatId': owner.chatId,
      'fromSessionId': ApiAccessLog.fingerprint(owner.fromSessionId),
      'ownerSessionId': ApiAccessLog.fingerprint(owner.ownerSessionId),
      'ownerDeviceName': session == null ? '' : _deviceNameFor(session),
      'mode': HandoffMode.move.name,
      'generation': owner.generation,
      'acceptedAt': owner.acceptedAt.toUtc().toIso8601String(),
      'ownedByCurrent': owner.ownerSessionId == currentSessionId,
      // Снять передачу может только её участник: источник передумал или
      // целевой экран отпускает управление. Третьему экрану кнопка не нужна:
      // сервер всё равно отклонит его запрос.
      'canRelease':
          owner.fromSessionId == currentSessionId ||
          owner.ownerSessionId == currentSessionId,
    };
  }

  /// Публикует handoff-событие. [targetSessionId] ограничивает доставку одним
  /// представлением; без него событие видят все окна.
  void _emitHandoffEvent({
    required String name,
    required String chatId,
    required Map<String, Object?> data,
    String? targetSessionId,
  }) {
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _HandoffEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }

  /// Рассылает новое состояние управления терминалом.
  ///
  /// Снимок собирается без текущей сессии: признаки `ownedByCurrent` и
  /// `requestedByCurrent` добавляются при отправке конкретному соединению,
  /// потому что событие одно на все окна.
  void _emitRunClaimChanged(RunControlLease lease, {required String reason}) {
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _RunClaimChanged(
        chatId: lease.chatId,
        runId: lease.runId,
        claim: _runControlState(
          lease,
          null,
          terminal:
              _terminalApi?.terminalForRun(lease.chatId, lease.runId) != null,
        ),
        reason: reason,
      ),
    );
  }

  /// Сообщает о принятой передаче всем окнам.
  void _emitHandoffAccepted(ClientHandoffRequest request) {
    final target = _clientSessions.byId(request.toSessionId);
    _emitHandoffEvent(
      name: 'handoffAccepted',
      chatId: request.chatId,
      data: {
        'revision': _handoffs.revision,
        'handoffId': request.id,
        'chatId': request.chatId,
        'fromSessionId': ApiAccessLog.fingerprint(request.fromSessionId),
        'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
        'toDeviceName': target == null ? '' : _deviceNameFor(target),
        'mode': request.mode.name,
        'generation': request.generation ?? 0,
        'workspace': request.workspace?.toJson(),
      },
    );
  }

  /// Сообщает, что владение чатом снято.
  void _emitHandoffEnded(ClientHandoffOwner owner, {required String reason}) {
    _emitHandoffEvent(
      name: 'handoffEnded',
      chatId: owner.chatId,
      data: {
        'revision': _handoffs.revision,
        'handoffId': owner.handoffId,
        'chatId': owner.chatId,
        'generation': owner.generation,
        'reason': reason,
      },
    );
  }

  /// Рассылает последствия исчезнувшей сессии или удалённого чата.
  ///
  /// [reason] — почему запись исчезла: `session_gone` для закрытого экрана и
  /// `chat_deleted` для удалённого чата. Причина уходит клиенту, чтобы он
  /// отличил обрыв участника от собственной отмены.
  ///
  /// Запрос уходит обоим участникам: тот, кто ещё жив, должен убрать баннер
  /// или перестать ждать ответа. Исчезнувшая сессия событие всё равно не
  /// получит, а адресность не даёт запросу всплыть на третьем экране.
  void _emitHandoffCleanup(
    ClientHandoffCleanup cleanup, {
    required String reason,
  }) {
    for (final request in cleanup.cancelled) {
      for (final target in {request.fromSessionId, request.toSessionId}) {
        _emitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: target,
          data: {
            'revision': _handoffs.revision,
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': reason,
          },
        );
      }
    }
    for (final owner in cleanup.released) {
      _emitHandoffEnded(owner, reason: reason);
    }
  }

  /// Запрещает действия, которые меняют общий чат, на следящем экране.
  ///
  /// Слежение — это наблюдение, а не второй пульт. Даже без `move` планшет с
  /// сенсорным экраном не должен незаметно отправить сообщение, поменять
  /// очередь или открыть гостевую ссылку. Ошибка отдельная от
  /// `chat_handed_off`: пользователь должен понимать, что экран именно
  /// следит, а не что чат забрали.
  void _requireNotFollowing(ClientSession? session) {
    if (session?.isFollowing != true) return;
    throw const AgentApiException(
      HttpStatus.conflict,
      'follow_mode_read_only',
      'the screen is following another screen and cannot change the chat',
    );
  }

  /// Проверяет, что текущее представление владеет чатом после `move`.
  ///
  /// Проверка стоит на всех изменяющих маршрутах чата, а не только в
  /// отправке сообщения: очередь, черновик, правки, метаданные, ход и решения
  /// по карточкам тоже меняют общее состояние. Чтение и присутствие остаются
  /// доступны: источник должен видеть, что работа продолжена. Отметка
  /// прочтения — исключение: она двигает общий курсор, поэтому следящий экран
  /// отдельно отклоняется в `_markChatRead`.
  void _requireChatOwner(HttpRequest request, String chatId) {
    final session = _requestSession(request);
    // Следящий экран — только наблюдатель. Проверка стоит до владельца: даже
    // если чат никому не передан, планшет не должен незаметно менять общий
    // чат с сенсорного экрана.
    _requireNotFollowing(session);
    final owner = _handoffs.ownerOf(chatId);
    if (owner == null) return;
    if (session != null && session.id == owner.ownerSessionId) return;
    throw const AgentApiException(
      HttpStatus.conflict,
      'chat_handed_off',
      'the chat is controlled by another screen',
    );
  }

  /// Проверяет владельца чата, к которому относится карточка взаимодействия.
  ///
  /// Чат берётся из живой карточки, а не из тела запроса: id карточки чата не
  /// содержит, а подставить чужой чат клиент не должен. Карточка уже закрыта
  /// или бэкенд не умеет её искать — проверять нечего: решение всё равно не
  /// изменит чужой чат.
  ///
  /// Остановка (`deny`, отмена хода) под проверку не попадает: опасное действие
  /// должно уметь остановить любой экран, который показывает карточку.
  void _requireCardOwner(HttpRequest request, String? chatId) {
    if (chatId == null) return;
    _requireChatOwner(request, chatId);
  }

  /// Чат карточки по её id или `null`, если бэкенд не умеет ответить.
  ///
  /// Отсутствие интерфейса — старая конфигурация без многоэкранности; в ней
  /// передачи чата нет, поэтому и проверять нечего.
  String? _cardChatId(String id, _InteractionCard card) {
    // Object, а не AgentApi: статический тип не знает о необязательных
    // интерфейсах, которые реализует локальный адаптер.
    final Object backend = _backend;
    if (card == _InteractionCard.approval) {
      return backend is ApprovalLookupApi
          ? backend.pendingApproval(id)?.chatId
          : null;
    }
    if (backend is! InteractionLookupApi) return null;
    return switch (card) {
      _InteractionCard.question => backend.pendingQuestion(id)?.chatId,
      _InteractionCard.editFileChanges =>
        backend.pendingEditFileChangesRequest(id)?.chatId,
      _InteractionCard.approval => null,
    };
  }

  /// Меняет ли маршрут чата общее состояние.
  static bool _isChatMutation(HttpRequest request, List<String> rest) {
    if (request.method == 'GET') return false;
    if (rest.length > 1 && (rest[1] == 'read' || rest[1] == 'presence')) {
      // Прочтение и присутствие не меняют содержимое чата, поэтому проверку
      // владельца они обходят. Следящий экран при этом отдельно отклоняется в
      // `_markChatRead`: курсор прочтения общий, и наблюдатель не должен
      // гасить непрочитанное у источника. Присутствие наблюдателю разрешено.
      return false;
    }
    if (rest.length >= 3 && rest[1] == 'draft' && rest[2] == 'presence') {
      // Курсор в чужом черновике — внимание, а не запись. Следящий экран
      // должен показывать, где печатает владелец, не получая права на текст.
      return false;
    }
    if (rest.length >= 4 && rest[1] == 'runs') {
      // Терминал запуска — отдельный ресурс со своим lease. Передача чата не
      // должна блокировать владельцу освобождение ввода, иначе старый экран
      // не смог бы передать терминал новому.
      return false;
    }
    return true;
  }

  /// Загружает реестр устройств в память при старте.
  ///
  /// Ошибка базы не мешает поднять API: присутствие и сессии остаются
  /// рабочими, а имя устройства будет браться из заголовка клиента.
  Future<void> _loadDevices() async {
    final store = clientDevices;
    if (store != null) {
      try {
        final devices = await store.list();
        _deviceCache
          ..clear()
          ..addEntries(devices.map((device) => MapEntry(device.id, device)));
      } on Object catch (error) {
        AppLog.root.warning('cannot load client devices', error);
      }
      // Настройка доверия читается отдельно от списка: ошибка списка не должна
      // оставлять забор выключенным, иначе сервер молча принимал бы
      // несопряжённые рукопожатия.
      await _refreshTrustState();
    }
    // Push-настройки грузятся независимо от реестра устройств: у них своя
    // таблица, и узкая сборка без реестра всё равно должна отдавать снимок.
    final pushStore = devicePush;
    if (pushStore == null) return;
    try {
      final registrations = await pushStore.list();
      _devicePushCache
        ..clear()
        ..addEntries(
          registrations.map((item) => MapEntry(item.deviceId, item)),
        );
    } on Object catch (error) {
      AppLog.root.warning('cannot load device push settings', error);
    }
  }

  /// Перечитывает настройку доверия и наличие сопряжённых устройств.
  ///
  /// Ошибка хранилища не должна ронять API: остаётся последнее известное
  /// значение, а доверие в худшем случае не включается.
  Future<void> _refreshTrustState() async {
    final store = clientDevices;
    if (store == null) {
      _trustRequired = false;
      _trustRevision = 0;
      _hasTrustedDevices = false;
      return;
    }
    try {
      final config = await store.trustConfig();
      _trustRequired = config.required;
      _trustRevision = config.revision;
      _recoveryKeySet = config.recoveryKeySet;
      _hasTrustedDevices = await store.hasTrustedDevices();
    } on Object catch (error) {
      AppLog.root.warning('cannot read device trust settings', error);
    }
  }

  /// Сохраняет последнюю активность живых сессий перед остановкой сервера.
  ///
  /// Сессии живут в памяти, поэтому без этого шага после штатного перезапуска
  /// «последняя активность» устройства осталась бы на времени рукопожатия.
  Future<void> _flushDeviceActivity() async {
    final store = clientDevices;
    if (store == null) return;
    for (final session in _clientSessions.list()) {
      try {
        await store.touch(
          ClientSessionRegistry.deviceKeyOf(session),
          session.lastSeenAt,
        );
      } on Object catch (error) {
        AppLog.root.fine('cannot persist device activity: $error');
      }
    }
  }

  /// Записывает устройство из заголовков рукопожатия в кэш и хранилище.
  ///
  /// [capabilities] сохраняется последним известным манифестом: адресный push
  /// должен знать возможности устройства и тогда, когда живой сессии уже нет.
  /// [capabilitiesRevision] не даёт запоздавшему рукопожатию откатить
  /// обновление, которое клиент успел прислать отдельным запросом.
  Future<ClientDevice?> _recordDevice(
    ClientSessionInfo info, {
    DeviceCapabilities? capabilities,
    int? capabilitiesRevision,
  }) async {
    final store = clientDevices;
    if (store == null) return null;
    final key = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    if (key.isEmpty) return null;
    try {
      final device = await store.recordSeen(
        id: key,
        name: info.name,
        platform: info.platform,
        app: info.app,
        appVersion: info.version,
        lastSeenAt: _clientSessions.now,
        capabilities: capabilities,
        capabilitiesRevision: capabilitiesRevision,
      );
      _deviceCache[device.id] = device;
      return device;
    } on Object catch (error) {
      AppLog.root.warning('cannot record client device', error);
      return null;
    }
  }

  /// Манифест возможностей сессии, к которой относится запрос.
  ///
  /// `null` — запрос без сессии, неизвестная сессия или старый клиент. Тогда
  /// сохраняется прежнее поведение: полный diff и все действия.
  DeviceCapabilities? _requestCapabilities(HttpRequest request) {
    final sessionId = request.headers.value(_clientSessionHeader);
    if (sessionId == null || sessionId.isEmpty) return null;
    return _clientSessions.byId(sessionId)?.capabilities;
  }

  /// Политика подтверждений устройства текущего запроса.
  ///
  /// Читается из реестра, а не из `trusted`: ключ устройства означает
  /// сопряжение, а не разрешение на опасные действия. Без реестра (встроенная
  /// или узкая конфигурация) сохраняется прежнее поведение: безопасные
  /// действия доступны, destructive — доверенному представлению.
  DeviceApprovalPolicy _approvalPolicyFor(ClientSession? session) {
    if (clientDevices == null) {
      return (session?.trusted ?? false)
          ? DeviceApprovalPolicy.destructive
          : DeviceApprovalPolicy.safe;
    }
    if (session == null) return DeviceApprovalPolicy.none;
    return _deviceCache[ClientSessionRegistry.deviceKeyOf(session)]
            ?.approvalPolicy ??
        DeviceApprovalPolicy.none;
  }

  /// Политика подтверждений, применимая к карточке в этом запросе.
  DeviceApprovalPolicy _requestApprovalPolicy(HttpRequest request) =>
      _approvalPolicyFor(_requestSession(request));

  /// Имя устройства для снимка присутствия.
  String _deviceNameFor(ClientSession session) {
    final device = _deviceCache[ClientSessionRegistry.deviceKeyOf(session)];
    if (device != null && device.name.isNotEmpty) return device.name;
    if (session.clientName.isNotEmpty) return session.clientName;
    return ClientDevice.fallbackName(
      app: session.clientApp,
      platform: session.clientPlatform,
    );
  }

  /// Снимок реестра устройств: persistent-записи вместе с живыми сессиями.
  ///
  /// Устройство без сессий остаётся в списке с сохранённой последней
  /// активностью. Устройство в сети берёт максимум из записи и живых сессий:
  /// база обновляется не на каждый heartbeat, а присутствие знает точное время.
  List<Map<String, Object?>> _clientDevicesJson({
    required String? currentSessionId,
  }) {
    final now = _clientSessions.now;
    final sessions = _clientSessions.list();
    final byDevice = <String, List<ClientSession>>{};
    for (final session in sessions) {
      byDevice
          .putIfAbsent(ClientSessionRegistry.deviceKeyOf(session), () => [])
          .add(session);
    }
    final keys = {
      ..._deviceCache.keys,
      ...byDevice.keys,
      ..._devicePushCache.keys,
    };
    final items = [
      for (final key in keys)
        _clientDeviceJson(
          key: key,
          cached: _deviceCache[key],
          sessions: byDevice[key] ?? const [],
          currentSessionId: currentSessionId,
          now: now,
        ),
    ];
    return [...items]..sort((a, b) {
      final byOnline = (b['online'] == true ? 1 : 0).compareTo(
        a['online'] == true ? 1 : 0,
      );
      if (byOnline != 0) return byOnline;
      final left = a['lastSeenAt'];
      final right = b['lastSeenAt'];
      if (left is String && right is String) {
        final bySeen = right.compareTo(left);
        if (bySeen != 0) return bySeen;
      }
      return '${a['name']}'.compareTo('${b['name']}');
    });
  }

  Map<String, Object?> _clientDeviceJson({
    required String key,
    required ClientDevice? cached,
    required List<ClientSession> sessions,
    required String? currentSessionId,
    required DateTime now,
  }) {
    final firstSession = sessions.isEmpty ? null : sessions.first;
    final platform = cached?.platform.isNotEmpty == true
        ? cached!.platform
        : firstSession?.clientPlatform ?? '';
    final app = cached?.app.isNotEmpty == true
        ? cached!.app
        : firstSession?.clientApp ?? '';
    final version = cached?.appVersion.isNotEmpty == true
        ? cached!.appVersion
        : firstSession?.clientVersion ?? '';
    final fallbackName = ClientDevice.fallbackName(
      app: app,
      platform: platform,
    );
    final sessionName = firstSession?.clientName ?? '';
    final name = switch (cached?.name) {
      final value? when value.isNotEmpty => value,
      _ when sessionName.isNotEmpty => sessionName,
      _ => fallbackName,
    };
    // Устройство, известное только по push-настройкам, не должно выглядеть
    // «только что активным»: время активности — когда их заводили, иначе
    // запись из чужого запроса всплывала бы вверху списка как живая.
    final push = _devicePushCache[key];
    var lastSeenAt =
        cached?.lastSeenAt ?? firstSession?.createdAt ?? push?.updatedAt ?? now;
    var firstSeenAt =
        cached?.firstSeenAt ??
        firstSession?.createdAt ??
        push?.updatedAt ??
        now;
    for (final session in sessions) {
      if (session.lastSeenAt.isAfter(lastSeenAt)) {
        lastSeenAt = session.lastSeenAt;
      }
      if (session.createdAt.isBefore(firstSeenAt)) {
        firstSeenAt = session.createdAt;
      }
    }
    // Для устройства булевы возможности объединяются по живым сессиям, а
    // предел payload берётся минимальным из положительных. Сохранённая запись
    // остаётся запасным вариантом для устройства без сессий.
    final capabilities =
        _clientSessions.effectiveCapabilitiesOfDevice(key) ??
        cached?.capabilities;
    final liveRevision = _clientSessions.capabilitiesRevisionOfDevice(key);
    final capabilitiesRevision =
        liveRevision > (cached?.capabilitiesRevision ?? 0)
        ? liveRevision
        : cached?.capabilitiesRevision ?? 0;
    return {
      'id': key,
      'name': name,
      'platform': platform,
      'app': app,
      'version': version,
      'firstSeenAt': firstSeenAt.toUtc().toIso8601String(),
      'lastSeenAt': lastSeenAt.toUtc().toIso8601String(),
      'capabilities': capabilities?.toJson(),
      'capabilitiesRevision': capabilitiesRevision,
      // Серверная политика подтверждений. Старый клиент поле игнорирует, а
      // новый показывает «все / безопасные / недоступны».
      'approvalPolicy':
          (cached?.approvalPolicy ?? DeviceApprovalPolicy.none).wireName,
      'approvalPolicyRevision': cached?.approvalPolicyRevision ?? 0,
      'online': sessions.any((session) => !session.isExpiredAt(now)),
      'sessionCount': sessions.length,
      'current': sessions.any((session) => session.id == currentSessionId),
      // Ручной выбор основного устройства. У офлайн-записи всегда false:
      // сервер сбрасывает выбор, когда живой экран исчезает.
      'control': _clientSessions.isControlDevice(key),
      // Доверие — свойство устройства, а не конкретного окна. Живая сессия
      // может нести ещё не обновлённый признак, поэтому опираемся на запись.
      'trusted': cached?.trusted ?? false,
      'trustedAt': cached?.trustedAt?.toUtc().toIso8601String(),
      // null — push-настройки устройства ещё не заводились. Клиент тогда не
      // показывает политику и не притворяется, что токен есть.
      'push': _devicePushJson(push),
    };
  }

  /// Снимок адресных push-настроек устройства без самого токена.
  Map<String, Object?>? _devicePushJson(DevicePushRegistration? registration) {
    if (registration == null) return null;
    return {
      'policy': registration.policy.wireName,
      'hasToken': registration.hasToken,
      'revision': registration.revision,
      'platform': registration.platform,
      'tokenUpdatedAt': registration.tokenUpdatedAt?.toUtc().toIso8601String(),
      'revokedAt': registration.revokedAt?.toUtc().toIso8601String(),
      'quietHours': {
        'enabled': registration.quietHours.enabled,
        'startMinutes': registration.quietHours.startMinutes,
        'endMinutes': registration.quietHours.endMinutes,
        'utcOffsetMinutes': registration.quietHours.utcOffsetMinutes,
      },
    };
  }

  Map<String, Object?> _clientSessionJson(
    ClientSession session, {
    required bool current,
    required DateTime now,
    required String? attentionDeviceKey,
  }) {
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    return {
      // Короткий fingerprint вместо сырого id: список нужен для группировки и
      // подписи, а не для продолжения сессии.
      'id': ApiAccessLog.fingerprint(session.id),
      'deviceId': session.deviceId,
      'clientId': session.clientId,
      'clientApp': session.clientApp,
      'clientPackage': session.clientPackage,
      'clientVersion': session.clientVersion,
      'clientBuild': session.clientBuild,
      'clientPlatform': session.clientPlatform,
      // Имя устройства, если пользователь его задал или клиент прислал
      // подсказку. Пустая строка — старый сервер/клиент: интерфейс соберёт
      // подпись из приложения и платформы, как раньше.
      'deviceName': _deviceNameFor(session),
      // Режим представления. Старый клиент поле игнорирует, а новый по нему
      // отличает доску состояния от обычного экрана в списке устройств.
      'mode': session.mode.name,
      'createdAt': session.createdAt.toUtc().toIso8601String(),
      'lastSeenAt': session.lastSeenAt.toUtc().toIso8601String(),
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      'focused': session.focused,
      'visibility': session.visibility,
      'lastInteractionAt': session.lastInteractionAt?.toUtc().toIso8601String(),
      // null — старый клиент без манифеста. Интерфейс тогда ведёт себя как
      // раньше и не скрывает действия, которых на самом деле не знает.
      'capabilities': session.capabilities?.toJson(),
      'capabilitiesRevision': session.capabilitiesRevision,
      // Политика устройства, а не окна: право подтверждать принадлежит
      // установке и не зависит от того, какая вкладка сейчас открыта.
      'approvalPolicy':
          (_deviceCache[deviceKey]?.approvalPolicy ?? DeviceApprovalPolicy.none)
              .wireName,
      'approvalPolicyRevision':
          _deviceCache[deviceKey]?.approvalPolicyRevision ?? 0,
      'activeChatId': session.activeChatId,
      'activeChatAtEnd': session.activeChatAtEnd,
      // Рабочая область экрана: набор открытых чатов и активный раздел.
      // Старый сервер этих полей не присылал, а старый клиент их игнорирует.
      'openChatIds': (session.workspaceChatIds.toList()..sort()),
      'activeArea': session.activeArea,
      'activeProjectId': session.activeProjectId,
      // Режим наблюдения: источник отдаётся коротким fingerprint, как и id
      // сессий. Следящий экран по этому полю открывает тот же чат и скрывает
      // ввод; сервер отдельно отклоняет его изменения.
      'followSession': session.followSessionId == null
          ? null
          : ApiAccessLog.fingerprint(session.followSessionId!),
      // Позиция внимания источника, а не его курсор прочтения. null — у конца
      // ленты или позиция ещё не публиковалась.
      'lastVisibleSeq': session.lastVisibleSeq,
      // Именно экран, а не всё устройство: фоновое окно того же клиента не
      // должно выглядеть как «пользователь здесь» и глушить уведомления.
      'active': session.isPresentAt(now, _clientSessions.activeTimeout),
      'attention': deviceKey == attentionDeviceKey,
      // Ручной выбор пользователя: устройство основное для уведомлений и
      // продолжения работы. Это не признак авторизации и не замена доверию.
      'control': _clientSessions.isControlDevice(deviceKey),
      // Признак конкретного представления: после сопряжения он появляется у
      // всех окон устройства, после отзыва — сессии закрываются.
      'trusted': session.trusted,
      'presenceRevision': session.presenceRevision,
      'online': !session.isExpiredAt(now),
      'current': current,
    };
  }

  /// Входящие: сводный снимок и ручное скрытие проблемы.
  ///
  /// Отдельный маршрут, а не поле в `GET /chats`: старый клиент не должен
  /// получать тяжёлые карточки, а новый экран — перечитывать весь список
  /// чатов ради одного счётчика.
  Future<void> _routeAttention(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 && rest.first == 'digest' && request.method == 'GET') {
      final api = _requireAttentionDigestApi();
      final digest = await api.attentionDigest();
      return _json(
        request.response,
        HttpStatus.ok,
        _attentionDigestJson(digest),
      );
    }
    final api = _requireAttentionApi();
    if (rest.isEmpty && request.method == 'GET') {
      final snapshot = await api.attention();
      return _json(
        request.response,
        HttpStatus.ok,
        _attentionJson(
          snapshot,
          capabilities: _requestCapabilities(request),
          approvalPolicy: _requestApprovalPolicy(request),
          currentSessionId: _requestSession(request)?.id,
        ),
      );
    }
    // Общая пауза уведомлений. Срок и причину выбирает клиент: «до утра» —
    // это утро в его часовом поясе.
    if (rest.length == 1 && rest.first == 'pause') {
      final pauseApi = _requireAttentionPauseApi();
      if (request.method == 'PUT') {
        final body = await _body(request);
        await pauseApi.pauseNotifications(
          _utcDeadline(body),
          reason: _pauseReason(body['reason']),
        );
        return _json(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await pauseApi.resumeNotifications();
        return _json(request.response, HttpStatus.noContent, {});
      }
    }
    // Напоминание о чате. `rest.first` — chatId; срок приходит в теле, чтобы
    // клиент сам выбрал «через час» или «завтра утром» и не зависел от часов
    // сервера.
    if (rest.length == 2 && rest.last == 'snooze') {
      final snoozeApi = _requireAttentionSnoozeApi();
      if (request.method == 'PUT') {
        final body = await _body(request);
        await snoozeApi.snoozeAttention(rest.first, _utcDeadline(body));
        return _json(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await snoozeApi.unsnoozeAttention(rest.first);
        return _json(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 1 && request.method == 'DELETE') {
      await api.dismissAttention(rest.first, origin: _actionOrigin(request));
      return _json(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown attention endpoint',
    );
  }

  /// Пульт агента: активные ходы, очередь и решения по всем чатам.
  ///
  /// Отдельный маршрут, а не поле в `GET /chats`: старому клиенту не нужны
  /// живые инструменты и расход, а новому экрану — перечитывать весь список
  /// чатов ради одной строки.
  Future<void> _routeAgent(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 &&
        rest.first == 'overview' &&
        request.method == 'GET') {
      final snapshot = await _requireAgentOverviewApi().agentOverview();
      return _json(
        request.response,
        HttpStatus.ok,
        _agentOverviewJson(snapshot),
      );
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown agent endpoint',
    );
  }

  /// Срок из тела `PUT /attention/{chatId}/snooze` и `PUT /attention/pause`.
  ///
  /// Принимается ISO-8601 с часовым поясом или без: без пояса время считается
  /// UTC, чтобы одинаковый запрос из разных часовых поясов не сдвигал срок.
  static DateTime _utcDeadline(Map<String, dynamic> body) {
    final raw = _string(body, 'until');
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'expected ISO-8601 date field "until"',
      );
    }
    if (parsed.isUtc) return parsed;
    // `DateTime.parse` без пояса возвращает локальное время. Для контракта
    // такие поля — UTC, поэтому берём те же календарные значения как UTC.
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    );
  }

  /// Причина паузы из тела запроса. Неизвестное значение — ошибка, а не тихая
  /// подмена: клиент и сервер должны одинаково понимать подпись.
  static NotificationPauseReason _pauseReason(Object? raw) {
    if (raw == null) return NotificationPauseReason.focus;
    if (raw is String) {
      for (final reason in NotificationPauseReason.values) {
        if (reason.name == raw) return reason;
      }
    }
    throw const AgentApiException(
      HttpStatus.badRequest,
      'bad_field',
      'unknown notification pause reason',
    );
  }

  /// Короткий журнал отмен.
  ///
  /// `GET /actions` отдаёт только действия, которые ещё можно отменить.
  /// `POST /actions/{id}/undo` применяет снимок и отвечает свежим списком:
  /// окно на другом устройстве сразу убирает действие, не дожидаясь SSE.
  Future<void> _routeActions(HttpRequest request, List<String> rest) async {
    final api = _requireUndoApi();
    if (rest.isEmpty && request.method == 'GET') {
      final actions = await api.pendingUndoActions();
      return _json(request.response, HttpStatus.ok, {
        'windowSeconds': actionUndoWindow.inSeconds,
        'actions': [for (final action in actions) _undoJson(action)],
      });
    }
    if (rest.length == 2 && rest[1] == 'undo' && request.method == 'POST') {
      // Следящий экран — наблюдение, а не второй пульт: отмена меняет общий
      // объект так же, как удаление или правка.
      _requireNotFollowing(_requestSession(request));
      await api.undoAction(rest.first, origin: _actionOrigin(request));
      final actions = await api.pendingUndoActions();
      return _json(request.response, HttpStatus.ok, {
        'windowSeconds': actionUndoWindow.inSeconds,
        'actions': [for (final action in actions) _undoJson(action)],
      });
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown action endpoint',
    );
  }

  UndoApi _requireUndoApi() {
    final Object backend = _backend;
    if (backend is UndoApi && backend.supportsUndo) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'undo is not available',
    );
  }

  AgentOverviewApi _requireAgentOverviewApi() {
    final Object backend = _backend;
    if (backend is AgentOverviewApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'agent overview API is not available',
    );
  }

  AttentionApi _requireAttentionApi() {
    final Object backend = _backend;
    if (backend is AttentionApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention API is not available',
    );
  }

  AttentionSnoozeApi _requireAttentionSnoozeApi() {
    final Object backend = _backend;
    if (backend is AttentionSnoozeApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention snooze API is not available',
    );
  }

  AttentionPauseApi _requireAttentionPauseApi() {
    final Object backend = _backend;
    if (backend is AttentionPauseApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention pause API is not available',
    );
  }

  AttentionDigestApi _requireAttentionDigestApi() {
    final Object backend = _backend;
    if (backend is AttentionDigestApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention digest API is not available',
    );
  }

  Future<void> _routeChats(HttpRequest request, List<String> rest) async {
    // Передача управления действует на все изменения чата, а не только на
    // отправку сообщения: очередь, черновик, правки и метаданные тоже общие.
    // Чтение и отметка прочтения остаются доступны наблюдателю.
    if (rest.isNotEmpty && _isChatMutation(request, rest)) {
      _requireChatOwner(request, rest.first);
    }
    if (rest.isEmpty && request.method == 'GET') return _chats(request);
    if (rest.isEmpty && request.method == 'POST') return _createChat(request);
    if (rest.length == 1) {
      final id = rest.first;
      if (request.method == 'GET') return _chat(request, id);
      if (request.method == 'PUT') return _saveChat(request, id);
      if (request.method == 'PATCH') return _renameChat(request, id);
      if (request.method == 'DELETE') {
        final deleted = await _backend.deleteChat(
          id,
          origin: _actionOrigin(request),
        );
        // Бэкенд отдаёт и субагентов, удалённых каскадом. Пустой ответ
        // означает старый/внешний бэкенд: корневой чат всё равно закрываем.
        final ids = deleted.isEmpty ? [id] : deleted;
        for (final chatId in ids) {
          // Удалённый чат больше некому передавать: снимаем владение и
          // висящие запросы, иначе событие handoff ссылалось бы на несуществующий
          // объект.
          _emitHandoffCleanup(
            _handoffs.cleanupChat(chatId),
            reason: 'chat_deleted',
          );
          // Открывать diff в удалённом чате некуда: запрос снимается, а агент
          // получает отмену вместо ожидания до срока.
          _deviceRequests.cleanupChat(chatId, reason: 'chat_deleted');
          for (final window in _companionUploads.cleanupChat(chatId)) {
            _emitCompanionEvent(
              name: 'companionGrantClosed',
              chatId: window.chatId,
              targetSessionId: window.createdBySessionId,
              data: {
                'grantId': window.id,
                'chatId': window.chatId,
                'reason': 'chat_deleted',
              },
            );
          }
          for (final grant in _guestHandoffs.cleanupChat(chatId)) {
            _emitGuestHandoffEvent(
              name: 'guestHandoffClosed',
              chatId: grant.chatId,
              targetSessionId: grant.createdBySessionId,
              data: {
                'grantId': grant.id,
                'chatId': grant.chatId,
                'reason': 'chat_deleted',
              },
            );
          }
          _runControls.cleanupChat(chatId);
          for (final entry in _draftPresence.cleanupChat(chatId)) {
            if (!_stateEvents.isClosed) {
              _stateEvents.add(
                _DraftPresenceLeft(
                  chatId: entry.chatId,
                  sessionId: entry.sessionId,
                ),
              );
            }
          }
          _emitChatDeleted(chatId);
        }
        return _json(request.response, HttpStatus.ok, {'chatIds': ids});
      }
    }
    if (rest.length >= 2) {
      final chatId = rest.first;
      switch (rest[1]) {
        case 'draft':
          if (rest.length == 2 && request.method == 'PUT') {
            return _saveDraft(request, chatId);
          }
          if (rest.length == 3 && rest[2] == 'crdt') {
            if (request.method == 'GET') {
              return _loadDraftCrdt(request, chatId);
            }
            if (request.method == 'PUT') {
              return _saveDraftCrdt(request, chatId);
            }
          }
          if (rest.length == 3 &&
              rest[2] == 'presence' &&
              request.method == 'PUT') {
            return _saveDraftPresence(request, chatId);
          }
          if (rest.length == 3 &&
              rest[2] == 'presence' &&
              request.method == 'DELETE') {
            return _deleteDraftPresence(request, chatId);
          }
        case 'message-edits':
          if (rest.length == 2 && request.method == 'PUT') {
            return _saveMessageEdits(request, chatId);
          }
        case 'read':
          if (rest.length == 2 && request.method == 'PUT') {
            return _markChatRead(request, chatId);
          }
        case 'messages':
          if (rest.length == 2 && request.method == 'GET') {
            return _messages(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return _send(request, chatId);
          }
          if (rest.length == 3 && request.method == 'PATCH') {
            return _editMessage(request, chatId, rest[2]);
          }
          if (rest.length == 4 &&
              rest[3] == 'following' &&
              request.method == 'DELETE') {
            return _deleteFollowing(request, chatId, rest[2]);
          }
        case 'runs':
          if (rest.length == 2 && request.method == 'GET') {
            return _runs(request, chatId);
          }
          if (rest.length == 4 && rest[3] == 'claim') {
            if (request.method == 'GET') {
              return _runClaim(request, chatId, rest[2]);
            }
            if (request.method == 'POST') {
              return _claimRunTerminal(request, chatId, rest[2]);
            }
            if (request.method == 'DELETE') {
              return _releaseRunTerminal(request, chatId, rest[2]);
            }
          }
          if (rest.length == 4 &&
              rest[3] == 'terminal' &&
              request.method == 'GET') {
            return _runTerminalStream(request, chatId, rest[2]);
          }
          if (rest.length == 5 && rest[3] == 'terminal') {
            if (rest[4] == 'input' && request.method == 'POST') {
              return _runTerminalInput(request, chatId, rest[2]);
            }
            if (rest[4] == 'resize' && request.method == 'POST') {
              return _runTerminalResize(request, chatId, rest[2]);
            }
          }
        case 'usage':
          if (rest.length == 2 && request.method == 'GET') {
            return _chatUsage(request, chatId);
          }
        case 'budget':
          if (rest.length == 2 && request.method == 'PUT') {
            return _saveBudget(request, chatId);
          }
        case 'project':
          if (rest.length == 2 && request.method == 'GET') {
            return _project(request, chatId);
          }
        case 'events':
          if (rest.length == 2 && request.method == 'GET') {
            return _events(request, chatId: chatId);
          }
        case 'presence':
          if (rest.length == 2 && request.method == 'PUT') {
            await _backend.openChat(chatId);
            return _json(request.response, HttpStatus.noContent, {});
          }
        case 'turn':
          if (rest.length == 2 && request.method == 'PUT') {
            return _continueTurn(request, chatId);
          }
          if (rest.length == 2 && request.method == 'DELETE') {
            await _backend.stop(
              chatId,
              reason: request.uri.queryParameters['reason'],
              origin: _actionOrigin(request),
            );
            return _json(request.response, HttpStatus.noContent, {});
          }
          if (rest.length == 3 &&
              rest[2] == 'pause' &&
              request.method == 'POST') {
            return _pauseTurn(request, chatId);
          }
          if (rest.length == 3 &&
              rest[2] == 'recovery' &&
              request.method == 'DELETE') {
            await _session(chatId).dismissRecovery();
            return _json(request.response, HttpStatus.noContent, {});
          }
        case 'scheduled-tasks':
          if (rest.length == 2 && request.method == 'GET') {
            return _scheduledTaskCount(request, chatId);
          }
        case 'forks':
          if (rest.length == 2 && request.method == 'POST') {
            return _forkChat(request, chatId);
          }
        case 'side-chats':
          if (rest.length == 2 && request.method == 'GET') {
            return _sideChats(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return _createSideChat(request, chatId);
          }
        case 'regenerations':
          if (rest.length == 2 && request.method == 'POST') {
            return _regenerate(request, chatId);
          }
        case 'compactions':
          if (rest.length == 2 && request.method == 'POST') {
            return _compact(request, chatId);
          }
        case 'queue':
          if (rest.length == 3 && request.method == 'PATCH') {
            return _promoteQueued(request, chatId, rest[2]);
          }
          if (rest.length == 3 && request.method == 'DELETE') {
            return _removeQueued(request, chatId, rest[2]);
          }
        case 'session':
          if (rest.length == 2 && request.method == 'GET') {
            return _sessionInfo(request, chatId);
          }
        case 'host-handoff':
          if (rest.length == 2 && request.method == 'GET') {
            return _previewHostHandoff(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return _hostHandoff(request, chatId);
          }
      }
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown chat endpoint',
    );
  }

  /// Проверяет перенос чата на другой Host без копирования файлов.
  ///
  /// GET не меняет состояние и не требует владельца чата: любой экран,
  /// который видит чат, может показать предупреждение о непустой цели.
  Future<void> _previewHostHandoff(HttpRequest request, String chatId) async {
    final api = _requireHostHandoffApi();
    final targetHostId =
        request.uri.queryParameters['targetHostId']?.trim() ?? '';
    if (targetHostId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected query parameter "targetHostId"',
      );
    }
    final targetWorkspace = request.uri.queryParameters['targetWorkspace']
        ?.trim();
    final preview = await api.previewHostHandoff(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: targetWorkspace == null || targetWorkspace.isEmpty
          ? null
          : targetWorkspace,
    );
    _json(request.response, HttpStatus.ok, preview.toJson());
  }

  /// Переносит чат на другой Host вместе с рабочей папкой.
  ///
  /// Проверка владельца уже выполнена в [_routeChats] для всех изменяющих
  /// маршрутов чата. Отдельно запрещаем перенос во время хода: рабочее дерево
  /// нельзя копировать, пока агент пишет в него.
  Future<void> _hostHandoff(HttpRequest request, String chatId) async {
    final api = _requireHostHandoffApi();
    if (_backend.runningChatIds.contains(chatId)) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_running',
        'the chat is still running',
      );
    }
    final body = await _body(request);
    final targetHostId = _string(body, 'targetHostId').trim();
    if (targetHostId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected non-empty string field "targetHostId"',
      );
    }
    final result = await api.handoffHost(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: _optionalString(body, 'targetWorkspace'),
      expectedRevision: _revisionOf(body),
    );
    _scheduleChatChanged(chatId);
    _json(request.response, HttpStatus.ok, {
      'chat': _chatJson(
        result.chat,
        running: _backend.runningChatIds.contains(result.chat.id),
        waiting: _backend.waitingChatIds.contains(result.chat.id),
      ),
      'workspaceCopied': result.workspaceCopied,
      'workspace': result.workspace,
      'bytes': result.bytes,
    });
  }

  HostHandoffApi _requireHostHandoffApi() {
    final Object backend = _backend;
    if (backend is HostHandoffApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'host handoff is not available',
    );
  }

  ProjectsApi _requireProjectsApi() {
    final projects = _projectsApi;
    if (projects == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'projects API is not available',
      );
    }
    return projects;
  }

  Future<void> _search(HttpRequest request) async {
    final text = request.uri.queryParameters['q']?.trim() ?? '';
    if (text.isEmpty) {
      return _json(request.response, HttpStatus.ok, {'hits': []});
    }
    final scopeName = request.uri.queryParameters['scope'] ?? 'all';
    final scope = SearchScope.values.asNameMap()[scopeName] ?? SearchScope.all;
    final limit =
        (int.tryParse(request.uri.queryParameters['limit'] ?? '') ?? 20).clamp(
          1,
          50,
        );
    final hits = await _backend.search(
      SearchQuery(
        text: text,
        scope: scope,
        projectId: request.uri.queryParameters['projectId'],
        chatId: request.uri.queryParameters['chatId'],
        limit: limit,
      ),
    );
    return _json(request.response, HttpStatus.ok, {
      'hits': [for (final hit in hits) _searchHitJson(hit)],
    });
  }

  Future<void> _routeProjects(HttpRequest request, List<String> rest) async {
    final api = _requireProjectsApi();
    if (rest.isEmpty && request.method == 'GET') {
      final projects = await api.watchProjects().first;
      return _json(request.response, HttpStatus.ok, {
        'projects': [for (final project in projects) _projectJson(project)],
      });
    }
    if (rest.length == 1 && rest.first == 'counts' && request.method == 'GET') {
      final counts = await api.watchChatCounts().first;
      return _json(request.response, HttpStatus.ok, {'counts': counts});
    }
    // Поиск существующего проекта для нового чата: без создания и без обхода
    // файлов. Сканирование начинается только после /projects/{id}/mentions.
    if (rest.length == 1 && rest.first == 'lookup' && request.method == 'GET') {
      final hostId = request.uri.queryParameters['hostId'] ?? '';
      final workspace = request.uri.queryParameters['workspace'] ?? '';
      final project = await api.find(hostId: hostId, workspace: workspace);
      return _json(request.response, HttpStatus.ok, {
        'project': project == null ? null : _projectJson(project),
      });
    }
    if (rest.length == 2 && rest[1] == 'mentions' && request.method == 'GET') {
      final query = request.uri.queryParameters['q'] ?? '';
      final entries = await api.searchMentions(rest.first, query);
      return _json(request.response, HttpStatus.ok, {
        'entries': [for (final entry in entries) entry.toJson()],
      });
    }
    if (rest.length == 1) {
      final id = rest.first;
      if (request.method == 'PUT' || request.method == 'PATCH') {
        final body = await _body(request);
        await api.saveProject(
          _projectFromJson(id, body),
          expectedRevision: _expectedRevisionOf(body),
        );
        return _json(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await api.deleteProject(id);
        return _json(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 2) {
      final id = rest.first;
      if (rest[1] == 'chats' && request.method == 'GET') {
        final chats = await api.watchProjectChats(id).first;
        return _json(request.response, HttpStatus.ok, {
          'chats': [
            for (final chat in chats)
              _chatJson(
                chat,
                running: _backend.runningChatIds.contains(chat.id),
                waiting: _backend.waitingChatIds.contains(chat.id),
              ),
          ],
        });
      }
      if (rest[1] == 'memory' && request.method == 'GET') {
        final memory = await api.watchMemory(id).first;
        return _json(request.response, HttpStatus.ok, {
          'memory': memory == null ? null : _memoryJson(memory),
        });
      }
      if (rest[1] == 'skills' && request.method == 'GET') {
        final skills = await api.watchSkills(id).first;
        return _json(request.response, HttpStatus.ok, {
          'skills': [for (final skill in skills) _skillJson(skill)],
        });
      }
      if (rest[1] == 'memory' && request.method == 'POST') {
        final body = await _body(request);
        final instruction = '${body['instruction'] ?? ''}'.trim();
        if (instruction.isEmpty) {
          throw const AgentApiException(
            HttpStatus.badRequest,
            'invalid_memory_instruction',
            'memory instruction is empty',
          );
        }
        await api.reviseMemory(id, instruction);
        final memory = await api.watchMemory(id).first;
        return _json(request.response, HttpStatus.ok, {
          'memory': memory == null ? null : _memoryJson(memory),
        });
      }
      if (rest[1] == 'trust' && request.method == 'POST') {
        await api.trustWorkspace(id);
        return _json(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 3 && rest[1] == 'skills' && request.method == 'PUT') {
      final body = await _body(request);
      await api.setSkillTrusted(
        rest.first,
        rest[2],
        trusted: body['trusted'] != false,
      );
      return _json(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown project endpoint',
    );
  }

  Future<void> _policyProfiles(HttpRequest request) async {
    final profiles = await _requireProjectsApi().watchPolicyProfiles().first;
    _json(request.response, HttpStatus.ok, {
      'profiles': [for (final profile in profiles) _policyJson(profile)],
    });
  }

  Future<void> _savePolicyProfile(HttpRequest request, String id) async {
    final body = await _body(request);
    await _requireProjectsApi().savePolicyProfile(_policyFromJson(id, body));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _mcp(HttpRequest request) async {
    final snapshot = await _requireMcpApi().mcpSnapshot();
    _json(request.response, HttpStatus.ok, {
      'servers': [
        for (final server in snapshot.servers) mcpServerToJson(server),
      ],
      'states': {
        for (final entry in snapshot.states.entries)
          entry.key: mcpStateToJson(entry.value),
      },
      'configError': snapshot.configError,
    });
  }

  Future<void> _saveMcpServer(HttpRequest request, String id) async {
    final body = await _body(request);
    await _requireMcpApi().save(
      mcpServerFromJson(id, body),
      expectedRevision: _expectedRevisionOf(body),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _deleteMcpServer(HttpRequest request, String id) async {
    final api = _requireMcpApi();
    await api.delete(await _mcpServer(api, id));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _restartMcpServer(HttpRequest request, String id) async {
    final api = _requireMcpApi();
    await api.restart(await _mcpServer(api, id));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _refreshMcpTools(HttpRequest request, String id) async {
    final api = _requireMcpApi();
    await api.refreshTools(await _mcpServer(api, id));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _mcpReady(HttpRequest request) async {
    await _requireMcpApi().ensureReady();
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _mcpImport(HttpRequest request) async {
    final body = await _body(request);
    final text = body['text'];
    final api = _requireMcpApi();
    final result = text is String
        ? await api.importConfigText(
            text,
            sourcePath: body['sourcePath'] as String?,
          )
        : await api.importConfig();
    _json(request.response, HttpStatus.ok, mcpImportToJson(result));
  }

  Future<void> _mcpExport(HttpRequest request) async {
    final text = await _requireMcpApi().exportConfig();
    _json(request.response, HttpStatus.ok, {'text': text});
  }

  Future<McpServerConfig> _mcpServer(McpApi api, String id) async {
    final snapshot = await api.mcpSnapshot();
    for (final server in snapshot.servers) {
      if (server.id == id) return server;
    }
    throw AgentApiException(
      HttpStatus.notFound,
      'mcp_server_not_found',
      'MCP server $id not found',
    );
  }

  McpApi _requireMcpApi() {
    final api = mcpApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'MCP API is not available',
      );
    }
    return api;
  }

  Future<void> _plugins(HttpRequest request) async {
    final snapshot = await _requirePluginApi().pluginSnapshot();
    _json(request.response, HttpStatus.ok, pluginSnapshotToJson(snapshot));
  }

  Future<void> _pluginMissing(HttpRequest request, String id) async {
    final ids = await _requirePluginApi().missingDependencies(id);
    _json(request.response, HttpStatus.ok, {'ids': ids.toList()..sort()});
  }

  Future<void> _pluginDependents(HttpRequest request, String id) async {
    final ids = await _requirePluginApi().dependents(id);
    _json(request.response, HttpStatus.ok, {'ids': ids.toList()..sort()});
  }

  Future<void> _setPluginsEnabled(HttpRequest request) async {
    final body = await _body(request);
    final rawIds = body['ids'];
    final enabled = body['enabled'];
    if (rawIds is! List || enabled is! bool) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_plugins',
        'ids must be a list and enabled must be a boolean',
      );
    }
    await _requirePluginApi().setEnabled(
      {
        for (final id in rawIds)
          if (id is String) id,
      },
      enabled: enabled,
      expectedRevision: _revisionOf(body),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _pluginSettings(HttpRequest request, String id) async {
    final value = await _requirePluginApi().settingsFor(id).read();
    _json(request.response, HttpStatus.ok, value);
  }

  Future<void> _savePluginSettings(HttpRequest request, String id) async {
    final body = await _body(request);
    final raw = body['value'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_settings',
        'value must be an object',
      );
    }
    await _requirePluginApi()
        .settingsFor(id)
        .save(Map<String, Object?>.from(raw));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _pluginSecretExists(
    HttpRequest request,
    String id,
    String name,
  ) async {
    final exists = await _requirePluginApi().settingsFor(id).hasSecret(name);
    _json(request.response, HttpStatus.ok, {'exists': exists});
  }

  Future<void> _savePluginSecret(
    HttpRequest request,
    String id,
    String name,
  ) async {
    final body = await _body(request);
    final value = body['value'];
    if (value != null && value is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_secret',
        'value must be a string or null',
      );
    }
    await _requirePluginApi()
        .settingsFor(id)
        .writeSecret(name, value as String?);
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _refreshPlugins(HttpRequest request) async {
    await _requirePluginApi().refresh();
    _json(request.response, HttpStatus.noContent, {});
  }

  PluginApi _requirePluginApi() {
    final api = pluginApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'plugin API is not available',
      );
    }
    return api;
  }

  Future<void> _securityAudit(HttpRequest request) async {
    final report = await _requireSecurityAuditApi().run(
      mode: SecurityRunMode.headless,
    );
    _json(request.response, HttpStatus.ok, securityReportToJson(report));
  }

  SecurityAuditApi _requireSecurityAuditApi() {
    final api = securityAuditApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'security audit API is not available',
      );
    }
    return api;
  }

  Future<void> _pushSettings(HttpRequest request) async {
    final settings = await _requirePushApi().pushSettings();
    _json(request.response, HttpStatus.ok, {
      'enabled': settings.enabled,
      'relayUrl': settings.relayUrl,
      'hasToken': settings.hasToken,
      'revision': settings.revision,
    });
  }

  Future<void> _savePushSettings(HttpRequest request) async {
    final body = await _body(request);
    await _requirePushApi().savePush(
      PushSettings(
        enabled: body['enabled'] == true,
        relayUrl: body['relayUrl'] is String ? body['relayUrl'] as String : '',
      ),
      token: body['token'] as String?,
      clearToken: body['clearToken'] == true,
      expectedRevision: _revisionOf(body),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _testPush(HttpRequest request) async {
    await _requirePushApi().testPush();
    _json(request.response, HttpStatus.noContent, {});
  }

  PushApi _requirePushApi() {
    final api = pushApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'push API is not available',
      );
    }
    return api;
  }

  Future<void> _hosts(HttpRequest request) async {
    final hosts = await (_hostsApi?.hosts() ?? _backend.hosts());
    _json(request.response, HttpStatus.ok, {
      'hosts': [for (final host in hosts) _hostJson(host)],
    });
  }

  HostsApi _requireHostsApi() {
    final hosts = _hostsApi;
    if (hosts == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'hosts API is not available',
      );
    }
    return hosts;
  }

  Future<void> _saveHost(HttpRequest request, String id) async {
    final body = await _body(request);
    final api = _requireHostsApi();
    final host = _hostFromJson(id, body);
    final existing = (await api.hosts())
        .where((item) => item.id == id)
        .firstOrNull;
    final environment = _stringMap(body['environment']);
    await api.saveHost(
      // Без environment сохраняем прежние переменные: редактирование хоста
      // не должно их стирать.
      existing == null || environment != null
          ? host
          : host.copyWith(environment: existing.environment),
      secret: body['secret'] as String?,
      privateKeyPem: body['privateKeyPem'] as String?,
      environment: environment,
      expectedRevision: _expectedRevisionOf(body),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _testHost(HttpRequest request, String id) async {
    final body = await _body(request);
    await _requireHostsApi().testHost(_hostFromJson(id, body));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _chats(HttpRequest request) async {
    final chats = await _backend.chats();
    _json(request.response, HttpStatus.ok, {
      'chats': [
        for (final chat in chats)
          _chatJson(
            chat,
            running: _backend.runningChatIds.contains(chat.id),
            waiting: _backend.waitingChatIds.contains(chat.id),
          ),
      ],
    });
  }

  Future<void> _createChat(HttpRequest request) async {
    // Следящий экран не создаёт новый чат: follow — это наблюдение, а не
    // второй пульт. Проверка нужна здесь, потому что у создания ещё нет id,
    // который получает `_requireChatOwner` на изменяющих маршрутах.
    _requireNotFollowing(_requestSession(request));
    final body = await _body(request);
    final chat = await _backend.createChat(_string(body, 'hostId'));
    _json(
      request.response,
      HttpStatus.created,
      _chatJson(
        chat,
        running: _backend.runningChatIds.contains(chat.id),
        waiting: _backend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> _saveChat(HttpRequest request, String id) async {
    final body = await _body(request);
    await _backend.saveChat(_chatFromJson(id, body));
    _scheduleChatChanged(id);
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _renameChat(HttpRequest request, String id) async {
    final body = await _body(request);
    final policy = body['policyMode'] is String
        ? PolicyMode.values.asNameMap()[body['policyMode'] as String]
        : null;
    if (body['policyMode'] != null && policy == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_policy',
        'unknown policy mode',
      );
    }
    final reasoning = body['reasoning'] is String
        ? ReasoningPreference.parse(body['reasoning'] as String?)
        : null;
    final chatApi = _chatApi;
    if (chatApi != null) {
      await chatApi.chatStore.updateChat(
        id,
        title: body['title'] is String ? body['title'] as String : null,
        model: body['model'] is String ? body['model'] as String : null,
        reasoning: reasoning,
        policyMode: policy,
        workspace: body['workspace'] is String
            ? body['workspace'] as String
            : null,
        workspaceSpecified: body['workspaceSpecified'] == true,
        expectedRevision: _revisionOf(body),
      );
    } else {
      // Тестовый backend без ChatApi: сохраняем прежний путь обновления.
      await _backend.updateChat(
        id,
        title: body['title'] is String ? body['title'] as String : null,
        model: body['model'] is String ? body['model'] as String : null,
        reasoning: reasoning,
        policyMode: policy,
        workspace: body['workspace'] is String
            ? body['workspace'] as String
            : null,
        workspaceSpecified: body['workspaceSpecified'] == true,
      );
    }
    _scheduleChatChanged(id);
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Сколько отложенных задач чата ещё не сработало. Клиент спрашивает это
  /// перед форком, чтобы не показывать вопрос впустую.
  Future<void> _scheduledTaskCount(HttpRequest request, String chatId) async {
    final count = await _backend.pendingScheduledTasks(
      chatId,
      untilMessageId: request.uri.queryParameters['untilMessageId'],
    );
    _json(request.response, HttpStatus.ok, {'count': count});
  }

  Future<void> _forkChat(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final chat = await _backend.forkChat(
      chatId,
      title: body['title'] is String ? body['title'] as String : null,
      untilMessageId: body['untilMessageId'] is String
          ? body['untilMessageId'] as String
          : null,
      copyPendingTasks: body['copyPendingTasks'] == true,
    );
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    _json(
      request.response,
      HttpStatus.created,
      _chatJson(
        chat,
        running: _backend.runningChatIds.contains(chat.id),
        waiting: _backend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  /// Бэкенд, умеющий боковые ветки. Старый или тестовый адаптер их не
  /// поддерживает: маршрут отвечает 501, а экран просто не показывает действие.
  SideChatsApi _requireSideChatsApi() {
    final Object backend = _backend;
    if (backend is SideChatsApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'side chats are not available',
    );
  }

  /// Сообщает ли текущий бэкенд о поддержке боковых веток.
  ///
  /// Ответ уходит в рукопожатие и снимки присутствия. Проверка через [Object]
  /// нужна по той же причине, что и в [_requireSideChatsApi]: интерфейсы не
  /// связаны иерархией, и анализатор иначе считает проверку невозможной.
  bool get _supportsSideChats {
    final Object backend = _backend;
    return backend is SideChatsApi;
  }

  /// Сообщает ли бэкенд о переносе чата на другой Host.
  ///
  /// Возможность зависит от адаптера, а не от версии сервера: узкий тестовый
  /// backend без сервиса переноса не должен обещать действие, которое ответит
  /// `501`.
  bool get _supportsHostHandoff {
    final Object backend = _backend;
    return backend is HostHandoffApi;
  }

  /// Умеет ли бэкенд отдавать живой PTY и принимать lease.
  bool get _supportsRunControl => _terminalApi != null;

  /// Умеет ли бэкенд вести короткий журнал undo.
  ///
  /// Проверка через [Object], как и у остальных необязательных интерфейсов:
  /// тестовый адаптер без журнала не должен обещать кнопку, которая ответит
  /// `501`. Узкая сборка `LocalChatApi` без журнала тоже не объявляет undo.
  bool get _supportsUndo {
    final Object backend = _backend;
    return backend is UndoApi && backend.supportsUndo;
  }

  Future<void> _sideChats(HttpRequest request, String chatId) async {
    final chats = await _requireSideChatsApi().sideChats(chatId);
    _json(request.response, HttpStatus.ok, {
      'chats': [
        for (final chat in chats)
          _chatJson(
            chat,
            running: _backend.runningChatIds.contains(chat.id),
            waiting: _backend.waitingChatIds.contains(chat.id),
          ),
      ],
    });
  }

  Future<void> _createSideChat(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final messageId = _string(body, 'messageId');
    final chat = await _requireSideChatsApi().createSideChat(
      chatId,
      messageId: messageId,
      title: body['title'] is String ? body['title'] as String : null,
    );
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId or message $messageId not found',
      );
    }
    _scheduleChatChanged(chat.id);
    _json(
      request.response,
      HttpStatus.created,
      _chatJson(
        chat,
        running: _backend.runningChatIds.contains(chat.id),
        waiting: _backend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> _chat(HttpRequest request, String id) async {
    final chat = await _backend.chat(id);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $id not found',
      );
    }
    final messages = await _backend.messages(id);
    final runs = await _backend.runs(id);
    final approvals = await _backend.pendingApprovals(id);
    final questions = await _backend.pendingQuestions(id);
    final edits = await _backend.pendingEditFileChanges(id);
    final capabilities = _requestCapabilities(request);
    final session = _requestSession(request);
    final approvalPolicy = _approvalPolicyFor(session);
    final chatJson = _chatJson(
      chat,
      running: _backend.runningChatIds.contains(chat.id),
      waiting: _backend.waitingChatIds.contains(chat.id),
    );
    // Полное состояние CRDT отдаётся только открытому чату: в списке оно
    // раздувало бы ответ на каждый элемент.
    Map<String, Object?>? crdtJson;
    final dynamic store = _chatApi?.chatStore;
    if (store is DraftCrdtPersistence) {
      final snapshot = await store.loadDraftCrdt(id);
      crdtJson = snapshot.state.toJson();
      chatJson['draftCrdtRevision'] = snapshot.revision;
      // Черновик и состояние читаются в одной транзакции снимка. Если бы мы
      // оставили `chat.draft` из более раннего чтения, параллельное слияние
      // на другом устройстве дало бы клиенту старый текст или вложения рядом
      // с новой ревизией: он счёл бы состояние чужим или молча перезаписал
      // чужую версию.
      chatJson['draftRevision'] = snapshot.draftRevision;
      chatJson['draft'] = _draftJson(snapshot.draft);
    }
    _json(request.response, HttpStatus.ok, {
      'chat': chatJson,
      'draftCrdt': ?crdtJson,
      'messages': [for (final message in messages) _messageJson(message)],
      'runs': [
        for (final run in runs)
          _runJson(run, claim: _runClaimJsonFor(run, session)),
      ],
      'approvals': [
        for (final approval in approvals)
          _approvalJson(
            approval,
            capabilities: capabilities,
            approvalPolicy: approvalPolicy,
            currentSessionId: session?.id,
          ),
      ],
      'questions': [
        for (final question in questions)
          _questionJson(question, currentSessionId: session?.id),
      ],
      'editFileChanges': [for (final edit in edits) _editJson(edit)],
    });
  }

  ChatApi _requireChatApi() {
    final chat = _chatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'chat API is not available',
      );
    }
    return chat;
  }

  AgentSettingsApi _requireSettingsApi() {
    final settings = settingsApi;
    if (settings == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'settings API is not available',
      );
    }
    return settings;
  }

  DataApi _requireDataApi() {
    final data = dataApi;
    if (data == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'data API is not available',
      );
    }
    return data;
  }

  Future<void> _dataUsage(HttpRequest request) async {
    final usage = await _requireDataApi().usage();
    _json(request.response, HttpStatus.ok, usage.toJson());
  }

  Future<void> _clearHistory(HttpRequest request) async {
    final body = await _body(request);
    final raw = body['olderThanDays'];
    final int? olderThanDays;
    if (raw == null) {
      olderThanDays = null;
    } else if (raw is num && raw.isFinite && raw >= 1 && raw % 1 == 0) {
      olderThanDays = raw.toInt();
    } else {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_request',
        'olderThanDays must be a positive number',
      );
    }
    final result = await _requireDataApi().clearHistory(
      olderThanDays: olderThanDays,
    );
    // Очистка удаляет чаты каскадом, а не через DELETE /chats/{id}. Без
    // отдельного события открытые экраны этих чатов остались бы в других окнах.
    for (final chatId in result.deletedChatIds) {
      _emitChatDeleted(chatId);
      for (final window in _companionUploads.cleanupChat(chatId)) {
        _emitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'chat_deleted',
          },
        );
      }
      for (final grant in _guestHandoffs.cleanupChat(chatId)) {
        _emitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {
            'grantId': grant.id,
            'chatId': grant.chatId,
            'reason': 'chat_deleted',
          },
        );
      }
    }
    _json(request.response, HttpStatus.ok, result.toJson());
  }

  Future<void> _resetSettings(HttpRequest request) async {
    await _requireDataApi().resetSettings();
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _settings(HttpRequest request) async {
    final snapshot = await _requireSettingsApi().load();
    _json(request.response, HttpStatus.ok, {
      'defaultModel': snapshot.defaultModel,
      'titleModel': snapshot.titleModel,
      'memoryModel': snapshot.memoryModel,
      'dictationModel': snapshot.dictationModel,
      'subagentModel': snapshot.subagentModel,
      'fallbackModel': snapshot.fallbackModel,
      'defaultReasoning': snapshot.defaultReasoning.name,
      'memoryReasoning': snapshot.memoryReasoning.name,
      'dictationReasoning': snapshot.dictationReasoning.name,
      'subagentReasoning': snapshot.subagentReasoning.name,
      'fallbackReasoning': snapshot.fallbackReasoning.name,
      'defaultPolicy': snapshot.defaultPolicy,
      'denylist': snapshot.denylist,
      'securityProfile': snapshot.securityProfile.encode(),
      'limits': snapshot.limits.toMap(),
      'pinnedModels': snapshot.pinnedModels,
      'steps': _stepsJson(snapshot.stepsDisplay),
      'catalog': _catalogJson(snapshot.catalog),
    });
  }

  Future<void> _saveSetting(HttpRequest request, String key) async {
    final body = await _body(request);
    final value = body['value'];
    if (value != null && value is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_value',
        'value must be a string or null',
      );
    }
    await _requireSettingsApi().writeSetting(
      key,
      value as String?,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Записывает несколько ключей как одно действие.
  ///
  /// Нужно выбору модели: её id и режим рассуждения — одна настройка для
  /// пользователя, и отмена половины выглядела бы поломкой.
  Future<void> _writeSettings(HttpRequest request) async {
    final body = await _body(request);
    final raw = body['values'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'values_required',
        'values must be an object',
      );
    }
    final values = <String, String?>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value != null && value is! String) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_value',
          'values must contain only strings or null',
        );
      }
      values['${entry.key}'] = value as String?;
    }
    if (values.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'values_required',
        'values must not be empty',
      );
    }
    await _requireSettingsApi().writeSettings(
      values,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _providerStatuses(HttpRequest request) async {
    final statuses = await _requireSettingsApi().providerStatuses();
    _json(request.response, HttpStatus.ok, {
      'providers': [for (final status in statuses) _providerStatusJson(status)],
    });
  }

  Future<void> _providerStatus(HttpRequest request, String providerId) async {
    final statuses = await _requireSettingsApi().providerStatuses();
    for (final status in statuses) {
      if (status.id == providerId) {
        return _json(
          request.response,
          HttpStatus.ok,
          _providerStatusJson(status),
        );
      }
    }
    throw AgentApiException(
      HttpStatus.notFound,
      'provider_not_found',
      'AI provider $providerId is not registered',
    );
  }

  Future<void> _saveProvider(HttpRequest request, String providerId) async {
    await _ensureProvider(providerId);
    final body = await _body(request);
    if (!body.containsKey('enabled') && !body.containsKey('baseUrl')) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_provider_settings',
        'enabled or baseUrl is required',
      );
    }
    final api = _requireSettingsApi();
    if (body.containsKey('enabled')) {
      await api.setProviderEnabled(providerId, body['enabled'] == true);
    }
    if (body.containsKey('baseUrl')) {
      final value = body['baseUrl'];
      await api.saveProviderBaseUrl(providerId, value is String ? value : null);
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _saveProviderApiKey(
    HttpRequest request,
    String providerId,
  ) async {
    await _ensureProvider(providerId);
    final body = await _body(request);
    try {
      final status = await _requireSettingsApi().saveProviderApiKey(
        providerId,
        _string(body, 'key'),
      );
      _json(request.response, HttpStatus.ok, _providerStatusJson(status));
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(HttpStatus.badRequest, 'api_key_rejected', '$error'),
        stackTrace,
      );
    }
  }

  Future<void> _checkProvider(HttpRequest request, String providerId) async {
    await _ensureProvider(providerId);
    final status = await _requireSettingsApi().checkProvider(providerId);
    _json(request.response, HttpStatus.ok, _providerStatusJson(status));
  }

  /// Проверяет, что провайдер зарегистрирован. Иначе 404, а не 500
  /// из недр локального адаптера.
  Future<void> _ensureProvider(String providerId) async {
    final statuses = await _requireSettingsApi().providerStatuses();
    if (statuses.any((status) => status.id == providerId)) return;
    throw AgentApiException(
      HttpStatus.notFound,
      'provider_not_found',
      'AI provider $providerId is not registered',
    );
  }

  Future<void> _refreshModels(HttpRequest request) async {
    await _requireSettingsApi().refreshModels();
    _json(request.response, HttpStatus.accepted, {});
  }

  Future<void> _saveSteps(HttpRequest request) async {
    final body = await _body(request);
    await _requireSettingsApi().saveStepsDisplay(
      StepsDisplay(
        group: body['group'] != false,
        expandWhileActive: body['expandWhileActive'] != false,
        thoughts: ThoughtsVisibility.values.byName(
          '${body['thoughts'] ?? 'all'}',
        ),
        tools: ToolsVisibility.values.byName('${body['tools'] ?? 'all'}'),
      ),
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _saveLimits(HttpRequest request) async {
    final body = await _body(request);
    final raw = body['limits'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_limits',
        'limits must be an object',
      );
    }
    await _requireSettingsApi().saveLimits(
      AppLimits.fromJson(jsonEncode(Map<String, dynamic>.from(raw))),
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _saveDenylist(HttpRequest request) async {
    final body = await _body(request);
    final raw = body['denylist'];
    if (raw is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_denylist',
        'denylist must be a list',
      );
    }
    await _requireSettingsApi().saveDenylist([
      for (final item in raw)
        if (item is String) item,
    ], origin: _actionOrigin(request));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _saveSecurityProfile(HttpRequest request) async {
    final body = await _body(request);
    await _requireSettingsApi().saveSecurityProfile(
      SecurityProfile.decode('${body['profile'] ?? '{}'}'),
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _savePinned(HttpRequest request) async {
    final body = await _body(request);
    final pinned = body['pinnedModels'];
    if (pinned is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_pinned',
        'pinnedModels must be a list',
      );
    }
    await _requireSettingsApi().savePinnedModels([
      for (final id in pinned)
        if (id is String) id,
    ], origin: _actionOrigin(request));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _chatUsage(HttpRequest request, String chatId) async {
    final settings = _requireChatApi().settings;
    final usage = await settings.readDailyUsage(chatId);
    final budget = await settings.readDailyBudget(chatId);
    final compaction = await settings.readCompactionInfo(chatId);
    _json(request.response, HttpStatus.ok, {
      'usage': {
        'promptTokens': usage.promptTokens,
        'completionTokens': usage.completionTokens,
        'costUsd': usage.costUsd,
        'requests': usage.requests,
      },
      'budget': budget,
      'compaction': compaction == null
          ? null
          : {
              'at': compaction.at.toUtc().toIso8601String(),
              'reason': compaction.reason,
              'cutoffSeq': compaction.cutoffSeq,
              'summaryChars': compaction.summaryChars,
            },
    });
  }

  Future<void> _saveBudget(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final value = body['budget'];
    await _requireChatApi().settings.saveDailyBudget(
      chatId,
      value is num ? value.toDouble() : null,
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _project(HttpRequest request, String chatId) async {
    final project = await _requireChatApi().projectStore.forChat(chatId);
    _json(request.response, HttpStatus.ok, {
      'project': project == null ? null : _projectJson(project),
    });
  }

  Future<void> _trustHost(HttpRequest request, String hostId) async {
    final body = await _body(request);
    final workspace = _string(body, 'workspace');
    await _requireChatApi().settings.setTrusted(
      hostId,
      workspace,
      trusted: body['trusted'] != false,
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _models(HttpRequest request) async {
    final state = (await _requireSettingsApi().load()).catalog;
    _json(request.response, HttpStatus.ok, _catalogJson(state));
  }

  Future<void> _modelRuntime(HttpRequest request) {
    final runtime = _requireSettingsApi().modelRuntime;
    _json(request.response, HttpStatus.ok, runtime.runtime.toJson());
    return Future<void>.value();
  }

  Future<void> _modelRuntimeAction(HttpRequest request, String action) async {
    final body = await _body(request);
    final model = _string(body, 'model');
    final runtime = _requireSettingsApi().modelRuntime;
    try {
      if (action == 'load') {
        await runtime.loadModel(model);
      } else {
        await runtime.unloadModel(model);
      }
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.badRequest,
          'model_runtime_failed',
          '$error',
        ),
        stackTrace,
      );
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _modelFiles(HttpRequest request) {
    final models = _requireSettingsApi().localModels;
    _json(request.response, HttpStatus.ok, models.state.toJson());
    return Future<void>.value();
  }

  Future<void> _installModelFile(HttpRequest request) async {
    final body = await _body(request);
    final source = _string(body, 'source');
    try {
      final id = await _requireSettingsApi().localModels.startInstall(
        source,
        name: _optionalString(body, 'name'),
        sha256: _optionalString(body, 'sha256'),
      );
      _json(request.response, HttpStatus.ok, {'id': id});
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
  }

  Future<void> _importModelFile(HttpRequest request) async {
    final body = await _body(request);
    final path = _string(body, 'path');
    try {
      final id = await _requireSettingsApi().localModels.importPath(
        path,
        name: _optionalString(body, 'name'),
      );
      _json(request.response, HttpStatus.ok, {'id': id});
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
  }

  Future<void> _cancelModelFile(HttpRequest request) async {
    final body = await _body(request);
    await _requireSettingsApi().localModels.cancelInstall(_string(body, 'id'));
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _clearModelFiles(HttpRequest request) async {
    try {
      await _requireSettingsApi().localModels.clearCache();
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _saveModelAutoUnload(HttpRequest request) async {
    final body = await _body(request);
    final minutes = body['minutes'];
    if (minutes is! int || minutes < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_minutes',
        'minutes must be a non-negative integer',
      );
    }
    await _requireSettingsApi().localModels.saveAutoUnload(minutes);
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _updateModelFile(HttpRequest request, String id) async {
    final body = await _body(request);
    final settings = LocalModelSettings.fromJson(body['settings']);
    try {
      await _requireSettingsApi().localModels.updateSettings(id, settings);
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _deleteModelFile(HttpRequest request, String id) async {
    try {
      await _requireSettingsApi().localModels.delete(id);
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Ошибка среды выполнения → 400 с текстом причины.
  static AgentApiException _localModelsFailure(Object error) =>
      AgentApiException(
        HttpStatus.badRequest,
        'local_models_failed',
        error is AppFailure ? error.message : '$error',
      );

  Future<void> _rememberModels(HttpRequest request) async {
    final body = await _body(request);
    final ids = body['ids'];
    if (ids is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_ids',
        'ids must be a list',
      );
    }
    await _requireSettingsApi().rememberModels([
      for (final id in ids)
        if (id is String) id,
    ]);
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Отдаёт CRDT-состояние текста черновика.
  Future<void> _loadDraftCrdt(HttpRequest request, String chatId) async {
    final store = _requireDraftCrdt();
    final snapshot = await store.loadDraftCrdt(chatId);
    _json(request.response, HttpStatus.ok, {
      'revision': snapshot.revision,
      'draftRevision': snapshot.draftRevision,
      'state': snapshot.state.toJson(),
      'draft': _draftJson(snapshot.draft),
    });
  }

  /// Сливает состояние клиента с серверным.
  ///
  /// Конфликта здесь нет по построению: операция коммутативна и
  /// идемпотентна. `409` возможен только от вложений и метаданных, которые
  /// идут отдельным маршрутом.
  Future<void> _saveDraftCrdt(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final raw = body['state'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_draft_state',
        'state must be an object',
      );
    }
    final store = _requireDraftCrdt();
    final result = await store.mergeDraftCrdt(
      chatId,
      DraftCrdtState.fromJson(raw),
    );
    if (result.stateChanged) _emitDraftCrdt(chatId, result);
    // Старые клиенты и список чатов узнают об изменении текста по привычному
    // событию и ревизии. Состояние могло не измениться, а сохранённый текст —
    // разойтись с ним; тогда событие всё равно нужно.
    if (result.textChanged) _publishDraft(chatId, result.draftRevision);
    _json(request.response, HttpStatus.ok, {
      'revision': result.revision,
      'draftRevision': result.draftRevision,
      'text': result.text,
      'state': result.state.toJson(),
      'stateChanged': result.stateChanged,
      'textChanged': result.textChanged,
      // Подтверждение нужно клиенту, чтобы отличить «слили и сжали историю» от
      // «отклонили устаревшую эпоху»: по одной эпохе в ответе это не видно.
      'accepted': result.accepted,
    });
  }

  /// Публикует позицию каретки этого окна.
  ///
  /// Номер offset не проверяется по тексту: состояние могло измениться между
  /// кадром и запросом. Клиент сам подрезает курсор к длине текста.
  Future<void> _saveDraftPresence(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final raw = body['offset'];
    if (raw is! num || !raw.isFinite || raw < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_cursor_offset',
        'offset must be a non-negative number',
      );
    }
    // Существование чата проверяем только на первом курсоре окна: дальше
    // хватит записи в реестре, и каждый сдвиг каретки не читает базу.
    if (!_draftPresence.containsChat(chatId) &&
        await _backend.chat(chatId) == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final selection = body['selectionEnd'];
    final session = _requestSession(request);
    final sessionId = session?.id ?? _clientName(request);
    final now = DateTime.now().toUtc();
    final updated = _draftPresence.update(
      chatId: chatId,
      sessionId: sessionId,
      deviceName: session == null
          ? _clientName(request)
          : _deviceNameFor(session),
      offset: raw.toInt(),
      selectionEnd: selection is num && selection.isFinite
          ? selection.toInt()
          : null,
      now: now,
    );
    if (!_stateEvents.isClosed) {
      if (updated.isNew) {
        for (final entry in _draftPresence.of(chatId, now)) {
          _stateEvents.add(_DraftPresenceChanged(entry));
        }
      } else {
        _stateEvents.add(_DraftPresenceChanged(updated.entry));
      }
    }
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Убирает курсор окна, например при уходе из чата.
  Future<void> _deleteDraftPresence(HttpRequest request, String chatId) {
    final sessionId = _requestSession(request)?.id ?? _clientName(request);
    final removed = _draftPresence.remove(chatId: chatId, sessionId: sessionId);
    if (removed != null && !_stateEvents.isClosed) {
      _stateEvents.add(
        _DraftPresenceLeft(chatId: chatId, sessionId: sessionId),
      );
    }
    _json(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Хранилище с CRDT-черновиком. Старый backend отвечает `501`, а клиент
  /// остаётся на ревизиях и баннере конфликта.
  DraftCrdtPersistence _requireDraftCrdt() {
    final dynamic store = _requireChatApi().chatStore;
    if (store is DraftCrdtPersistence) return store;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'draft collaboration is not available',
    );
  }

  void _emitDraftCrdt(String chatId, DraftCrdtMergeResult result) {
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _DraftCrdtChanged(
        chatId: chatId,
        revision: result.revision,
        draftRevision: result.draftRevision,
        state: result.state,
      ),
    );
  }

  Future<void> _saveDraft(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final revision = await _requireChatApi().chatStore.saveDraft(
      chatId,
      ChatDraft(
        text: body['text'] is String ? body['text'] as String : '',
        attachments: _attachments(body['attachments']),
        mentions: _mentions(body['mentions']),
      ),
      expectedRevision: _revisionOf(body),
    );
    _publishDraft(chatId, revision);
    unawaited(_publishCurrentCrdt(chatId, draftRevision: revision));
    _json(request.response, HttpStatus.ok, {'revision': revision});
  }

  Future<void> _saveMessageEdits(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final raw = body['edits'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_edits',
        'edits must be an object',
      );
    }
    final edits = <String, ChatDraft>{
      for (final entry in raw.entries)
        '${entry.key}': ChatDraft(
          text: entry.value is Map && entry.value['text'] is String
              ? entry.value['text'] as String
              : '',
          attachments: entry.value is Map
              ? _attachments(entry.value['attachments'])
              : const [],
          mentions: entry.value is Map
              ? _mentions(entry.value['mentions'])
              : const [],
        ),
    };
    final revision = await _requireChatApi().chatStore.saveMessageEdits(
      chatId,
      edits,
      expectedRevision: _revisionOf(body),
    );
    _publishDraft(chatId, revision);
    _json(request.response, HttpStatus.ok, {'revision': revision});
  }

  /// Двигает общий курсор прочтения чата.
  ///
  /// `seq` — последнее сообщение, которое устройство действительно видело.
  /// Сервер сам ограничивает его последним записанным сообщением и не
  /// двигает курсор назад. `chatReadChanged` нужен остальным окнам: список
  /// чатов уменьшает unread, а позиция прокрутки у каждого устройства своя.
  Future<void> _markChatRead(HttpRequest request, String chatId) async {
    // Курсор прочтения общий на чат, а не на экран. Следящий экран показывает
    // чужое внимание и не должен гасить непрочитанное у источника, поэтому
    // отметка прочтения для него запрещена — как и в клиенте.
    _requireNotFollowing(_requestSession(request));
    final body = await _body(request);
    final raw = body['seq'];
    if (raw is! num || !raw.isFinite) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_seq',
        'seq must be a number',
      );
    }
    final seq = raw.toInt();
    if (seq < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_seq',
        'seq must not be negative',
      );
    }
    final chat = await _backend.markChatRead(
      chatId,
      seq: seq,
      expectedRevision: _expectedRevisionOf(body),
    );
    _emitState(SharedResource.chats.area);
    if (!_stateEvents.isClosed) {
      _stateEvents.add(
        _ChatReadChanged(
          chatId,
          lastReadSeq: chat.lastReadSeq,
          lastMessageSeq: chat.lastMessageSeq,
          unreadCount: chat.unreadCount,
          readRevision: chat.readRevision,
        ),
      );
    }
    _json(
      request.response,
      HttpStatus.ok,
      _chatJson(
        chat,
        running: _backend.runningChatIds.contains(chat.id),
        waiting: _backend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  int? _revisionOf(Map<String, dynamic> body) {
    final raw = body['expectedRevision'] ?? body['revision'];
    return raw is num ? raw.toInt() : null;
  }

  /// Ревизия, на которой основана форма полного объекта (хост, проект,
  /// MCP-сервер). Отсутствие `expectedRevision` — старый клиент или служебная
  /// запись: проверка не выполняется, иначе такая запись не смогла бы
  /// сохранить уже существующий объект.
  int? _expectedRevisionOf(Map<String, dynamic> body) {
    final raw = body['expectedRevision'];
    return raw is num ? raw.toInt() : null;
  }

  void _publishDraft(String chatId, int revision) {
    if (!_stateEvents.isClosed) {
      _stateEvents.add(_DraftChanged(chatId, revision));
    }
  }

  /// Сообщает CRDT-подписчикам о тексте, сохранённом старым маршрутом.
  ///
  /// Так совместный набор продолжает работать, даже если один экран ещё
  /// присылает черновик полным снимком: сервер превратил его правку в
  /// обычные вставки, и остальным нужно увидеть общее состояние.
  Future<void> _publishCurrentCrdt(
    String chatId, {
    required int draftRevision,
  }) async {
    final store = _chatApi?.chatStore;
    if (store is! DraftCrdtPersistence) return;
    final DraftCrdtSnapshot snapshot;
    try {
      snapshot = await (store as DraftCrdtPersistence).loadDraftCrdt(chatId);
    } on Object catch (error, stack) {
      // Вызывается через unawaited после успешной записи: чат могли удалить
      // параллельно. Ошибка не должна всплывать как необработанная.
      AppLog.root.warning('cannot publish draft CRDT $chatId', error, stack);
      return;
    }
    if (_stateEvents.isClosed) return;
    _stateEvents.add(
      _DraftCrdtChanged(
        chatId: chatId,
        revision: snapshot.revision,
        draftRevision: draftRevision,
        state: snapshot.state,
      ),
    );
  }

  Future<void> _messages(HttpRequest request, String chatId) async {
    final messages = await _backend.messages(chatId);
    _json(request.response, HttpStatus.ok, {
      'messages': [for (final message in messages) _messageJson(message)],
    });
  }

  Future<void> _runs(HttpRequest request, String chatId) async {
    final runs = await _backend.runs(chatId);
    final session = _requestSession(request);
    _json(request.response, HttpStatus.ok, {
      'runs': [
        for (final run in runs)
          _runJson(run, claim: _runClaimJsonFor(run, session)),
      ],
    });
  }

  /// Терминал запуска, если агент вообще умеет его отдавать.
  RunTerminalApi? get _terminalApi {
    final Object backend = _backend;
    return backend is RunTerminalApi ? backend : null;
  }

  /// Снимок lease для запуска в ответе списка.
  ///
  /// Возвращает `null` для завершённых запусков без записи в реестре: не
  /// нужно обещать управление терминалом, которого уже нет.
  Map<String, Object?>? _runClaimJsonFor(ToolRun run, ClientSession? session) =>
      _runControlStateForRun(run, session)?.toJson();

  /// Снимок lease для запуска или `null`, если терминала нет и lease не было.
  RunControlState? _runControlStateForRun(
    ToolRun run, [
    ClientSession? session,
  ]) {
    final terminal = _terminalApi;
    if (terminal == null) return null;
    final live = terminal.terminalForRun(run.chatId, run.id) != null;
    if (!live && !run.isActive && !_runControls.has(run.id)) return null;
    final lease = _runControls.view(
      runId: run.id,
      chatId: run.chatId,
      kind: RunControlKind.terminal,
    );
    return _runControlState(lease, session, terminal: live);
  }

  /// Собирает состояние lease для конкретного соединения.
  ///
  /// Сырые id сессий остаются в реестре, наружу уходят только fingerprint и
  /// подпись устройства. Признаки «мой» считаются здесь, потому что одно
  /// событие получают все окна.
  RunControlState _runControlState(
    RunControlLease lease,
    ClientSession? session, {
    bool terminal = true,
  }) {
    final ownerSession = lease.ownerSessionId == null
        ? null
        : _clientSessions.byId(lease.ownerSessionId!);
    final ownerAcquiredAt = lease.ownerAcquiredAt;
    final owner = ownerSession == null || ownerAcquiredAt == null
        ? null
        : RunControlOwner(
            sessionFingerprint: ApiAccessLog.fingerprint(ownerSession.id),
            deviceKey: ClientSessionRegistry.deviceKeyOf(ownerSession),
            clientId: ownerSession.clientId,
            deviceName: _deviceNameFor(ownerSession),
            acquiredAt: ownerAcquiredAt,
          );
    final requests = <RunControlRequester>[];
    for (final entry in lease.requests.entries) {
      final requester = _clientSessions.byId(entry.key);
      if (requester == null) continue;
      requests.add(
        RunControlRequester(
          sessionFingerprint: ApiAccessLog.fingerprint(requester.id),
          deviceKey: ClientSessionRegistry.deviceKeyOf(requester),
          deviceName: _deviceNameFor(requester),
          requestedAt: entry.value,
        ),
      );
    }
    requests.sort((a, b) => a.requestedAt.compareTo(b.requestedAt));
    final currentId = session?.id;
    return RunControlState(
      runId: lease.runId,
      chatId: lease.chatId,
      kind: lease.kind,
      generation: lease.generation,
      owner: owner,
      requests: requests,
      ownedByCurrent: currentId != null && lease.ownerSessionId == currentId,
      requestedByCurrent:
          currentId != null && lease.requests.containsKey(currentId),
      terminal: terminal,
    );
  }

  /// Снимок текущего lease терминала.
  Future<void> _runClaim(HttpRequest request, String chatId, String runId) {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    _requireRunTerminal(chatId, runId);
    final lease = _runControls.view(
      runId: runId,
      chatId: chatId,
      kind: RunControlKind.terminal,
    );
    _json(request.response, HttpStatus.ok, {
      'claim': _runControlState(lease, session).toJson(),
    });
    return Future<void>.value();
  }

  /// Забирает терминал или просит управление у владельца.
  Future<void> _claimRunTerminal(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    _requireNotFollowing(session);
    _requireRunTerminal(chatId, runId);
    final body = await _body(request);
    final kind = body.containsKey('kind')
        ? RunControlKind.parse(body['kind'])
        : RunControlKind.terminal;
    if (kind != RunControlKind.terminal) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'unsupported run control kind',
      );
    }
    final expected = _optionalInt(body, 'expectedGeneration');
    final wantsTransfer = body['request'] == true;
    final result = _runControls.claim(
      runId: runId,
      chatId: chatId,
      kind: kind!,
      sessionId: session.id,
      expectedGeneration: expected,
      request: wantsTransfer,
    );
    _throwRunControlFailure(result);
    final lease = result.lease!;
    if (result.changed) {
      _emitRunClaimChanged(
        lease,
        reason: wantsTransfer && lease.ownerSessionId != session.id
            ? 'requested'
            : 'claimed',
      );
    }
    _json(request.response, HttpStatus.ok, {
      'claim': _runControlState(lease, session).toJson(),
    });
  }

  /// Освобождает терминал или снимает собственный запрос.
  Future<void> _releaseRunTerminal(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    _requireNotFollowing(session);
    _requireRunTerminal(chatId, runId);
    final body = await _body(request);
    final expected = _optionalInt(body, 'expectedGeneration');
    final handoff = body['handoffToRequester'] == true;
    final result = _runControls.release(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: expected,
      handoffToRequester: handoff,
    );
    _throwRunControlFailure(result);
    final lease = result.lease!;
    if (result.changed) {
      // Причина объясняет окнам, что произошло. Свободный ресурс — это
      // освобождение; занятый — либо передача ожидающему, либо, если передачу
      // не просили, снятие собственного запроса. Передачу просит только
      // владелец, а запрос снимает только ожидающий.
      _emitRunClaimChanged(
        lease,
        reason: lease.ownerSessionId == null
            ? 'released'
            : handoff
            ? 'handoff'
            : 'request_cancelled',
      );
    }
    _json(request.response, HttpStatus.ok, {
      'claim': _runControlState(lease, session).toJson(),
    });
  }

  /// Ввод в PTY. Сервер принимает его только от владельца lease.
  Future<void> _runTerminalInput(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    _requireNotFollowing(session);
    final terminal = _requireRunTerminal(chatId, runId);
    final body = await _body(request);
    final encoded = _string(body, 'data');
    Uint8List? decoded;
    try {
      decoded = base64Decode(encoded);
    } on FormatException {
      decoded = null;
    }
    if (decoded == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'field "data" must be base64',
      );
    }
    final bytes = decoded;
    if (bytes.length > _maxTerminalInputBytes) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'terminal input is too large',
      );
    }
    final result = _runControls.touch(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: _optionalInt(body, 'expectedGeneration'),
    );
    _throwRunControlFailure(result);
    terminal.write(bytes);
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Новый размер PTY. Тот же владелец, что и у ввода.
  Future<void> _runTerminalResize(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    _requireNotFollowing(session);
    final terminal = _requireRunTerminal(chatId, runId);
    final body = await _body(request);
    final columns = _optionalInt(body, 'columns')?.clamp(1, 1000);
    final rows = _optionalInt(body, 'rows')?.clamp(1, 1000);
    if (columns == null || rows == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected integer fields "columns" and "rows"',
      );
    }
    final result = _runControls.touch(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: _optionalInt(body, 'expectedGeneration'),
    );
    _throwRunControlFailure(result);
    terminal.resize(columns, rows);
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Поток вывода PTY. Читать может любой экран, ввод — только владелец.
  Future<void> _runTerminalStream(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = _requireRunSession(request);
    _requireRunTerminalCapability(request);
    final terminal = _requireRunTerminal(chatId, runId);
    final response = request.response
      ..bufferOutput = false
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    _clients.add(response);
    _clientSessions.attach(session.id, response);
    response.write(': connected\n\n');
    await response.flush();

    void writeTerminalEvent(String event, Map<String, Object?> data) {
      try {
        response.write(
          'event: $event\n'
          'data: ${jsonEncode({'runId': runId, ...data})}\n\n',
        );
      } on Object {
        // Клиент уже закрыл поток; отмену сделает `response.done`.
      }
    }

    StreamSubscription<Uint8List>? output;
    Timer? heartbeat;
    var pinging = false;
    Future<void> ping() async {
      if (pinging) return;
      pinging = true;
      try {
        response.write(': ping\n\n');
        await response.flush();
        _clientSessions.keepAlive(session.id);
      } on Object {
        // Ответ закрыт: окончательную очистку сделает `response.done`.
      } finally {
        pinging = false;
      }
    }

    /// Завершает поток одним `terminalClosed`.
    ///
    /// Ошибка и обычный конец приходят подряд (`cancelOnError` выключен),
    /// поэтому событие пишется только один раз, а ответ закрывается сразу:
    /// иначе клиент, ждавший ошибку, остался бы на пустом потоке с ping.
    var finished = false;
    Future<void> finish({int? exitCode, bool error = false}) async {
      if (finished) return;
      finished = true;
      writeTerminalEvent(
        'terminalClosed',
        error ? {'error': true} : {'exitCode': exitCode},
      );
      try {
        await response.close();
      } on Object {
        // Клиент уже закрыл соединение.
      }
    }

    try {
      output = terminal.attach().listen(
        (bytes) =>
            writeTerminalEvent('terminalOutput', {'data': base64Encode(bytes)}),
        onError: (Object _) => unawaited(finish(error: true)),
        onDone: () async {
          int? exitCode;
          try {
            exitCode = await terminal.exitCode.timeout(
              const Duration(seconds: 2),
            );
          } on Object {
            // Код выхода не обязателен: поток уже закрыт.
          }
          await finish(exitCode: exitCode);
        },
      );
      heartbeat = Timer.periodic(_eventHeartbeat, (_) => unawaited(ping()));
      try {
        await response.done;
      } on Object {
        // Клиент закрыл соединение.
      }
    } finally {
      heartbeat?.cancel();
      await output?.cancel();
      _clients.remove(response);
      _clientSessions.detach(session.id, response);
    }
  }

  /// Сессия, без которой нельзя определить владельца терминала.
  ClientSession _requireRunSession(HttpRequest request) {
    final session = _requestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'session_required',
        'run control requires a client session',
      );
    }
    return session;
  }

  /// Устройство без терминала не получает и поток PTY.
  void _requireRunTerminalCapability(HttpRequest request) {
    final capabilities = _requestCapabilities(request);
    if (capabilities != null && !capabilities.supportsTerminal) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'capability_not_supported',
        'this device does not support terminals',
      );
    }
  }

  HostTerminal _requireRunTerminal(String chatId, String runId) {
    final api = _terminalApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'run terminals are not available',
      );
    }
    final terminal = api.terminalForRun(chatId, runId);
    if (terminal == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'run_terminal_unavailable',
        'the run has no live terminal',
      );
    }
    return terminal;
  }

  void _throwRunControlFailure(RunControlResult result) {
    final failure = result.failure;
    if (failure == null) return;
    throw switch (failure) {
      RunControlFailure.stale => const AgentApiException(
        HttpStatus.conflict,
        'run_claim_conflict',
        'the run control generation is stale',
      ),
      RunControlFailure.owned => const AgentApiException(
        HttpStatus.conflict,
        'run_claimed',
        'the run is controlled by another screen',
      ),
      RunControlFailure.notOwner => const AgentApiException(
        HttpStatus.conflict,
        'run_not_owned',
        'the run is not controlled by this screen',
      ),
    };
  }

  static int? _optionalInt(Map<String, dynamic> body, String key) {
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

  ChatSessionApi _session(String chatId) {
    final chat = _chatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'session API is not available',
      );
    }
    return chat.session(chatId);
  }

  Future<void> _sessionInfo(HttpRequest request, String chatId) {
    final session = _session(chatId);
    _json(request.response, HttpStatus.ok, {
      'isRunning': session.isRunning,
      'queueRevision': session.queueRevision,
      'queue': [for (final item in session.queue) _queueJson(item)],
      'paused': session.turnSnapshot.paused,
      'pauseRequested': session.turnSnapshot.pauseRequested,
      'turnSnapshot': _turnSnapshotJson(session.turnSnapshot),
    });
    return Future<void>.value();
  }

  Future<void> _continueTurn(HttpRequest request, String chatId) async {
    await _session(chatId).continueAfterStepLimit();
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Просит поставить ход на паузу на границе шага.
  ///
  /// Маршрут не ждёт самого шага: HTTP отвечает сразу, а `turnFinished` с
  /// `end: paused` придёт по SSE. Повторный запрос и пауза без хода безопасны;
  /// `pauseRequested` в ответе показывает, принят ли запрос на самом деле, —
  /// иначе клиент ждал бы паузу, которой не будет.
  Future<void> _pauseTurn(HttpRequest request, String chatId) async {
    final origin = _actionOrigin(request);
    final session = _session(chatId);
    await session.pause(origin: origin);
    _json(request.response, HttpStatus.accepted, {
      'pauseRequested': session.turnSnapshot.pauseRequested,
      'origin': origin.toJson(),
    });
  }

  Future<void> _editMessage(
    HttpRequest request,
    String chatId,
    String messageId,
  ) async {
    final body = await _body(request);
    try {
      final accepted = await _session(chatId).editUserMessage(
        messageId,
        _string(body, 'text'),
        attachments: body['attachments'] == null
            ? null
            : await _resolveCompanionAttachments(
                _attachments(body['attachments']),
              ),
        mentions: body['mentions'] == null ? null : _mentions(body['mentions']),
      );
      _json(request.response, HttpStatus.ok, {'accepted': accepted});
    } on StateError catch (error, stack) {
      Error.throwWithStackTrace(
        AgentApiException(HttpStatus.conflict, 'session_busy', error.message),
        stack,
      );
    }
  }

  Future<void> _deleteFollowing(
    HttpRequest request,
    String chatId,
    String messageId,
  ) async {
    await _session(chatId).deleteAfter(messageId);
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _regenerate(HttpRequest request, String chatId) async {
    final accepted = await _session(chatId).regenerateLast();
    _json(request.response, HttpStatus.ok, {'accepted': accepted});
  }

  Future<void> _compact(HttpRequest request, String chatId) async {
    final body = await _body(request);
    await _session(chatId).compactNow(force: body['force'] == true);
    _json(request.response, HttpStatus.accepted, {});
  }

  Future<void> _promoteQueued(
    HttpRequest request,
    String chatId,
    String itemId,
  ) async {
    final body = await _body(request);
    if (body['position'] != null && body['position'] != 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_position',
        'only position 0 is supported',
      );
    }
    final revision = _revisionOf(body);
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'revision_required',
        'expectedRevision is required',
      );
    }
    final applied = await _session(chatId)
        .promoteQueued(itemId, expectedRevision: revision);
    if (!applied) throw _queueConflict();
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _removeQueued(
    HttpRequest request,
    String chatId,
    String itemId,
  ) async {
    final revision = int.tryParse(
      request.uri.queryParameters['expectedRevision'] ?? '',
    );
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'revision_required',
        'expectedRevision is required',
      );
    }
    // Правка возвращает элемент в поле ввода и не должна попадать в журнал
    // undo: иначе «Отменить» вернуло бы его вторым способом.
    final undoable = request.uri.queryParameters['undoable'] != 'false';
    final item = await _session(chatId).takeQueued(
      itemId,
      expectedRevision: revision,
      undoable: undoable,
      origin: _actionOrigin(request),
    );
    if (item == null) throw _queueConflict();
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Действие с очередью основано на устаревшем снимке.
  ///
  /// Клиент перечитывает очередь и повторяет действие только осознанно:
  /// сервер не подставляет элемент по позиции.
  AgentApiException _queueConflict() => const AgentApiException(
    HttpStatus.conflict,
    'queue_conflict',
    'queue changed; reload the queue',
  );

  Future<void> _send(HttpRequest request, String chatId) async {
    final body = await _body(request);
    final text = body['text'] is String ? body['text'] as String : '';
    final attachments = await _resolveCompanionAttachments(
      _attachments(body['attachments']),
    );
    final clientMessageId = body['clientMessageId'] is String
        ? body['clientMessageId'] as String
        : null;
    await _backend.send(
      chatId,
      text,
      sendNow: body['sendNow'] == true,
      kind: switch (body['kind']) {
        'queue' => QueuedPromptKind.queue,
        // Неизвестное и отсутствующее значение — прежнее поведение: старый
        // клиент ставит сообщение в очередь текущего хода.
        _ => QueuedPromptKind.steer,
      },
      attachments: attachments,
      mentions: _mentions(body['mentions']),
      clientMessageId: clientMessageId,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.accepted, {'ok': true});
  }

  Future<void> _approval(HttpRequest request, String id) async {
    // Решение должно приниматься там, где устройство действительно умеет
    // показать карточку. Клиентская проверка не защищает: запрос может прийти
    // из старой сборки или из уведомления, где кнопок уже нет.
    final session = _requestSession(request);
    final capabilities = session?.capabilities;
    if (capabilities != null && !capabilities.approvalActions) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'capability_not_supported',
        'this device cannot perform approval actions',
      );
    }
    final body = await _body(request);
    final action = switch (_string(body, 'action')) {
      'allowOnce' => ApprovalAction.allowOnce,
      'allowTurn' => ApprovalAction.allowTurn,
      'allowChat' => ApprovalAction.allowChat,
      'deny' => ApprovalAction.deny,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_action',
        'unknown approval action: $value',
      ),
    };
    // Решение меняет общий чат, поэтому с экрана, которому чат не принадлежит,
    // оно отклоняется так же, как правка сообщения. Исключение — отказ: это
    // остановка, а не изменение, и она должна работать с любого экрана, как и
    // для устройства без права подтверждать.
    if (action != ApprovalAction.deny) {
      _requireCardOwner(request, _cardChatId(id, _InteractionCard.approval));
    }
    // Опасное действие подтверждает только устройство с сохранённой
    // политикой `destructive`, а безопасное — устройство не ниже `safe`.
    // `trusted` здесь не участвует: ключ доказывает сопряжение, но не право.
    // Риск берём из живой карточки, а не из тела запроса: иначе клиент мог бы
    // назвать команду безопасной. Отказ разрешён всегда: устройство без права
    // должно уметь остановить опасное действие, а не оставлять карточку
    // висеть.
    if (action != ApprovalAction.deny) {
      // Без реестра риска нельзя решить, хватает ли прав устройству:
      // отсутствие реализации — ошибка конфигурации, а не повод пропустить
      // проверку. Запрос без сессии тоже считается устройством без политики:
      // сервер с обязательной сессией его не пустит, а встраиваемая
      // конфигурация без требования сессии не должна давать право на опасное
      // действие.
      final pending = _requireApprovalLookup(_backend).pendingApproval(id);
      if (pending != null) {
        final policy = _approvalPolicyFor(session);
        final allowed = pending.risk == ApprovalRisk.destructive
            ? policy.allowsDestructiveApprovals
            : policy.allowsApprovals;
        if (!allowed) {
          throw AgentApiException(
            HttpStatus.forbidden,
            'approval_policy_forbidden',
            'the approval policy of this device does not allow '
                '${pending.risk.name} actions',
          );
        }
      }
    }
    await _backend.resolveApproval(
      id,
      action,
      reason: body['reason'] is String ? body['reason'] as String : null,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  Future<void> _answer(HttpRequest request, String id) async {
    final body = await _body(request);
    final value = body['answer'];
    final answerId = body['answerId'] is String
        ? body['answerId'] as String
        : null;
    // Ключ идемпотентности приходит только из действий уведомлений.
    // Обычный ответ из карточки обходится без него.
    _requireCardOwner(request, _cardChatId(id, _InteractionCard.question));
    await _backend.answerQuestion(
      id,
      value is String ? value : null,
      answerId: answerId,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  /// Сохраняет черновик ответа на карточку.
  ///
  /// Карточка не принадлежит чату по id, поэтому владелец проверяется по
  /// живой записи брокера. Черновик — часть изменения общего чата: экран,
  /// которому чат передан, не должен писать в чужую карточку. Ответ на
  /// закрытую карточку — `404`, а не молчаливый успех: вызывающий код должен
  /// перестать повторять запрос.
  Future<void> _cardDraft(
    HttpRequest request,
    String id,
    _InteractionCard card,
  ) async {
    final body = await _body(request);
    // Отсутствующий текст не считается очисткой черновика: иначе битый запрос
    // молча разослал бы всем экранам пустую версию с новой ревизией.
    final rawText = body['text'];
    if (rawText is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_draft',
        'text must be a string',
      );
    }
    final text = rawText;
    final expectedRevision = _revisionOf(body);
    _requireCardOwner(request, _cardChatId(id, card));
    final chat = _chatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'interaction drafts are not available',
      );
    }
    final session = _requestSession(request);
    final author = InteractionDraftAuthor(
      sessionId: session?.id ?? '',
      clientId: session?.clientId ?? '',
      deviceName: session == null ? '' : _deviceNameFor(session),
    );
    final draft = switch (card) {
      _InteractionCard.question => await chat.broker.saveQuestionDraft(
        id,
        text,
        expectedRevision: expectedRevision,
        author: author,
      ),
      _InteractionCard.approval => await chat.broker.saveApprovalDraft(
        id,
        text,
        expectedRevision: expectedRevision,
        author: author,
      ),
      _InteractionCard.editFileChanges => throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'file changes have no answer draft',
      ),
    };
    _json(request.response, HttpStatus.ok, {
      'draft': _interactionDraftJson(draft, currentSessionId: session?.id),
    });
  }

  Future<void> _editFileChanges(HttpRequest request, String id) async {
    final body = await _body(request);
    final choice = switch (_string(body, 'choice')) {
      'rollbackAndContinue' => EditFileChangesChoice.rollbackAndContinue,
      'continueWithoutRollback' =>
        EditFileChangesChoice.continueWithoutRollback,
      'cancel' => EditFileChangesChoice.cancel,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_choice',
        'unknown choice: $value',
      ),
    };
    _requireCardOwner(
      request,
      _cardChatId(id, _InteractionCard.editFileChanges),
    );
    await _backend.resolveEditFileChanges(
      id,
      choice,
      origin: _actionOrigin(request),
    );
    _json(request.response, HttpStatus.noContent, {});
  }

  /// SSE-поток всех событий или одного чата (`?chatId=`).
  ///
  /// Переподключение с `Last-Event-ID` (или `afterSeq`) продолжает журнал
  /// этого окна: сервер отдаёт пропущенные события, а при смене `instanceId`
  /// или устаревшем журнале — `reset` и свежие снимки. Заголовок
  /// `x-sse-replay` сообщает клиенту, что именно произошло, ещё до первого
  /// события в теле: по нему клиент решает, нужно ли перечитывать снимки.
  Future<void> _events(HttpRequest request, {String? chatId}) async {
    final response = request.response;
    final sessionId = request.headers.value(_clientSessionHeader);
    final session = sessionId == null || sessionId.isEmpty
        ? null
        : _clientSessions.byId(sessionId);
    final filterChatId = chatId ?? request.uri.queryParameters['chatId'];
    if (filterChatId != null && await _backend.chat(filterChatId) == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $filterChatId not found',
      );
    }
    final currentSessionFingerprint = sessionId == null || sessionId.isEmpty
        ? null
        : ApiAccessLog.fingerprint(sessionId);
    final currentSession = sessionId == null || sessionId.isEmpty
        ? null
        : _clientSessions.byId(sessionId);
    final currentDeviceKey = currentSession == null
        ? null
        : ClientSessionRegistry.deviceKeyOf(currentSession);

    /// Тяжёлые события нужны только открытым чатам этого экрана.
    ///
    /// `null` — ограничения нет: старый клиент без подписок или явный
    /// чат-фильтр в URL. Список читается на каждое событие, а не один раз при
    /// подключении: клиент может открыть чат уже после установки SSE.
    Set<String>? subscriptions() {
      if (filterChatId != null) return null;
      if (sessionId == null || sessionId.isEmpty) return null;
      return _clientSessions.byId(sessionId)?.chatSubscriptions;
    }

    /// Записывает событие в поток с готовым номером.
    ///
    /// Номер приходит из журнала: живое событие и его повтор должны иметь один
    /// `id`. Для событий вне общего потока (снимок шага) номер выдаётся здесь.
    void writeEntry({
      required int seq,
      required String event,
      required Map<String, Object?> data,
    }) {
      final eventId = _eventIdForSeq(seq);
      try {
        response.write(
          'id: $eventId\n'
          'event: $event\n'
          'data: ${jsonEncode({'eventId': eventId, 'seq': seq, ...data})}\n\n',
        );
      } on Object {
        // DELETE сессии или обрыв клиента уже закрыли ответ. Новые события
        // этому потоку не нужны, но общий поток не должен падать.
      }
    }

    /// Собирает событие под это соединение и записывает его в поток.
    void writeEvent(Object event) {
      // Lease терминала живёт в памяти и не попадает в журнал вместе с
      // запуском. Добавляем его в момент отправки: к этому времени PTY уже
      // открыт, а окно сразу получает кнопку управления.
      var outgoing = event;
      if (outgoing is AgentRunChanged) {
        outgoing = _RunChanged(
          outgoing.chatId,
          outgoing.run,
          _runControlStateForRun(outgoing.run),
        );
      }
      // Манифест читается на каждое событие: capabilities приходят в
      // рукопожатии и могут обновиться вместе с сессией, а поток живёт долго.
      final encoded = _event(
        outgoing,
        currentSessionFingerprint: currentSessionFingerprint,
        currentSessionId: sessionId,
        capabilities: _requestCapabilities(request),
        approvalPolicy: _requestApprovalPolicy(request),
        supportsUndo: _supportsUndo,
      );
      // Номер уже выдан общим журналом. Если события там нет (синтетическое
      // состояние для списка чатов), выдаём новый, чтобы поток оставался
      // монотонным.
      final seq = _journal.seqOf(event) ?? _journal.nextSeq();
      writeEntry(seq: seq, event: encoded.$1, data: encoded.$2);
    }

    // Дельты одного вида и чата склеиваются на коротком окне. Один токен —
    // одно SSE-сообщение слишком дорого: заголовки события и JSON больше
    // самого текста, а UI всё равно перерисовывается кадрами.
    final pendingDeltas = <String, _PendingDelta>{};
    Timer? deltaTimer;
    void flushDeltas() {
      deltaTimer?.cancel();
      deltaTimer = null;
      if (pendingDeltas.isEmpty) return;
      final deltas = [...pendingDeltas.values];
      pendingDeltas.clear();
      for (final delta in deltas) {
        // Дельты не журналируются: повтор отдал бы половину текста, а свежий
        // `turnSnapshot` на переподключении даёт целую картину. Номер первой
        // дельты сохраняет порядок относительно остальных событий.
        writeEntry(
          seq: delta.seq,
          event: delta.event,
          data: {
            'chatId': delta.chatId,
            'text': delta.text.toString(),
            'reset': delta.reset,
          },
        );
      }
    }

    void scheduleDeltaFlush() {
      deltaTimer ??= Timer(const Duration(milliseconds: 40), flushDeltas);
    }

    // Сообщение чужого чата не отправляем, но списку чатов нужно знать, что
    // оно появилось. Одно лёгкое событие на всплеск вместо полного текста.
    Timer? chatListTimer;
    void scheduleChatListChanged() {
      chatListTimer ??= Timer(const Duration(milliseconds: 50), () {
        chatListTimer = null;
        // Событие списка получает новый номер. Сначала отдаём накопленные
        // дельты, иначе клиент увидит больший `seq` и отбросит их как повтор.
        flushDeltas();
        writeEvent(_StateChanged(SharedResource.chats.area));
      });
    }

    /// Обрабатывает одно доменное событие для этого соединения.
    void forward(Object event) {
      if (event case _HandoffEvent(:final targetSessionId)) {
        // Запрос и его отказ адресованы конкретному представлению. Остальные
        // окна не должны видеть чужой баннер и не должны знать, куда
        // пользователь собирается продолжить работу.
        if (targetSessionId != null && targetSessionId != sessionId) return;
      }
      if (event case _CompanionEvent(:final targetSessionId)) {
        // Прогресс загрузки с телефона видит только окно, открывшее QR.
        if (targetSessionId != sessionId) return;
      }
      if (event case _GuestHandoffEvent(:final targetSessionId)) {
        // Состояние гостевой ссылки видит только исходное устройство.
        if (targetSessionId != sessionId) return;
      }
      if (event case _DeviceRequestEvent(:final targetDeviceKey)) {
        // Запрос адресован устройству, а не вкладке: карточку показывает любое
        // его окно, но не соседняя установка.
        if (targetDeviceKey != currentDeviceKey) return;
      }
      if (!_matchesChat(event, filterChatId)) return;
      final subscribed = subscriptions();
      if (event is AgentMessageAdded &&
          subscribed != null &&
          !subscribed.contains(event.chatId)) {
        scheduleChatListChanged();
        return;
      }
      if (subscribed != null && _isHeavyChatEvent(event)) {
        final eventChatId = _eventChatId(event);
        if (eventChatId == null || !subscribed.contains(eventChatId)) return;
      }
      switch (event) {
        case AgentTextDelta():
          final key = 'textDelta:${event.chatId}';
          final current = pendingDeltas[key];
          if (current == null || event.reset) {
            pendingDeltas[key] = _PendingDelta(
              _journal.seqOf(event) ?? _journal.nextSeq(),
              'textDelta',
              event.chatId,
              event.reset,
              StringBuffer(event.text),
            );
          } else {
            current.text.write(event.text);
          }
          scheduleDeltaFlush();
          return;
        case AgentReasoningDelta():
          final key = 'reasoningDelta:${event.chatId}';
          final current = pendingDeltas[key];
          if (current == null || event.reset) {
            pendingDeltas[key] = _PendingDelta(
              _journal.seqOf(event) ?? _journal.nextSeq(),
              'reasoningDelta',
              event.chatId,
              event.reset,
              StringBuffer(event.text),
            );
          } else {
            current.text.write(event.text);
          }
          scheduleDeltaFlush();
          return;
        default:
          // Всё, что идёт после дельт, должно попасть в поток после них.
          flushDeltas();
          writeEvent(event);
      }
    }

    // Подписку ставим до ответа и до flush: событие, пришедшее во время
    // подготовки журнала, должно попасть в очередь, а не потеряться между
    // снимком журнала и живым потоком. До окончания подготовки события
    // копятся в [pendingEvents] и разбираются после повтора.
    final pendingEvents = <Object>[];
    var live = false;
    final subscription = _allEvents().listen((event) {
      if (live) {
        forward(event);
      } else {
        pendingEvents.add(event);
      }
    });

    // Подготовка и сам поток живут под одним `try`: ошибка на `flush` или
    // при отдаче снимка не должна оставить подписку живой. Иначе `live`
    // навсегда останется false, а `pendingEvents` будет копить все события
    // до конца работы сервера.
    Timer? heartbeat;
    try {
      final replayPlan = session == null ? null : _sseReplayPlan(request);
      final replayAccepted = replayPlan is SseReplayAvailable;

      response
        ..bufferOutput = false
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        )
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
        ..headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      if (replayPlan != null) {
        response.headers.set(
          'x-sse-replay',
          replayAccepted ? 'replayed' : 'reset',
        );
      }
      _clients.add(response);
      if (session != null) {
        _clientSessions.attach(session.id, response);
      }
      response.write(': connected\n\n');
      // Сброс — не часть нумерованного журнала: у него нет `id:`, иначе клиент
      // принял бы его за прогресс и не стал бы перечитывать снимки.
      if (replayPlan case SseReplayReset(:final reason)) {
        response.write(
          'event: reset\n'
          'data: ${jsonEncode({'reason': reason, 'instanceId': instanceId})}\n\n',
        );
      }
      await response.flush();

      var replayChatListChanged = false;
      if (replayAccepted) {
        // Фильтруем повтор теми же правилами, что и живой поток: подписки
        // могли измениться, пока экран переподключался.
        final subscribedNow = subscriptions();
        for (final entry in replayPlan.entries) {
          final event = entry.event;
          if (event is AgentMessageAdded &&
              subscribedNow != null &&
              !subscribedNow.contains(event.chatId)) {
            // В открытом чате сообщение нужно целиком, а списку достаточно
            // лёгкого сигнала: он перечитает снимок.
            replayChatListChanged = true;
            continue;
          }
          if (!_replayEventVisible(
            event,
            sessionId,
            currentDeviceKey,
            filterChatId,
            subscribedNow,
          )) {
            continue;
          }
          var outgoing = event;
          if (outgoing is AgentRunChanged) {
            outgoing = _RunChanged(
              outgoing.chatId,
              outgoing.run,
              _runControlStateForRun(outgoing.run),
            );
          }
          final encoded = _event(
            outgoing,
            currentSessionFingerprint: currentSessionFingerprint,
            currentSessionId: sessionId,
            capabilities: _requestCapabilities(request),
            approvalPolicy: _requestApprovalPolicy(request),
            supportsUndo: _supportsUndo,
          );
          writeEntry(seq: entry.seq, event: encoded.$1, data: encoded.$2);
        }
      }

      // Сначала повтор, потом всё, что пришло во время его подготовки: эти
      // события уже получили номера в журнале и обязаны идти после него.
      // Событие, попавшее и в журнал, и в очередь (подписка успела раньше
      // снимка плана), не пишем второй раз.
      final replayedSeqs = replayPlan is SseReplayAvailable
          ? {for (final entry in replayPlan.entries) entry.seq}
          : const <int>{};
      live = true;
      for (final event in pendingEvents) {
        final seq = _journal.seqOf(event);
        if (seq != null && replayedSeqs.contains(seq)) continue;
        forward(event);
      }
      pendingEvents.clear();

      // Лёгкий сигнал списку: номер выдаётся после очереди, чтобы не обогнать
      // её и не заставить клиента отбросить более старые события как повтор.
      if (replayChatListChanged) {
        // Накопленные дельты получают меньший номер, поэтому уходят раньше
        // синтетического события списка.
        flushDeltas();
        writeEvent(_StateChanged(SharedResource.chats.area));
      }

      // Клиент, подключившийся посреди ответа, не получит уже отправленные
      // дельты. Сразу отдаём снимок текущего шага. Он идёт после повтора и
      // очереди: свежее состояние важнее воспроизведённых фрагментов текста.
      final snapshotSubscriptions = subscriptions();
      final snapshotChats = filterChatId != null
          ? {filterChatId}
          : snapshotSubscriptions == null
          ? _backend.runningChatIds
          : _backend.runningChatIds
                .where(snapshotSubscriptions.contains)
                .toSet();
      // Снимки получают новые номера. Сначала отдаём накопленные дельты, чтобы
      // клиент не принял их за повтор из-за большего `seq` у снимка.
      flushDeltas();
      for (final snapshotChatId in snapshotChats) {
        final chatSession = _chatApi?.session(snapshotChatId);
        final snapshot = chatSession?.turnSnapshot;
        if (snapshot == null || !snapshot.isRunning) continue;
        // Снимок не журналируется: на следующем переподключении будет новый.
        writeEntry(
          seq: _journal.nextSeq(),
          event: 'turnSnapshot',
          data: {'chatId': snapshotChatId, ..._turnSnapshotJson(snapshot)},
        );
      }

      var pinging = false;
      Future<void> ping() async {
        if (pinging) return;
        pinging = true;
        try {
          response.write(': ping\n\n');
          await response.flush();
          // Поток жив: продлеваем сессию даже если heartbeat клиента
          // заторможен браузером в фоновой вкладке.
          if (sessionId != null && sessionId.isNotEmpty) {
            _clientSessions.keepAlive(sessionId);
          }
        } on Object {
          // Ответ закрыт: окончательную очистку сделает response.done.
        } finally {
          pinging = false;
        }
      }

      heartbeat = Timer.periodic(_eventHeartbeat, (_) => unawaited(ping()));
      try {
        await response.done;
      } on Object {
        // Клиент закрыл соединение.
      }
    } finally {
      heartbeat?.cancel();
      deltaTimer?.cancel();
      chatListTimer?.cancel();
      await subscription.cancel();
      _clients.remove(response);
      if (sessionId != null && sessionId.isNotEmpty) {
        _clientSessions.detach(sessionId, response);
      }
    }
  }

  /// Решение о повторе по `Last-Event-ID` или `afterSeq`.
  ///
  /// `null` — клиент не просил продолжение: это обычное подключение, и
  /// ответный заголовок ему не нужен. Неизвестный или чужой `instanceId`,
  /// номер из будущего и вытесненный журнал дают `reset`: лучше перечитать
  /// снимки, чем молча потерять событие.
  SseReplayPlan? _sseReplayPlan(HttpRequest request) {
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
    if (!_journalReady) return const SseReplayReset('unavailable');
    return _journal.resumeFrom(requestedSeq);
  }

  /// Видно ли событие из журнала этому окну.
  ///
  /// Повтор идёт через те же правила, что живой поток: адресные handoff и
  /// загрузки не должны попасть чужому экрану даже спустя время.
  static bool _replayEventVisible(
    Object event,
    String? sessionId,
    String? deviceKey,
    String? filterChatId,
    Set<String>? subscriptions,
  ) {
    if (event case _HandoffEvent(:final targetSessionId)) {
      if (targetSessionId != null && targetSessionId != sessionId) return false;
    }
    if (event case _CompanionEvent(:final targetSessionId)) {
      if (targetSessionId != sessionId) return false;
    }
    if (event case _GuestHandoffEvent(:final targetSessionId)) {
      if (targetSessionId != sessionId) return false;
    }
    if (event case _DeviceRequestEvent(:final targetDeviceKey)) {
      if (targetDeviceKey != deviceKey) return false;
    }
    if (!_matchesChat(event, filterChatId)) return false;
    if (subscriptions != null && _isHeavyChatEvent(event)) {
      final chatId = _eventChatId(event);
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
  void _recordJournalEvent(Object event) {
    _journal.record(
      event,
      // Снимок пульта перечитывается после переподключения: повторять все
      // промежуточные состояния дороже, чем один `GET /agent/overview`.
      replayable:
          event is! AgentTextDelta &&
          event is! AgentReasoningDelta &&
          event is! AgentOverview &&
          event is! _DraftCrdtChanged &&
          event is! _DraftPresenceChanged &&
          event is! _DraftPresenceLeft,
      chatId: _eventChatId(event),
      heavy: _isHeavyChatEvent(event),
    );
    if (event is AgentRunChanged && !event.run.isActive) {
      // Терминала больше нет: не держим владельца и запросы до перезапуска.
      _runControls.cleanupRun(event.run.id);
    }
  }

  /// Склеивает журнал и карточки в один поток для SSE.
  Stream<Object> _allEvents() {
    final controller = StreamController<Object>();
    // Object, а не AgentApi: статический тип не знает о необязательном
    // интерфейсе, который реализует локальный адаптер.
    final Object backend = _backend;
    final subscriptions = <StreamSubscription<dynamic>>[
      _backend.events.listen(controller.add),
      _backend.approvals.listen(controller.add),
      _backend.questions.listen(controller.add),
      _backend.editChanges.listen(controller.add),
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
            .map<_UndoChanged>(_UndoChanged.new)
            .listen(controller.add),
      if (backend is AttentionSnoozeApi)
        backend.attentionDue
            .map<_AttentionDue>(_AttentionDue.new)
            .listen(controller.add),
      if (backend is AttentionPauseApi)
        backend.pauseDigestDue
            .map<_NotificationDigestDue>(_NotificationDigestDue.new)
            .listen(controller.add),
      _stateEvents.stream.listen(controller.add),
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

  Future<Map<String, dynamic>> _body(HttpRequest request) async {
    final bytes = <int>[];
    await for (final chunk in request) {
      bytes.addAll(chunk);
      if (bytes.length > _maxBodyBytes) {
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

  Future<Uint8List> _readBytes(HttpRequest request) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in request) {
      bytes.add(chunk);
      if (bytes.length > _maxBodyBytes) {
        throw const AgentApiException(
          HttpStatus.requestEntityTooLarge,
          'body_too_large',
          'request body is too large',
        );
      }
    }
    return bytes.takeBytes();
  }

  bool _authorized(HttpRequest request) {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    if (header != null && header.startsWith('Bearer ')) {
      if (_tokenMatches(header.replaceFirst('Bearer ', ''))) return true;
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
            _tokenMatches(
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

  bool _tokenMatches(String value) {
    if (value.length != _token.length) return false;
    var different = 0;
    for (var i = 0; i < value.length; i++) {
      different |= value.codeUnitAt(i) ^ _token.codeUnitAt(i);
    }
    return different == 0;
  }

  /// Необязательное целое неотрицательное поле.
  ///
  /// Возвращает `null` для отсутствующего поля и для отрицательного или
  /// нечислового значения: старое рукопожатие без ревизии и опечатка должны
  /// разбираться одинаково, не выдавая лишних прав.
  static int? _nonNegativeInt(Object? value) {
    if (value is! num || !value.isFinite || value < 0) return null;
    return value.toInt();
  }

  static String _string(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value is String && value.isNotEmpty) return value;
    throw AgentApiException(
      HttpStatus.badRequest,
      'missing_field',
      'expected non-empty string field "$key"',
    );
  }

  /// Необязательное строковое поле: пустая строка считается отсутствующей.
  static String? _optionalString(Map<String, dynamic> body, String key) {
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

  static void _json(HttpResponse response, int status, Object body) {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    if (status != HttpStatus.noContent) response.write(jsonEncode(body));
  }

  static void _error(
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
    _json(response, status, {
      'error': {'code': code, 'message': message},
      'requestId': ?requestId,
    });
  }
}

Project _projectFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Project(
    id: id,
    hostId: '${json['hostId'] ?? ''}',
    name: '${json['name'] ?? ''}',
    workspace: '${json['workspace'] ?? ''}',
    workspaceKey: '${json['workspaceKey'] ?? ''}',
    policyProfileId: json['policyProfileId'] as String?,
    trustAgentsMd: json['trustAgentsMd'] == true,
    skillsInitialized: json['skillsInitialized'] == true,
    archivedAt: _date(json['archivedAt']),
    revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    createdAt: _date(json['createdAt']) ?? now,
    updatedAt: _date(json['updatedAt']) ?? now,
  );
}

Map<String, Object?> _memoryJson(ProjectMemory memory) => {
  'projectId': memory.projectId,
  'summary': memory.summary,
  'updatedAt': memory.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> _skillJson(ProjectSkill skill) => {
  'name': skill.name,
  'trusted': skill.trusted,
};

PolicyProfile _policyFromJson(String id, Map<String, dynamic> json) =>
    PolicyProfile(
      id: id,
      name: '${json['name'] ?? ''}',
      description: json['description'] as String?,
      profile: SecurityProfile.decode('${json['profile'] ?? '{}'}'),
      createdAt: _date(json['createdAt']) ?? DateTime.now(),
      updatedAt: _date(json['updatedAt']) ?? DateTime.now(),
    );

Map<String, Object?> _policyJson(PolicyProfile profile) => {
  'id': profile.id,
  'name': profile.name,
  'description': profile.description,
  'profile': profile.profile.encode(),
  'createdAt': profile.createdAt.toUtc().toIso8601String(),
  'updatedAt': profile.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> _keyInfoJson(LlmKeyInfo info) => {
  'label': info.label,
  'usage': info.usage,
  'limit': info.limit,
  'limitRemaining': info.limitRemaining,
  'limitReset': info.limitReset,
  'isFreeTier': info.isFreeTier,
  'expiresAt': info.expiresAt?.toUtc().toIso8601String(),
};

Map<String, String>? _stringMap(Object? value) {
  if (value is! Map) return null;
  return {
    for (final entry in value.entries)
      if (entry.value is String) '${entry.key}': entry.value as String,
  };
}

Host _hostFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Host(
    id: id,
    name: '${json['name'] ?? ''}',
    kind: HostKind.values.byName('${json['kind'] ?? 'local'}'),
    address: json['address'] as String?,
    port: json['port'] is num ? (json['port'] as num).toInt() : 22,
    username: json['username'] as String?,
    authType: SshAuthType.values.byName('${json['authType'] ?? 'key'}'),
    keyPath: json['keyPath'] as String?,
    os: HostOs.values.byName('${json['os'] ?? 'posix'}'),
    defaultWorkspace: json['defaultWorkspace'] as String?,
    shellOverride: json['shellOverride'] as String?,
    notes: json['notes'] as String?,
    connectTimeoutSeconds: json['connectTimeoutSeconds'] is num
        ? (json['connectTimeoutSeconds'] as num).toInt()
        : null,
    hostKeyFingerprint: json['hostKeyFingerprint'] as String?,
    lastCheckAt: _date(json['lastCheckAt']),
    lastLatencyMs: json['lastLatencyMs'] is num
        ? (json['lastLatencyMs'] as num).toInt()
        : null,
    lastCheckError: json['lastCheckError'] as String?,
    revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    createdAt: _date(json['createdAt']) ?? now,
    updatedAt: _date(json['updatedAt']) ?? now,
  );
}

Map<String, Object?> _hostJson(Host host) => {
  'id': host.id,
  'name': host.name,
  'kind': host.kind.name,
  'address': host.address,
  'port': host.port,
  'username': host.username,
  'authType': host.authType.name,
  'keyPath': host.keyPath,
  'hostKeyFingerprint': host.hostKeyFingerprint,
  'os': host.os.name,
  'systemLabel': host.systemLabel,
  'defaultWorkspace': host.defaultWorkspace,
  'shellOverride': host.shellOverride,
  'notes': host.notes,
  'connectTimeoutSeconds': host.connectTimeoutSeconds,
  'lastCheckAt': host.lastCheckAt?.toUtc().toIso8601String(),
  'lastLatencyMs': host.lastLatencyMs,
  'lastCheckError': host.lastCheckError,
  'revision': host.revision,
  'createdAt': host.createdAt.toUtc().toIso8601String(),
  'updatedAt': host.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> _stepsJson(StepsDisplay steps) => {
  'group': steps.group,
  'expandWhileActive': steps.expandWhileActive,
  'thoughts': steps.thoughts.name,
  'tools': steps.tools.name,
};

Map<String, Object?> _projectJson(Project project) => {
  'id': project.id,
  'hostId': project.hostId,
  'name': project.name,
  'workspace': project.workspace,
  'workspaceKey': project.workspaceKey,
  'policyProfileId': project.policyProfileId,
  'trustAgentsMd': project.trustAgentsMd,
  'skillsInitialized': project.skillsInitialized,
  'archivedAt': project.archivedAt?.toUtc().toIso8601String(),
  'revision': project.revision,
  'createdAt': project.createdAt.toUtc().toIso8601String(),
  'updatedAt': project.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> _catalogJson(ModelCatalogState state) => {
  'models': [for (final model in state.models) _modelJson(model)],
  'saved': {
    for (final entry in state.saved.entries)
      entry.key: {
        'id': entry.value.id,
        'name': entry.value.name,
        'contextLength': entry.value.contextLength,
        'supportsTools': entry.value.supportsTools,
        'inputModalities': entry.value.inputModalities,
        'reasoning': entry.value.reasoning?.toJson(),
      },
  },
  'syncedAt': state.syncedAt?.toUtc().toIso8601String(),
  'loading': state.loading,
  'error': state.error,
  'providers': [for (final item in state.providers) _descriptorJson(item)],
  'providerStatuses': {
    for (final entry in state.providerStatuses.entries)
      entry.key: _providerStatusJson(entry.value),
  },
};

/// Дескриптор провайдера в JSON-ответе.
Map<String, Object?> _descriptorJson(LlmProviderDescriptor descriptor) => {
  'id': descriptor.id,
  'label': descriptor.label,
  'modelPrefix': descriptor.modelPrefix,
  'defaultBaseUrl': descriptor.defaultBaseUrl,
  'requiresApiKey': descriptor.requiresApiKey,
  'supportsApiKey': descriptor.supportsApiKey,
  'supportsBaseUrl': descriptor.supportsBaseUrl,
  'supportsEnabledToggle': descriptor.supportsEnabledToggle,
  'supportsKeyInfo': descriptor.supportsKeyInfo,
  'apiKeyExample': descriptor.apiKeyExample,
};

/// Статус провайдера в JSON-ответе. Ключ не передаётся: только признак и маска.
Map<String, Object?> _providerStatusJson(LlmProviderStatus status) => {
  'id': status.id,
  'enabled': status.enabled,
  'baseUrl': status.baseUrl,
  'apiKeySet': status.apiKeySet,
  'apiKeyTail': status.apiKeyTail,
  'available': status.available,
  'modelCount': status.modelCount,
  'error': status.error,
  'checkedAt': status.checkedAt?.toUtc().toIso8601String(),
  'keyInfo': status.keyInfo == null ? null : _keyInfoJson(status.keyInfo!),
};

Map<String, Object?> _modelJson(LlmModelInfo model) => {
  'id': model.id,
  'name': model.name,
  'contextLength': model.contextLength,
  'supportsTools': model.supportsTools,
  'promptPrice': model.promptPrice,
  'completionPrice': model.completionPrice,
  'created': model.created,
  'inputModalities': model.inputModalities,
  'reasoning': model.reasoning?.toJson(),
};

List<AttachmentRef> _attachments(Object? raw) {
  if (raw is! List) return const [];
  return [
    for (final item in raw)
      if (item is Map)
        AttachmentRef(
          name: '${item['name'] ?? ''}',
          mode: AttachmentMode.values.byName('${item['mode'] ?? 'file'}'),
          id: item['id'] is String ? item['id'] as String : null,
          content: item['content'] as String?,
          mimeType: item['mimeType'] as String?,
          sizeBytes: item['sizeBytes'] is num
              ? (item['sizeBytes'] as num).toInt()
              : 0,
          bytes: item['bytes'] is String
              ? Uint8List.fromList(base64Decode(item['bytes'] as String))
              : null,
        ),
  ];
}

List<MentionRef> _mentions(Object? raw) {
  if (raw is! List) return const [];
  return [
    for (final item in raw)
      if (item is Map) MentionRef.fromJson(Map<String, dynamic>.from(item)),
  ];
}

Chat _chatFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Chat(
    id: id,
    hostId: '${json['hostId'] ?? ''}',
    projectId: json['projectId'] as String?,
    kind: ChatKind.values.byName('${json['kind'] ?? 'main'}'),
    parentChatId: json['parentChatId'] as String?,
    rootChatId: json['rootChatId'] as String?,
    depth: json['depth'] is num ? (json['depth'] as num).toInt() : 0,
    originMessageId: json['originMessageId'] as String?,
    title: '${json['title'] ?? ''}',
    titleSource: ChatTitleSource.values.byName(
      '${json['titleSource'] ?? 'none'}',
    ),
    model: json['model'] as String?,
    reasoning: ReasoningPreference.parse(
      json['reasoning'] as String?,
      fallback: ReasoningPreference.inherit,
    ),
    policyMode: PolicyMode.values.byName('${json['policyMode'] ?? 'ask'}'),
    workspace: json['workspace'] as String?,
    lastPromptTokens: json['lastPromptTokens'] as int?,
    lastCompletionTokens: json['lastCompletionTokens'] as int?,
    contextLength: json['contextLength'] as int?,
    lastReadSeq: json['lastReadSeq'] is num
        ? (json['lastReadSeq'] as num).toInt()
        : 0,
    readRevision: json['readRevision'] is num
        ? (json['readRevision'] as num).toInt()
        : 0,
    lastMessageSeq: json['lastMessageSeq'] is num
        ? (json['lastMessageSeq'] as num).toInt()
        : 0,
    unreadCount: json['unreadCount'] is num
        ? (json['unreadCount'] as num).toInt()
        : 0,
    createdAt: _date(json['createdAt']) ?? now,
    updatedAt: _date(json['updatedAt']) ?? now,
  );
}

DateTime? _date(Object? value) => value is String && value.isNotEmpty
    ? DateTime.tryParse(value)?.toUtc()
    : null;

Map<String, Object?> _searchHitJson(SearchHit hit) => {
  'kind': hit.kind.name,
  'title': hit.title,
  'score': hit.score,
  'chatId': hit.chatId,
  'chatTitle': hit.chatTitle,
  'projectId': hit.projectId,
  'messageId': hit.messageId,
  'seq': hit.seq,
  'snippet': hit.snippet,
};

/// Снимок входящих. Карточки сериализуются теми же помощниками, что и
/// события `approval`/`question`/`editFileChanges`: форма одна, чтобы окно
/// не разбирало один и тот же объект двумя способами.
Map<String, Object?> _attentionJson(
  AttentionSnapshot snapshot, {
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  String? currentSessionId,
}) => {
  'revision': snapshot.revision,
  // Готовое число для бейджа приложения. Считается по всем чатам, а не по
  // `items`: отложенный чат не требует внимания, но остаётся непрочитанным.
  // Поле присутствует всегда, даже с null, — старый сервер его не присылает.
  'unreadTotal': snapshot.unreadTotal,
  'items': [
    for (final item in snapshot.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'reasons': [for (final reason in item.reasons) reason.name],
        'approvals': [
          for (final request in item.approvals)
            _approvalJson(
              request,
              capabilities: capabilities,
              approvalPolicy: approvalPolicy,
              currentSessionId: currentSessionId,
            ),
        ],
        'questions': [
          for (final question in item.questions)
            _questionJson(question, currentSessionId: currentSessionId),
        ],
        'editFileChanges': [
          for (final request in item.editFileChanges) _editJson(request),
        ],
        'unreadCount': item.unreadCount,
        'lastReadSeq': item.lastReadSeq,
        'lastMessageSeq': item.lastMessageSeq,
        'running': item.running,
        'turnAt': item.turnAt?.toUtc().toIso8601String(),
        'updatedAt': item.updatedAt.toUtc().toIso8601String(),
      },
  ],
  // Общая пауза уведомлений. Поле присутствует всегда, даже с null: по нему
  // новый клиент отличает сервер с поддержкой паузы от старого.
  'pause': snapshot.pause == null
      ? null
      : {
          'until': snapshot.pause!.until.toUtc().toIso8601String(),
          'reason': snapshot.pause!.reason.name,
          'revision': snapshot.pause!.revision,
        },
  // Отложенные чаты в `items` отсутствуют, но окно должно показать срок и
  // предложить вернуть чат раньше. Один снимок — один момент времени, поэтому
  // срок не расходится между устройствами.
  'snoozed': [
    for (final snooze in snapshot.snoozed)
      {
        'chatId': snooze.chatId,
        'until': snooze.until.toUtc().toIso8601String(),
        'revision': snooze.revision,
      },
  ],
};

/// Снимок пульта агента.
///
/// Форма плоская: экран показывает одну строку на чат, а не открывает чат
/// целиком. Текст очереди уже обрезан доменом, чтобы SSE-событие не несло
/// историю сообщений.
Map<String, Object?> _agentOverviewJson(AgentOverview snapshot) => {
  'revision': snapshot.revision,
  'items': [
    for (final item in snapshot.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'model': item.model,
        'running': item.running,
        'paused': item.paused,
        'pauseRequested': item.pauseRequested,
        'queue': [
          for (final prompt in item.queue)
            {
              'id': prompt.id,
              'text': prompt.text,
              'kind': prompt.kind.name,
              'isEvent': prompt.isEvent,
            },
        ],
        'pendingApprovals': item.pendingApprovals,
        'pendingQuestions': item.pendingQuestions,
        'pendingEditFileChanges': item.pendingEditFileChanges,
        'activeTool': item.activeTool == null
            ? null
            : {
                'runId': item.activeTool!.runId,
                'name': item.activeTool!.name,
                'status': item.activeTool!.status.name,
                'command': item.activeTool!.command,
                'argsPreview': item.activeTool!.argsPreview,
                'startedAt': item.activeTool!.startedAt
                    .toUtc()
                    .toIso8601String(),
              },
        'promptTokens': item.promptTokens,
        'completionTokens': item.completionTokens,
        'contextLength': item.contextLength,
        'dailyCostUsd': item.dailyCostUsd,
        'dailyBudgetUsd': item.dailyBudgetUsd,
        'updatedAt': item.updatedAt.toUtc().toIso8601String(),
      },
  ],
};

/// Сроки напоминаний, которые только что наступили.
///
/// Отдельно от `chatStatusChanged`: снимок уже вернул чат во входящие, а это
/// событие позволяет окну показать системное напоминание и объяснить, почему
/// чат снова здесь. Необязательно для старых клиентов: они увидят только
/// возвращённый чат.
Map<String, Object?> _attentionDueJson(String chatId) => {'chatId': chatId};

/// Дайджест «пока вас не было».
///
/// Итоговые счётчики дублируют суммы по `items`: их может использовать
/// клиент, который не разбирает разбивку по чатам. Текущий клиент считает
/// итоги по `items`, чтобы раскрытый список и сводка совпадали.
Map<String, Object?> _attentionDigestJson(AttentionDigest digest) => {
  'newMessages': digest.newMessages,
  'finishedTurns': digest.finishedTurns,
  'approvals': digest.approvals,
  'questions': digest.questions,
  'editFileChanges': digest.editFileChanges,
  'problems': digest.problems,
  'items': [
    for (final item in digest.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'unreadMessages': item.unreadMessages,
        'finishedTurns': item.finishedTurns,
        'approvals': item.approvals,
        'questions': item.questions,
        'editFileChanges': item.editFileChanges,
        'problems': item.problems,
      },
  ],
};

Map<String, Object?> _chatJson(
  Chat chat, {
  required bool running,
  required bool waiting,
}) => {
  'running': running,
  'waiting': waiting,
  'id': chat.id,
  'hostId': chat.hostId,
  'projectId': chat.projectId,
  'kind': chat.kind.name,
  'parentChatId': chat.parentChatId,
  'rootChatId': chat.rootChatId,
  'depth': chat.depth,
  'originMessageId': chat.originMessageId,
  'title': chat.title,
  'titleSource': chat.titleSource.name,
  'model': chat.model,
  'reasoning': chat.reasoning.name,
  'policyMode': chat.policyMode.name,
  'workspace': chat.workspace,
  'lastPromptTokens': chat.lastPromptTokens,
  'lastCompletionTokens': chat.lastCompletionTokens,
  'contextLength': chat.contextLength,
  'draft': _draftJson(chat.draft),
  'messageEdits': encodeMessageEdits(chat.messageEdits),
  'draftRevision': chat.draftRevision,
  'draftCrdtRevision': chat.draftCrdtRevision,
  'messageEditsRevision': chat.messageEditsRevision,
  'revision': chat.revision,
  'lastReadSeq': chat.lastReadSeq,
  'readRevision': chat.readRevision,
  'lastMessageSeq': chat.lastMessageSeq,
  'unreadCount': chat.unreadCount,
  'createdAt': chat.createdAt.toUtc().toIso8601String(),
  'updatedAt': chat.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> _draftJson(ChatDraft draft) => {
  'text': draft.text,
  'attachments': [
    for (final attachment in draft.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in draft.mentions) mention.toJson()],
};

Map<String, Object?> _messageJson(ChatMessage message) => {
  'id': message.id,
  'chatId': message.chatId,
  'seq': message.seq,
  'role': message.role.name,
  'text': message.text,
  'reasoning': message.reasoning,
  'toolCalls': [
    for (final call in message.toolCalls)
      {'id': call.id, 'name': call.name, 'arguments': call.arguments},
  ],
  'toolCallId': message.toolCallId,
  'attachments': [
    for (final attachment in message.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in message.mentions) mention.toJson()],
  'createdAt': message.createdAt.toUtc().toIso8601String(),
};

Map<String, Object?> _runJson(ToolRun run, {Map<String, Object?>? claim}) => {
  'id': run.id,
  'chatId': run.chatId,
  'messageId': run.messageId,
  'toolName': run.toolName,
  'argsJson': run.argsJson,
  'command': run.command,
  'background': run.background,
  'status': run.status.name,
  'resultError': run.resultError,
  'pid': run.pid,
  'exitCode': run.exitCode,
  'timedOut': run.timedOut,
  'outputText': run.outputText,
  'outputTruncated': run.outputTruncated,
  'resultPreview': run.resultPreview,
  'startedAt': run.startedAt.toUtc().toIso8601String(),
  'finishedAt': run.finishedAt?.toUtc().toIso8601String(),
  'toolCallId': run.toolCallId,
  'pendingCard': run.pendingCard == null ? null : jsonDecode(run.pendingCard!),
  'claim': ?claim,
};

Map<String, Object?> _turnSnapshotJson(TurnSnapshot snapshot) => {
  'text': snapshot.text,
  'reasoning': snapshot.reasoning,
  'isRunning': snapshot.isRunning,
  'paused': snapshot.paused,
  'pauseRequested': snapshot.pauseRequested,
  if (snapshot.recovery != null) 'recovery': snapshot.recovery!.toJson(),
};

Map<String, Object?> _undoJson(ActionUndo action) => {
  'id': action.id,
  'kind': action.kind.name,
  'targetId': action.targetId,
  'title': action.title,
  'createdAt': action.createdAt.toUtc().toIso8601String(),
  'expiresAt': action.expiresAt.toUtc().toIso8601String(),
  if (action.origin != null) 'origin': action.origin!.toJson(),
};

Map<String, Object?> _queueJson(QueuedPrompt item) => {
  'id': item.id,
  'text': item.text,
  'isEvent': item.isEvent,
  'kind': item.kind.name,
  'note': item.note,
  if (item.origin != null) 'origin': item.origin!.toJson(),
  'attachments': [
    for (final attachment in item.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in item.mentions) mention.toJson()],
};

/// Черновик ответа на карточку для JSON.
///
/// [currentSessionId] нужен только для флага `own`: одно и то же событие
/// получают все окна, а подпись «печатает …» показывают лишь те, где пишет
/// кто-то другой. Идентификатор сессии автора наружу не отдаётся.
Map<String, Object?> _interactionDraftJson(
  InteractionDraft draft, {
  String? currentSessionId,
}) => {
  'text': draft.text,
  'revision': draft.revision,
  'authorName': draft.authorDeviceName,
  'authorClientId': draft.authorClientId,
  'own':
      currentSessionId != null &&
      draft.authorSessionId.isNotEmpty &&
      draft.authorSessionId == currentSessionId,
  if (draft.updatedAt != null)
    'updatedAt': draft.updatedAt!.toUtc().toIso8601String(),
};

/// Имя и тело SSE-события черновика карточки.
///
/// У вопроса ключ — `questionId`, у подтверждения — `requestId`: клиент уже
/// знает эти имена по событиям карточек и не должен переводить одно в другое.
(String, Map<String, Object?>) _interactionDraftEvent(
  InteractionDraftChange value, {
  String? currentSessionId,
}) => switch (value.kind) {
  InteractionDraftKind.question => (
    'questionDraftChanged',
    {
      'chatId': value.chatId,
      'questionId': value.cardId,
      'draft': _interactionDraftJson(
        value.draft,
        currentSessionId: currentSessionId,
      ),
    },
  ),
  InteractionDraftKind.approval => (
    'approvalDraftChanged',
    {
      'chatId': value.chatId,
      'requestId': value.cardId,
      'draft': _interactionDraftJson(
        value.draft,
        currentSessionId: currentSessionId,
      ),
    },
  ),
};

Map<String, Object?> _approvalJson(
  ApprovalRequest request, {
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  String? currentSessionId,
}) {
  final policy = approvalPolicy;
  final allowed = request.risk == ApprovalRisk.destructive
      ? policy.allowsDestructiveApprovals
      : policy.allowsApprovals;
  return {
    'id': request.id,
    'chatId': request.chatId,
    'toolName': request.toolName,
    'summary': request.summary,
    'reason': request.reason,
    // Телефон не показывает diff: не тратим его трафик. Старый клиент без
    // манифеста получает поле, как раньше.
    if (capabilities.supportsDiffView) 'diff': request.diff,
    'turnId': request.turnId,
    'permissionKey': request.permissionKey,
    'grantable': request.grantable,
    // Уровень риска нужен интерфейсу, чтобы объяснить, почему кнопок нет.
    // Решение всё равно принимает сервер по живой карточке.
    'risk': request.risk.name,
    // `true` — карточку нельзя подтвердить с этого представления. Причина —
    // сохранённая политика устройства, а не `trusted`: `none` не подтверждает
    // и безопасные действия. Старое поле оставлено для клиентов, которые ещё
    // не знают про политику.
    'requiresApprovalPolicy': !allowed,
    'requiresTrustedDevice':
        request.risk == ApprovalRisk.destructive &&
        !policy.allowsDestructiveApprovals,
    'approvalPolicy': policy.wireName,
    'answerDraft': _interactionDraftJson(
      request.answerDraft,
      currentSessionId: currentSessionId,
    ),
  };
}

Map<String, Object?> _questionJson(
  UserQuestion question, {
  String? currentSessionId,
}) => {
  'id': question.id,
  'chatId': question.chatId,
  'text': question.text,
  'answerDraft': _interactionDraftJson(
    question.answerDraft,
    currentSessionId: currentSessionId,
  ),
};

Map<String, Object?> _editJson(EditFileChangesRequest request) => {
  'id': request.id,
  'chatId': request.chatId,
  'files': [
    for (final file in request.files)
      {'path': file.path, 'kind': file.kind.name},
  ],
  'shellMayHaveChangedFiles': request.shellMayHaveChangedFiles,
  'scheduledTasks': request.scheduledTasks,
};

bool _matchesChat(Object event, String? chatId) {
  // Runtime, файлы моделей, снимок входящих и дайджест после паузы —
  // глобальное состояние, а не событие конкретного чата.
  if (event is ModelRuntimeState ||
      event is LocalModelsState ||
      event is AgentOverview ||
      event is AttentionSnapshot ||
      event is _ClientSessionsChanged ||
      event is _DeviceRequestEvent ||
      event is _NotificationDigestDue) {
    return true;
  }
  final eventChatId = _eventChatId(event);
  return chatId == null || eventChatId == chatId;
}

/// Тяжёлые события открытого чата: их не нужно рассылать во все окна.
///
/// Карточки (`approval`, `question`, `editFileChanges`), завершение хода,
/// удаление чата и `stateChanged` остаются глобальными: они нужны бейджам,
/// уведомлениям и закрытию экрана даже там, где чат не открыт.
bool _isHeavyChatEvent(Object event) =>
    event is AgentTextDelta ||
    event is AgentReasoningDelta ||
    event is AgentMessageAdded ||
    event is AgentTurnSnapshot ||
    event is AgentRunChanged ||
    event is AgentUsageUpdated ||
    event is AgentQueueChanged ||
    // Черновик нужен только экрану, где карточка видна. Остальные окна
    // получат его в снимке чата при открытии, а не потоком на каждый символ.
    event is InteractionDraftChange ||
    // Полное CRDT-состояние и курсоры нужны только открытому черновику.
    // Остальные окна возьмут текст из снимка чата, а курсор им не нужен.
    event is _DraftCrdtChanged ||
    event is _DraftPresenceChanged ||
    event is _DraftPresenceLeft;

String? _eventChatId(Object event) => switch (event) {
  AgentEvent value => value.chatId,
  ApprovalRequest value => value.chatId,
  UserQuestion value => value.chatId,
  EditFileChangesRequest value => value.chatId,
  InteractionResolution value => value.chatId,
  InteractionDraftChange value => value.chatId,
  _ChatChanged value => value.chatId,
  _ChatDeleted value => value.chatId,
  _ChatReadChanged value => value.chatId,
  _DraftChanged value => value.chatId,
  _DraftCrdtChanged value => value.chatId,
  _DraftPresenceChanged value => value.entry.chatId,
  _DraftPresenceLeft value => value.chatId,
  _AttentionDue value => value.chatId,
  _HandoffEvent value => value.chatId,
  _RunClaimChanged value => value.chatId,
  _CompanionEvent value => value.chatId,
  _GuestHandoffEvent value => value.chatId,
  _DeviceRequestEvent value => value.chatId,
  _ => null,
};

/// Относится ли устройство к текущей сессии соединения.
///
/// Событие присутствия одно для всех окон, а флаг `current` у каждого свой.
/// Устройство считается текущим, если хотя бы одна его сессия совпала с
/// fingerprint соединения.
bool _deviceMatchesSession(
  Object? deviceId,
  List<Map<String, Object?>> sessions,
  String? currentSessionFingerprint,
) {
  if (deviceId is! String || currentSessionFingerprint == null) return false;
  for (final session in sessions) {
    if (session['id'] != currentSessionFingerprint) continue;
    final clientId = session['clientId'];
    final fallback = session['deviceId'];
    final key = clientId is String && clientId.isNotEmpty
        ? clientId
        : fallback is String
        ? fallback
        : '';
    return key == deviceId;
  }
  return false;
}

/// Бэкенд, умеющий найти ожидающую карточку по id.
///
/// Проверка риска не должна молча отключаться: без реестра карточек нельзя
/// отличить безопасное действие от опасного, поэтому неподдерживаемый бэкенд
/// отвечает `503`, а не пропускает подтверждение.
///
/// Принимает [Object], а не [AgentApi]: интерфейс поиска необязательный, и
/// статический анализ не должен считать проверку типа заведомо ложной.
/// Вид карточки взаимодействия, решение по которой меняет чат.
///
/// Нужен только серверу: по нему он знает, каким интерфейсом искать чат
/// карточки перед проверкой владельца.
enum _InteractionCard { approval, question, editFileChanges }

ApprovalLookupApi _requireApprovalLookup(Object backend) {
  if (backend is ApprovalLookupApi) return backend;
  throw const AgentApiException(
    HttpStatus.serviceUnavailable,
    'approval_risk_unavailable',
    'the agent cannot report pending approval risk',
  );
}

/// Владеет ли этот экран терминалом запуска.
///
/// Сравнение через `==` с nullable fingerprint опасно: у соединения без сессии
/// обе стороны `null`, и свободный терминал выглядел бы занятым этим экраном.
/// Поэтому отсутствие сессии всегда даёт `false`.
bool _ownedBySession(RunControlOwner? owner, String? fingerprint) =>
    fingerprint != null && owner?.sessionFingerprint == fingerprint;

/// Ждёт ли передачу именно этот экран.
bool _requestedBySession(
  List<RunControlRequester> requests,
  String? fingerprint,
) =>
    fingerprint != null &&
    requests.any((request) => request.sessionFingerprint == fingerprint);

(String, Map<String, Object?>) _event(
  Object event, {
  String? currentSessionFingerprint,
  String? currentSessionId,
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  bool supportsUndo = false,
}) => switch (event) {
  AgentTurnStarted value => ('turnStarted', {'chatId': value.chatId}),
  AgentPauseChanged value => (
    'pauseChanged',
    {'chatId': value.chatId, 'requested': value.requested},
  ),
  AgentTurnFinished value => (
    'turnFinished',
    {
      'chatId': value.chatId,
      'end': value.end.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  AgentMessageAdded value => (
    'messageAdded',
    {'chatId': value.chatId, 'message': _messageJson(value.message)},
  ),
  AgentTextDelta value => (
    'textDelta',
    {'chatId': value.chatId, 'text': value.text, 'reset': value.reset},
  ),
  AgentReasoningDelta value => (
    'reasoningDelta',
    {'chatId': value.chatId, 'text': value.text, 'reset': value.reset},
  ),
  AgentTurnSnapshot value => (
    'turnSnapshot',
    {
      'chatId': value.chatId,
      'text': value.text,
      'reasoning': value.reasoning,
      'isRunning': value.isRunning,
      'paused': value.paused,
      'pauseRequested': value.pauseRequested,
      if (value.recovery != null) 'recovery': value.recovery!.toJson(),
    },
  ),
  AgentRunChanged value => (
    'runChanged',
    {'chatId': value.chatId, 'run': _runJson(value.run)},
  ),
  _RunChanged value => (
    'runChanged',
    {
      'chatId': value.chatId,
      'run': _runJson(
        value.run,
        claim: value.claim?.toJson(
          ownedByCurrent: _ownedBySession(
            value.claim?.owner,
            currentSessionFingerprint,
          ),
          requestedByCurrent: _requestedBySession(
            value.claim?.requests ?? const [],
            currentSessionFingerprint,
          ),
        ),
      ),
    },
  ),
  AgentQueueChanged value => (
    'queueChanged',
    {
      'chatId': value.chatId,
      'size': value.size,
      'queueRevision': value.revision,
      'items': [for (final item in value.queue) _queueJson(item)],
    },
  ),
  AgentFailureRaised value => (
    'failure',
    {'chatId': value.chatId, 'message': value.failure.message},
  ),
  AgentTrustNeeded value => (
    'trustNeeded',
    {'chatId': value.chatId, 'workspace': value.workspace},
  ),
  AgentUsageUpdated value => (
    'usage',
    {
      'chatId': value.chatId,
      'promptTokens': value.promptTokens,
      'limit': value.limit,
      'estimated': value.estimated,
      'contextWindowKnown': value.contextWindowKnown,
      'dailyCostUsd': value.dailyCostUsd,
      'dailyBudgetUsd': value.dailyBudgetUsd,
    },
  ),
  AgentStateChanged value => ('stateChanged', {'chatId': value.chatId}),
  AgentChatDeleted value => ('chatDeleted', {'chatId': value.chatId}),
  ApprovalRequest value => (
    'approval',
    _approvalJson(
      value,
      capabilities: capabilities,
      approvalPolicy: approvalPolicy,
      currentSessionId: currentSessionId,
    ),
  ),
  UserQuestion value => (
    'question',
    _questionJson(value, currentSessionId: currentSessionId),
  ),
  EditFileChangesRequest value => ('editFileChanges', _editJson(value)),
  InteractionDraftChange value => _interactionDraftEvent(
    value,
    currentSessionId: currentSessionId,
  ),
  ApprovalResolved value => (
    'approvalResolved',
    {
      'chatId': value.chatId,
      'requestId': value.requestId,
      if (value.action != null) 'action': value.action!.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  QuestionResolved value => (
    'questionResolved',
    {
      'chatId': value.chatId,
      'questionId': value.questionId,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  EditFileChangesResolved value => (
    'editFileChangesResolved',
    {
      'chatId': value.chatId,
      'requestId': value.requestId,
      if (value.choice != null) 'choice': value.choice!.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  ModelRuntimeState value => ('modelRuntime', {'runtime': value.toJson()}),
  LocalModelsState value => ('localModels', value.toJson()),
  _ChatChanged value => ('chatChanged', {'chatId': value.chatId}),
  _ChatDeleted value => ('chatDeleted', {'chatId': value.chatId}),
  _ChatReadChanged value => (
    'chatReadChanged',
    {
      'chatId': value.chatId,
      'lastReadSeq': value.lastReadSeq,
      'lastMessageSeq': value.lastMessageSeq,
      'unreadCount': value.unreadCount,
      'readRevision': value.readRevision,
    },
  ),
  _ClientSessionsChanged value => (
    'clientSessionsChanged',
    {
      'currentSessionId': currentSessionFingerprint,
      'presenceRevision': value.revision,
      'supportsControl': true,
      'supportsHandoff': true,
      'supportsWorkspace': true,
      'supportsFollow': true,
      'supportsMonitor': true,
      'supportsApprovalPolicy': true,
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      'supportsSseReplay': true,
      'supportsUndo': supportsUndo,
      'supportsRunControl': true,
      'supportsDeviceRequests': true,
      'controlDeviceKey': value.controlDeviceKey,
      'trustRequired': value.trustRequired,
      'trustRevision': value.trustRevision,
      'trustDegraded': value.trustDegraded,
      'recoveryKeySet': value.recoveryKeySet,
      'canPairCurrentDevice':
          value.canPairCurrentDevice[currentSessionFingerprint] ?? false,
      'sessions': [
        for (final session in value.sessions)
          {...session, 'current': session['id'] == currentSessionFingerprint},
      ],
      // Устройства приходят тем же снимком, чтобы переименование и последняя
      // активность не требовали отдельного запроса на каждое окно.
      'devices': [
        for (final device in value.devices)
          {
            ...device,
            'current': _deviceMatchesSession(
              device['id'],
              value.sessions,
              currentSessionFingerprint,
            ),
          },
      ],
    },
  ),
  AgentOverview value => ('agentOverviewChanged', _agentOverviewJson(value)),
  AttentionSnapshot value => (
    'chatStatusChanged',
    // `own` считается для соединения: без него подпись «печатает …» в снимке
    // показывала бы пользователю собственное изменение.
    _attentionJson(
      value,
      capabilities: capabilities,
      approvalPolicy: approvalPolicy,
      currentSessionId: currentSessionId,
    ),
  ),
  _UndoChanged value => (
    'undoChanged',
    {
      'windowSeconds': actionUndoWindow.inSeconds,
      'actions': [for (final action in value.actions) _undoJson(action)],
    },
  ),
  _AttentionDue value => ('attentionDue', _attentionDueJson(value.chatId)),
  _NotificationDigestDue value => (
    'notificationDigestDue',
    _attentionDigestJson(value.digest),
  ),
  _StateChanged value => ('stateAreaChanged', {'area': value.area}),
  _DraftChanged value => (
    'draftChanged',
    {'chatId': value.chatId, 'revision': value.revision},
  ),
  _DraftCrdtChanged value => (
    'draftCrdtChanged',
    {
      'chatId': value.chatId,
      'revision': value.revision,
      'draftRevision': value.draftRevision,
      'state': value.state.toJson(),
    },
  ),
  _DraftPresenceChanged value => (
    'draftPresenceChanged',
    {
      'chatId': value.entry.chatId,
      // Сырой id сессии — секрет: по нему можно выдать себя за другое окно.
      // Наружу уходит только fingerprint, как и в списке сессий.
      'sessionId': ApiAccessLog.fingerprint(value.entry.sessionId),
      'deviceName': value.entry.deviceName,
      'offset': value.entry.offset,
      if (value.entry.selectionEnd != null)
        'selectionEnd': value.entry.selectionEnd,
      'updatedAt': value.entry.updatedAt.toUtc().toIso8601String(),
      // own считается по сырому id сессии на сервере; клиент получает только
      // флаг и fingerprint для ключа, поэтому подделать «свой» курсор нельзя.
      'own': value.entry.sessionId == currentSessionId,
    },
  ),
  _DraftPresenceLeft value => (
    'draftPresenceLeft',
    {
      'chatId': value.chatId,
      'sessionId': ApiAccessLog.fingerprint(value.sessionId),
    },
  ),
  _DevicePaired value => (
    'devicePaired',
    {
      'pairingId': value.pairingId,
      'deviceId': value.deviceId,
      'deviceName': value.deviceName,
      'trustedAt': value.trustedAt.toUtc().toIso8601String(),
    },
  ),
  _CompanionEvent value => (value.name, value.data),
  _GuestHandoffEvent value => (value.name, value.data),
  _DeviceRequestEvent value => switch (value.name) {
    'deviceRequested' => ('deviceRequested', value.data),
    'deviceRequestResolved' => ('deviceRequestResolved', value.data),
    final name => (name, value.data),
  },
  _HandoffEvent value => (
    value.name,
    value.name == 'handoffAccepted'
        ? {
            ...value.data,
            // Признаки считаются для конкретного соединения: событие одно на
            // всех, а целевой экран у каждого свой.
            'byCurrentSession':
                value.data['toSessionId'] == currentSessionFingerprint,
            // Снимать передачу может только участник: источник или владелец.
            'canRelease':
                value.data['toSessionId'] == currentSessionFingerprint ||
                value.data['fromSessionId'] == currentSessionFingerprint,
          }
        : value.data,
  ),
  _RunClaimChanged value => (
    'runClaimChanged',
    {
      'chatId': value.chatId,
      'runId': value.runId,
      'reason': value.reason,
      'claim': value.claim.toJson(
        ownedByCurrent: _ownedBySession(
          value.claim.owner,
          currentSessionFingerprint,
        ),
        requestedByCurrent: _requestedBySession(
          value.claim.requests,
          currentSessionFingerprint,
        ),
      ),
    },
  ),
  _ => ('unknown', {'type': event.runtimeType.toString()}),
};

final class _ChatChanged {
  const _ChatChanged(this.chatId);

  final String chatId;
}

/// Чат удалён. Отдельный тип, а не признак в `_ChatChanged`: клиент не должен
/// перечитывать запись, которой уже нет, и показывать бесконечную загрузку.
final class _ChatDeleted {
  const _ChatDeleted(this.chatId);

  final String chatId;
}

/// Курсор прочтения сдвинулся. Событие несёт готовый счётчик, чтобы окна
/// могли обновить бейдж, не дожидаясь перечитывания списка.
final class _ChatReadChanged {
  const _ChatReadChanged(
    this.chatId, {
    required this.lastReadSeq,
    required this.lastMessageSeq,
    required this.unreadCount,
    required this.readRevision,
  });

  final String chatId;
  final int lastReadSeq;
  final int lastMessageSeq;
  final int unreadCount;
  final int readRevision;
}

/// Снимок присутствия вместе с событием: окнам не нужен отдельный GET.
///
/// `current` выставляется при отправке конкретному соединению, потому что
/// одно и то же событие получают все клиенты, а «текущая» сессия у каждого
/// своя.
final class _ClientSessionsChanged {
  const _ClientSessionsChanged(
    this.sessions,
    this.revision,
    this.devices, {
    required this.trustRequired,
    required this.trustRevision,
    required this.trustDegraded,
    required this.recoveryKeySet,
    required this.canPairCurrentDevice,
    this.controlDeviceKey,
  });

  final List<Map<String, Object?>> sessions;
  final int revision;
  final List<Map<String, Object?>> devices;

  /// Выбранное вручную основное устройство или null.
  final String? controlDeviceKey;
  final bool trustRequired;
  final int trustRevision;
  final bool trustDegraded;
  final bool recoveryKeySet;

  /// Доступность самопарения по fingerprint сессии.
  ///
  /// Событие одно на всех, а возможность зависит от того, можно ли ещё
  /// поставить первый ключ: только до включения требования.
  final Map<String, bool> canPairCurrentDevice;
}

final class _StateChanged {
  const _StateChanged(this.area);

  final String area;
}

/// Журнал undo изменился.
///
/// Событие несёт весь короткий список, а не один id: окно на другом
/// устройстве должно одновременно убрать отменённое действие и не показать
/// уже истёкшее. Размер журнала ограничен окном, поэтому снимок дешёвый.
final class _UndoChanged {
  const _UndoChanged(this.actions);

  final List<ActionUndo> actions;
}

/// Одноразовый код успешно погашен.
///
/// Событие нужно устройству, которое показало код: оно меняет диалог на
/// «устройство сопряжено», не дожидаясь закрытия окна.
final class _DevicePaired {
  const _DevicePaired({
    required this.pairingId,
    required this.deviceId,
    required this.deviceName,
    required this.trustedAt,
  });

  final String pairingId;
  final String deviceId;
  final String deviceName;
  final DateTime trustedAt;
}

/// Событие окна загрузки с телефона.
///
/// Доставляется только представлению, которое открыло окно: остальные окна
/// не должны показывать чужой QR или чужой прогресс.
final class _CompanionEvent {
  const _CompanionEvent({
    required this.name,
    required this.chatId,
    required this.targetSessionId,
    required this.data,
  });

  final String name;
  final String chatId;
  final String targetSessionId;
  final Map<String, Object?> data;
}

/// Событие гостевой ссылки на чат.
///
/// Доставляется только представлению, которое открыло QR: остальные окна не
/// должны знать, что пользователь показывает чат на чужом экране.
final class _GuestHandoffEvent {
  const _GuestHandoffEvent({
    required this.name,
    required this.chatId,
    required this.targetSessionId,
    required this.data,
  });

  final String name;
  final String chatId;
  final String targetSessionId;
  final Map<String, Object?> data;
}

/// Итог изменения черновика компаньоном.
final class _CompanionDraftMutation {
  const _CompanionDraftMutation({
    required this.revision,
    required this.attachments,
  });

  final int revision;
  final int attachments;
}

/// Внутреннее событие handoff.
///
/// Данные уже собраны в JSON: сервер различает снимок и событие только
/// адресацией, а клиенту нужны одни и те же поля. [targetSessionId] — сырой
/// id представления; в SSE он не попадает, по нему только фильтруется доставка.
final class _HandoffEvent {
  const _HandoffEvent({
    required this.name,
    required this.chatId,
    required this.data,
    this.targetSessionId,
  });

  final String name;
  final String chatId;
  final Map<String, Object?> data;
  final String? targetSessionId;
}

/// Запрос агента к конкретному устройству.
///
/// В отличие от handoff адресован не представлению, а устройству: карточку
/// может показать любое его окно, и reload не должен терять запрос. Поэтому
/// доставка сравнивает ключ устройства, а не `sessionId`.
final class _DeviceRequestEvent {
  const _DeviceRequestEvent({
    required this.name,
    required this.requestId,
    required this.targetDeviceKey,
    required this.data,
    this.chatId,
  });

  final String name;
  final String requestId;
  final String targetDeviceKey;
  final Map<String, Object?> data;
  final String? chatId;
}

/// Запуск изменился, вместе с текущим lease терминала.
///
/// Событие собирается в момент отправки, а не в модели агента: lease живёт в
/// сервере, и агент о нём не знает.
final class _RunChanged {
  const _RunChanged(this.chatId, this.run, this.claim);

  final String chatId;
  final ToolRun run;
  final RunControlState? claim;
}

/// Терминал запуска сменил владельца, получил запрос или освободился.
///
/// [claim] собран без текущего соединения. При отправке сервер добавляет
/// признаки «мой экран», потому что одно событие получают все окна.
///
/// Событие лёгкое и приходит всем экранам: запрос на подписку к тяжёлым
/// событиям чата мог ещё не дойти, а экран с устаревшей подписью
/// «Управление на …» показал бы ввод там, где сервер его уже отклоняет.
final class _RunClaimChanged {
  const _RunClaimChanged({
    required this.chatId,
    required this.runId,
    required this.claim,
    required this.reason,
  });

  final String chatId;
  final String runId;
  final RunControlState claim;
  final String reason;
}

final class _DraftChanged {
  const _DraftChanged(this.chatId, this.revision);
  final String chatId;
  final int revision;
}

/// Текст общего черновика слился с новыми символами.
///
/// Событие несёт полное состояние, а не дельту: состояние черновика мало, а
/// полный снимок делает повтор и пропущенный кадр безопасными. Клиент может
/// применить его поверх своего документа без проверки ревизии.
final class _DraftCrdtChanged {
  const _DraftCrdtChanged({
    required this.chatId,
    required this.revision,
    required this.draftRevision,
    required this.state,
  });

  final String chatId;
  final int revision;

  /// Ревизия материализованного текста, с которой пришло состояние.
  ///
  /// Клиенту она нужна для следующего сохранения вложений: иначе правка
  /// текста на другом экране выглядела бы конфликтом вложений.
  final int draftRevision;

  final DraftCrdtState state;
}

/// Курсор другого окна сдвинулся.
final class _DraftPresenceChanged {
  const _DraftPresenceChanged(this.entry);

  final DraftPresenceEntry entry;
}

/// Окно больше не показывает черновик.
final class _DraftPresenceLeft {
  const _DraftPresenceLeft({required this.chatId, required this.sessionId});

  final String chatId;
  final String sessionId;
}

/// Наступил срок «напомнить позже». Отдельный тип, потому что поток сервиса
/// внимания отдаёт только id чата, а SSE нужно и имя события, и фильтр по
/// открытому чату.
final class _AttentionDue {
  const _AttentionDue(this.chatId);

  final String chatId;
}

/// Дайджест после окончания общей паузы уведомлений.
///
/// Отдельный тип, а не часть снимка входящих: снимок уже показывает снятую
/// паузу, а это событие объясняет, что накопилось, и позволяет показать одно
/// уведомление вместо пачки запоздавших.
final class _NotificationDigestDue {
  const _NotificationDigestDue(this.digest);

  final AttentionDigest digest;
}

/// Накопленная дельта ответа до ближайшего flush.
final class _PendingDelta {
  _PendingDelta(this.seq, this.event, this.chatId, this.reset, this.text);

  /// Номер первой дельты пачки: по нему клиент продолжит журнал после обрыва.
  final int seq;

  /// Имя SSE-события: `textDelta` или `reasoningDelta`.
  final String event;
  final String chatId;
  final bool reset;
  final StringBuffer text;
}
