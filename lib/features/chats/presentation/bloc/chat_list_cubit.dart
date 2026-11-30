import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/settings/chat_anchor_store.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/device_request_api.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/logging/app_log.dart';

class ChatListState extends Equatable {
  const ChatListState({
    this.chats = const [],
    this.hosts = const [],
    this.sessions = const [],
    this.runningIds = const {},
    this.waitingIds = const {},
    this.attention = AttentionSnapshot.empty,
    this.attentionLoading = false,
    this.attentionError,
    this.attentionSupported = true,
    this.snoozeSupported = false,
    this.pauseSupported = false,
    this.digest,
    this.incomingHandoffs = const [],
    this.handoffOwners = const {},
    this.incomingDeviceRequests = const [],
  });

  final List<Chat> chats;
  final List<Host> hosts;

  /// Клиентские сессии этого экземпляра агента, включая текущую.
  ///
  /// Список приходит с сервера: встроенный агент всегда отдаёт пустой, а
  /// подключённый демон — все окна и устройства, которые ещё живы.
  final List<ClientSessionView> sessions;

  /// Манифест текущего экрана из снимка присутствия.
  ///
  /// `null` — встроенный агент, старый сервер или сессия ещё не пришла:
  /// вызывающий берёт платформенный манифест, как раньше. Живой снимок важнее
  /// статичного: разрешение на камеру или потеря кнопок меняют возможности без
  /// перезагрузки.
  DeviceCapabilities? get currentCapabilities {
    for (final session in sessions) {
      if (session.current) return session.capabilities;
    }
    return null;
  }

  /// Чаты с идущим ходом агента.
  final Set<String> runningIds;

  /// Чаты, где агент ждёт approve или ответа пользователя.
  final Set<String> waitingIds;

  /// Входящие: решения, проблемы хода и непрочитанное.
  final AttentionSnapshot attention;

  /// Входящие читаются впервые. Нужно экрану, чтобы не показывать пустоту
  /// до первого ответа.
  final bool attentionLoading;

  /// Текст ошибки чтения входящих. Список чатов продолжает работать: новый
  /// сервер может не поддерживать маршрут, и это не повод ломать навигацию.
  final String? attentionError;

  /// Поддерживает ли подключённый агент входящие. false — старый сервер без
  /// `GET /attention`; экран показывает пояснение вместо пустого списка.
  final bool attentionSupported;

  /// Поддерживает ли подключённый агент отложенные напоминания. false —
  /// старый сервер без маршрута `PUT /attention/{chatId}/snooze` или снимок
  /// входящих ещё не показал поле `snoozed`: меню «Напомнить позже» не
  /// показывается, остальное работает как раньше.
  final bool snoozeSupported;

  /// Поддерживает ли подключённый агент общую паузу уведомлений. false —
  /// старый сервер без маршрута или снимок ещё не показал поле `pause`.
  final bool pauseSupported;

  /// Дайджест «пока вас не было». Null — сводка ещё не запрошена или сервер
  /// её не поддерживает; пустой объект скрывает карточку.
  final AttentionDigest? digest;

  /// Входящие запросы handoff, которые ждут решения этого экрана.
  ///
  /// Оболочка показывает первый из них баннером. Список, а не одно поле:
  /// пользователь мог отправить чат с другого экрана несколько раз, и
  /// потерять запрос из-за второго было бы неправильно. Владельца открытого
  /// чата держит `ChatBloc`: решение «только для чтения» принимает экран чата,
  /// а не список.
  final List<ClientHandoffRequestView> incomingHandoffs;

  /// Чаты, управление которыми передано другому экрану: `chatId` → владелец.
  ///
  /// Нужны «Входящим»: список решений общий для всех чатов, и карточка
  /// переданного чата должна сказать, что решение примет другой экран, а не
  /// предлагать действие, которое сервер отклонит.
  final Map<String, ClientHandoffOwnerView> handoffOwners;

  /// Первый входящий запрос для баннера.
  ClientHandoffRequestView? get incomingHandoff =>
      incomingHandoffs.isEmpty ? null : incomingHandoffs.first;

  /// Запросы агента к этому устройству, которые ждут решения.
  ///
  /// Оболочка показывает первый карточкой, как handoff: агент может попросить
  /// открыть diff или подтвердить действие, пока пользователь смотрит другой
  /// раздел. Запрос адресован устройству, поэтому его видит любое его окно.
  final List<DeviceRequestView> incomingDeviceRequests;

  /// Первый запрос агента к устройству для карточки оболочки.
  DeviceRequestView? get incomingDeviceRequest =>
      incomingDeviceRequests.isEmpty ? null : incomingDeviceRequests.first;

  /// Владелец [chatId] или `null`, если чат никому не передан.
  ClientHandoffOwnerView? handoffOwnerOf(String chatId) =>
      handoffOwners[chatId];

  /// Сколько решений ждёт пользователя. Бейдж навигации считает их, а не
  /// непрочитанные сообщения.
  int get actionableCount => attention.actionableCount;

  /// Непрочитанное по всем чатам — число для бейджа приложения и вкладки.
  ///
  /// Новый сервер присылает готовую сумму в снимке входящих, поэтому все
  /// устройства показывают одно число и прочтение на телефоне сразу
  /// уменьшает бейдж на десктопе. Старый сервер такого поля не отдаёт:
  /// тогда сумма считается по уже загруженному списку чатов.
  int get unreadCount =>
      attention.unreadTotal ??
      chats.fold(0, (sum, chat) => sum + chat.unreadCount);

  /// Другие онлайн-экраны, у которых открыт [chatId].
  ///
  /// Текущая сессия не считается: значок в строке означает соседа, а не
  /// собственный экран. Сессии без открытого чата сюда не попадают.
  List<ClientSessionView> viewersOf(String chatId) => [
    for (final session in sessions)
      if (!session.current && session.online && session.activeChatId == chatId)
        session,
  ];

  /// Другие онлайн-экраны без текущего. Нужны для общего индикатора в панели.
  List<ClientSessionView> get otherOnlineSessions => [
    for (final session in sessions)
      if (!session.current && session.online) session,
  ];

  ChatListState copyWith({
    List<Chat>? chats,
    List<Host>? hosts,
    List<ClientSessionView>? sessions,
    Set<String>? runningIds,
    Set<String>? waitingIds,
    AttentionSnapshot? attention,
    bool? attentionLoading,
    String? attentionError,
    bool clearAttentionError = false,
    bool? attentionSupported,
    bool? snoozeSupported,
    bool? pauseSupported,
    AttentionDigest? digest,
    bool clearDigest = false,
    List<ClientHandoffRequestView>? incomingHandoffs,
    Map<String, ClientHandoffOwnerView>? handoffOwners,
    List<DeviceRequestView>? incomingDeviceRequests,
  }) => ChatListState(
    chats: chats ?? this.chats,
    hosts: hosts ?? this.hosts,
    sessions: sessions ?? this.sessions,
    runningIds: runningIds ?? this.runningIds,
    waitingIds: waitingIds ?? this.waitingIds,
    attention: attention ?? this.attention,
    attentionLoading: attentionLoading ?? this.attentionLoading,
    attentionError: clearAttentionError
        ? null
        : (attentionError ?? this.attentionError),
    attentionSupported: attentionSupported ?? this.attentionSupported,
    snoozeSupported: snoozeSupported ?? this.snoozeSupported,
    pauseSupported: pauseSupported ?? this.pauseSupported,
    digest: clearDigest ? null : (digest ?? this.digest),
    incomingHandoffs: incomingHandoffs ?? this.incomingHandoffs,
    handoffOwners: handoffOwners ?? this.handoffOwners,
    incomingDeviceRequests:
        incomingDeviceRequests ?? this.incomingDeviceRequests,
  );

  @override
  List<Object?> get props => [
    chats,
    hosts,
    sessions,
    runningIds,
    waitingIds,
    attention,
    attentionLoading,
    attentionError,
    attentionSupported,
    snoozeSupported,
    pauseSupported,
    digest,
    incomingHandoffs,
    handoffOwners,
    incomingDeviceRequests,
  ];
}

/// Хосты, прочитанные при старте: список нового чата и композер получают их в первом кадре.
class StartupHosts {
  const StartupHosts(this.value);

  final List<Host> value;
}

class ChatListCubit extends Cubit<ChatListState> {
  ChatListCubit(
    this._api,
    this._drafts, {
    List<Host> initialHosts = const [],
    this.chatApi,
    this._settings,
    this.outbox,
    this.outboxProfile = ChatOutbox.defaultProfile,
  }) : super(ChatListState(hosts: initialHosts)) {
    _chatsSub = _api.watchChats().listen((chats) {
      emit(state.copyWith(chats: chats));
      _refreshActivity();
    }, onError: (Object _) => _clear());
    _hostsSub = _api.watchHosts().listen(
      (hosts) => emit(state.copyWith(hosts: hosts)),
      onError: (Object _) => _clear(),
    );
    // Текстовые дельты приходят на каждый токен: на них активность не меняется, пересчёт не нужен.
    _activitySub = _api.events
        .where(
          (event) =>
              event is AgentTurnStarted ||
              event is AgentTurnFinished ||
              event is AgentTurnSnapshot ||
              event is AgentRunChanged,
        )
        .listen((_) => _refreshActivity());
    _approvalSub = _api.approvals.listen((_) => _refreshActivity());
    _questionSub = _api.questions.listen((_) => _refreshActivity());
    final Object api = _api;
    final interactions = api is InteractionEventsApi ? api : null;
    _resolutionSub = interactions?.resolutions.listen(
      (_) => _refreshActivity(),
    );
    final presence = api is ClientSessionApi ? api : null;
    _presenceSub = presence?.clientSessions.listen(_onSessions);
    if (presence != null) unawaited(_refreshSessions(presence));
    // Handoff — транзакция, поэтому запросы приходят снимком и событиями.
    // Снимок читается сразу: если приложение перезапустили, пока другой экран
    // ждал подтверждения, событие уже потеряно.
    final handoffs = api is ClientHandoffApi ? api : null;
    _handoffApi = handoffs;
    _handoffSub = handoffs?.handoffEvents.listen(_onHandoffEvent);
    if (handoffs != null) unawaited(refreshHandoffs());
    // Запрос агента к устройству — тоже транзакция с карточкой. Снимок
    // читается сразу: событие могло прийти, пока экран был закрыт.
    final deviceRequests = api is ClientDeviceRequestsApi ? api : null;
    _deviceRequestsApi = deviceRequests;
    _deviceRequestSub = deviceRequests?.deviceRequestEvents.listen(
      _onDeviceRequestEvent,
    );
    if (deviceRequests != null) unawaited(refreshDeviceRequests());
    _attentionApi = api is AttentionApi ? api : null;
    _digestApi = api is AttentionDigestApi ? api : null;
    _snoozeApi = api is AttentionSnoozeApi ? api : null;
    _pauseApi = api is AttentionPauseApi ? api : null;
    emit(
      state.copyWith(
        snoozeSupported: _supportsSnooze,
        pauseSupported: _supportsPause,
      ),
    );
    if (_attentionApi == null) {
      emit(state.copyWith(attentionSupported: false));
    }
    _attentionSub = _attentionApi?.attentionChanges.listen(_onAttention);
    // После обрыва SSE часть событий внимания потеряна. Снимок небольшой,
    // поэтому перечитываем его при восстановлении, а не строим replay.
    final reconnect = api is ChatReconnectApi ? api : null;
    _reconnectSub = reconnect?.reconnects.listen((_) {
      // После перезапуска сервера ревизия начинается заново: явное
      // перечитывание должно принять снимок, даже если номер меньше.
      unawaited(refreshAttention(force: true));
      _handoffRevision = -1;
      unawaited(refreshHandoffs(force: true));
      _deviceRequestRevision = -1;
      unawaited(refreshDeviceRequests(force: true));
      unawaited(_flushOutbox());
    });
    _statusSub = _api.statusChanges.listen((status) {
      // При потере сервера не показываем устаревший список как живой. Если
      // транспорт умеет продолжить журнал, короткий обрыв не повод очищать
      // экран: пропущенное придёт повтором, а снимок понадобится только после
      // `reset` — его запросит обычная сверка при возвращении online.
      final resumable = switch (_api) {
        final StreamResumeApi resume => resume.canResumeStream,
        _ => false,
      };
      if (status == AgentStatus.offline && !isClosed && !resumable) {
        emit(
          ChatListState(
            attentionSupported: state.attentionSupported,
            snoozeSupported: state.snoozeSupported,
            pauseSupported: state.pauseSupported,
          ),
        );
      } else if (status == AgentStatus.online) {
        unawaited(refreshAttention(force: true));
        _handoffRevision = -1;
        unawaited(refreshHandoffs(force: true));
        _deviceRequestRevision = -1;
        unawaited(refreshDeviceRequests(force: true));
        unawaited(_flushOutbox());
      }
    });
    _refreshActivity();
    if (_attentionApi != null) unawaited(refreshAttention(force: true));
    // Устройство могло запустить приложение уже онлайн: очередь, сохранённая
    // прошлым сеансом, должна уйти без ожидания первого обрыва связи.
    if (_api.status == AgentStatus.online) unawaited(_flushOutbox());
  }

  final AgentApi _api;
  final ChatDraftStore _drafts;

  /// Локальные настройки клиента: подсказка имени текущего устройства.
  ///
  /// Null в тестах и сценариях без платформенного хранилища. Ошибка чтения
  /// или записи не мешает переименованию на сервере.
  final ClientSettings? _settings;

  /// Локальная позиция ленты по чатам на этом устройстве.
  ///
  /// Список экранов может начать handoff, когда чат открыт в неактивной
  /// вкладке: якорь берётся из общего хранилища, а не только из `ChatBloc`,
  /// которого на этом экране может не быть. Экземпляр общий с блоком чата
  /// для тех же настроек. Null без платформенного хранилища — передача
  /// работает как раньше.
  late final ChatAnchorStore? _anchors = _settings == null
      ? null
      : ChatAnchorStore(_settings);

  /// API чата нужен только для продолжения хода из входящих. Может быть null
  /// в тестовой раскладке, где список чатов собирается без экрана чата.
  final ChatApi? chatApi;

  /// Очередь отложенных действий устройства. Список чатов живёт всё время,
  /// пока открыт профиль, поэтому именно он отправляет накопленное после
  /// восстановления связи, даже если чат не открыт.
  final ChatOutbox? outbox;
  final String outboxProfile;
  AttentionApi? _attentionApi;
  AttentionDigestApi? _digestApi;
  AttentionSnoozeApi? _snoozeApi;
  AttentionPauseApi? _pauseApi;
  Future<void>? _digestInFlight;

  /// Поколение карточки: растёт при каждом скрытии. Ответ на запрос, начатый
  /// до скрытия, не должен вернуть уже убранную карточку.
  var _digestGeneration = 0;

  /// Поколение, для которого сейчас выполняется [_digestInFlight].
  var _digestRequestGeneration = 0;

  /// События входящих пришли, пока запрос дайджеста был в полёте.
  var _digestDirty = false;

  late final StreamSubscription<List<Chat>> _chatsSub;
  late final StreamSubscription<List<Host>> _hostsSub;
  late final StreamSubscription<AgentEvent> _activitySub;
  late final StreamSubscription<ApprovalRequest> _approvalSub;
  late final StreamSubscription<UserQuestion> _questionSub;
  StreamSubscription<InteractionResolution>? _resolutionSub;
  late final StreamSubscription<AgentStatus> _statusSub;
  StreamSubscription<List<ClientSessionView>>? _presenceSub;
  ClientHandoffApi? _handoffApi;
  StreamSubscription<ClientHandoffEvent>? _handoffSub;
  ClientDeviceRequestsApi? _deviceRequestsApi;
  StreamSubscription<DeviceRequestEvent>? _deviceRequestSub;
  StreamSubscription<AttentionSnapshot>? _attentionSub;
  StreamSubscription<void>? _reconnectSub;

  /// Ревизия снимка handoff. События и ответы приходят вперемешку: устаревший
  /// снимок не должен вернуть уже принятый запрос.
  int _handoffRevision = -1;

  /// Ревизия снимка запросов к устройству. События и HTTP-ответы приходят
  /// вперемешку: устаревший снимок не должен вернуть закрытую карточку.
  int _deviceRequestRevision = -1;

  /// Последняя ревизия манифеста текущего экрана.
  ///
  /// По её смене «Входящие» перечитывают снимок: сервер мог прислать diff
  /// только после появления `diffView` или убрать действия после потери
  /// `approvalActions`. Null — снимка ещё не было: первый снимок не должен
  /// вызывать лишний запрос поверх начальной загрузки.
  int? _capabilitiesRevision;

  void _clear() {
    if (!isClosed) {
      emit(
        ChatListState(
          attentionSupported: state.attentionSupported,
          snoozeSupported: state.snoozeSupported,
          pauseSupported: state.pauseSupported,
        ),
      );
    }
  }

  /// Поддержка откладывания подключённым агентом прямо сейчас.
  ///
  /// У удалённого сервера возможность известна только после первого снимка
  /// входящих; до него действие скрыто, чтобы не обещать несуществующий
  /// маршрут. Без входящих откладывать тоже нечего.
  bool get _supportsSnooze =>
      _attentionApi != null && (_snoozeApi?.supportsSnooze ?? false);

  /// Поддержка общей паузы подключённым агентом прямо сейчас.
  bool get _supportsPause =>
      _attentionApi != null && (_pauseApi?.supportsPause ?? false);

  /// Приводит флаг в состоянии к текущей возможности агента.
  void _syncSnoozeSupport() {
    if (isClosed) return;
    final supported = _supportsSnooze;
    if (state.snoozeSupported == supported) return;
    emit(state.copyWith(snoozeSupported: supported));
  }

  /// Приводит флаг паузы в состоянии к текущей возможности агента.
  void _syncPauseSupport() {
    if (isClosed) return;
    final supported = _supportsPause;
    if (state.pauseSupported == supported) return;
    emit(state.copyWith(pauseSupported: supported));
  }

  /// Снимок присутствия пришёл с сервера: обновляем значки в списке чатов
  /// и общий счётчик других экранов. Ошибка начального чтения не критична:
  /// следующее событие присутствия повторит попытку.
  void _onSessions(List<ClientSessionView> sessions) {
    if (isClosed) return;
    final previous = _capabilitiesRevision;
    for (final session in sessions) {
      if (session.current) {
        _capabilitiesRevision = session.capabilitiesRevision;
        break;
      }
    }
    emit(state.copyWith(sessions: sessions));
    // Открытые карточки должны получить diff после появления `diffView` и
    // перестать предлагать действия после потери `approvalActions`. Снимок
    // входящих — единственный источник их полей, поэтому перечитываем его, а
    // не ждём следующего события внимания. Первый снимок пропускаем: начальная
    // загрузка уже запросила входящие после рукопожатия.
    if (previous != null &&
        _capabilitiesRevision != previous &&
        _attentionApi != null) {
      unawaited(refreshAttention(force: true));
    }
  }

  Future<void> _refreshSessions(ClientSessionApi presence) async {
    try {
      await presence.refreshClientSessions();
    } on Object {
      // Присутствие не мешает работать с чатами.
    }
  }

  /// Событие входящих с сервера. Более старая ревизия не должна вернуть уже
  /// закрытую карточку, если ответ HTTP пришёл позже SSE.
  void _onAttention(AttentionSnapshot snapshot, {bool force = false}) {
    if (isClosed) return;
    if (!force && snapshot.revision < state.attention.revision) return;
    emit(
      state.copyWith(
        attention: snapshot,
        attentionLoading: false,
        // Снимок пришёл — сервер точно поддерживает входящие. Это важно после
        // обновления демона, которое случилось при открытом приложении.
        attentionSupported: true,
        // Поле `snoozed` в снимке — единственный признак, что новый демон
        // умеет откладывать напоминания. Старый демон его не присылает.
        snoozeSupported: _supportsSnooze,
        // Поле `pause` так же отличает новый демон от старого.
        pauseSupported: _supportsPause,
        clearAttentionError: true,
      ),
    );
    // Пока карточка дайджеста видна, её счётчики должны успевать за
    // закрытием карточек и прочтением. Новых запросов без показанной карточки
    // не делаем: сводка нужна только после возврата.
    final digest = state.digest;
    if (digest != null && !digest.isEmpty) unawaited(loadDigest());
  }

  /// Перечитывает входящие. Ошибка остаётся в состоянии, но не трогает
  /// список чатов: на старом сервере новый экран просто покажет пояснение.
  Future<void> refreshAttention({bool force = false}) async {
    final api = _attentionApi;
    if (api == null || isClosed) return;
    if (state.attention.revision == 0) {
      emit(state.copyWith(attentionLoading: true, clearAttentionError: true));
    }
    try {
      final snapshot = await api.attention();
      if (isClosed) return;
      _onAttention(snapshot, force: force);
    } on AgentApiException catch (error) {
      if (isClosed) return;
      // Старый демон не знает маршрут (`404`) или отвечает, что API нет
      // (`501 not_supported`). Это не временный сбой: экран должен показать
      // пояснение вместо кнопки повтора, которая никогда не сработает.
      if (error.status == 404 || error.code == 'not_supported') {
        emit(
          state.copyWith(
            attention: AttentionSnapshot.empty,
            attentionLoading: false,
            attentionSupported: false,
            // Без маршрута входящих не может быть и маршрута напоминаний или
            // паузы уведомлений.
            snoozeSupported: false,
            pauseSupported: false,
            clearAttentionError: true,
          ),
        );
        return;
      }
      emit(state.copyWith(attentionLoading: false, attentionError: '$error'));
    } on Object catch (error) {
      if (isClosed) return;
      emit(state.copyWith(attentionLoading: false, attentionError: '$error'));
    }
  }

  /// Запрашивает дайджест «пока вас не было».
  ///
  /// Ошибка намеренно не попадает в состояние: дайджест — подсказка, а старый
  /// сервер без маршрута не должен показывать ошибку поверх списка чатов.
  /// События входящих приходят пачками: пока один запрос в полёте, следующий
  /// не нужен — после ответа хватит одного перечитывания.
  Future<void> loadDigest() {
    final api = _digestApi;
    if (api == null || isClosed) return Future<void>.value();
    final inFlight = _digestInFlight;
    if (inFlight != null && _digestRequestGeneration == _digestGeneration) {
      _digestDirty = true;
      return inFlight;
    }
    final generation = _digestGeneration;
    _digestRequestGeneration = generation;
    _digestDirty = false;
    final future = _loadDigest(api, generation);
    _digestInFlight = future;
    return future.whenComplete(() {
      if (identical(_digestInFlight, future)) _digestInFlight = null;
      if (_digestDirty && !isClosed && generation == _digestGeneration) {
        unawaited(loadDigest());
      }
    });
  }

  Future<void> _loadDigest(AttentionDigestApi api, int generation) async {
    try {
      final digest = await api.attentionDigest();
      // Пока шёл запрос, карточку могли убрать: такой ответ уже не нужен.
      if (isClosed || generation != _digestGeneration) return;
      emit(state.copyWith(digest: digest));
    } on Object {
      // Дайджест необязателен: список чатов и входящие продолжают работать.
    }
  }

  /// Скрывает карточку дайджеста до следующего возврата.
  ///
  /// Ответ на запрос, начатый до скрытия, не должен вернуть карточку: для
  /// этого растёт поколение.
  void dismissDigest() {
    if (isClosed || state.digest == null) return;
    _digestGeneration++;
    _digestDirty = false;
    emit(state.copyWith(clearDigest: true));
  }

  /// Подтверждение карточки прямо из входящих. Сервер проверяет, что она
  /// ещё актуальна: закрытая в другом окне карточка не выполнится повторно.
  Future<bool> approve(String requestId) => _attentionAction(
    () => _api.resolveApproval(requestId, ApprovalAction.allowOnce),
  );

  Future<bool> deny(String requestId, {String? reason}) => _attentionAction(
    () => _api.resolveApproval(requestId, ApprovalAction.deny, reason: reason),
  );

  Future<bool> answer(String questionId, String? text) =>
      _attentionAction(() => _api.answerQuestion(questionId, text));

  Future<bool> resolveEditChanges(
    String requestId,
    EditFileChangesChoice choice,
  ) => _attentionAction(() => _api.resolveEditFileChanges(requestId, choice));

  /// Продолжает ход после лимита шагов, бюджета или застоя.
  Future<bool> continueTurn(String chatId) {
    final api = chatApi;
    if (api == null) return Future.value(false);
    return _attentionAction(api.session(chatId).continueAfterStepLimit);
  }

  Future<bool> dismissAttention(String chatId) {
    final api = _attentionApi;
    if (api == null) return Future.value(false);
    return _attentionAction(() => api.dismissAttention(chatId));
  }

  /// Откладывает напоминание о чате до [until].
  ///
  /// Срок выбирает клиент (в локальной зоне), а хранит и применяет сервер:
  /// поэтому «завтра утром» означает одно и то же время на всех устройствах,
  /// даже если у них разные часовые пояса. Если сервер не знает маршрут,
  /// действие после ответа скрывается.
  Future<bool> snoozeAttention(String chatId, DateTime until) async {
    final api = _snoozeApi;
    if (api == null) return false;
    final ok = await _attentionAction(() => api.snoozeAttention(chatId, until));
    _syncSnoozeSupport();
    return ok;
  }

  /// Возвращает отложенный чат во входящие раньше срока.
  Future<bool> unsnoozeAttention(String chatId) async {
    final api = _snoozeApi;
    if (api == null) return false;
    final ok = await _attentionAction(() => api.unsnoozeAttention(chatId));
    _syncSnoozeSupport();
    return ok;
  }

  /// Ставит уведомления на паузу до [until] на всех устройствах.
  ///
  /// Срок и причину выбирает клиент в своей локальной зоне, хранит и применяет
  /// сервер. После ответа снимок входящих перечитывается, чтобы состояние
  /// паузы сразу стало общим для окон, даже если SSE задерживается.
  Future<bool> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async {
    final api = _pauseApi;
    if (api == null) return false;
    final ok = await _attentionAction(
      () => api.pauseNotifications(until, reason: reason),
    );
    _syncPauseSupport();
    if (ok) await refreshAttention(force: true);
    return ok;
  }

  /// Снимает паузу уведомлений раньше срока.
  Future<bool> resumeNotifications() async {
    final api = _pauseApi;
    if (api == null) return false;
    final ok = await _attentionAction(api.resumeNotifications);
    _syncPauseSupport();
    if (ok) await refreshAttention(force: true);
    return ok;
  }

  /// Выполняет действие из входящих и оставляет ошибку в состоянии.
  ///
  /// Возвращает `false`, если действие не прошло: экран не должен очищать
  /// введённый текст или делать вид, что карточка закрыта.
  Future<bool> _attentionAction(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } on AgentApiException catch (error) {
      if (error.code == 'chat_handed_off') {
        // Владение сменилось, пока карточка была открыта: это не сбой
        // загрузки. Перечитываем владельцев, чтобы «Входящие» показали
        // настоящее состояние, и не выводим технический текст сервера.
        await refreshHandoffs(force: true);
        return false;
      }
      if (!isClosed) {
        emit(state.copyWith(attentionError: '$error'));
      }
      return false;
    } on Object catch (error) {
      if (!isClosed) {
        emit(state.copyWith(attentionError: '$error'));
      }
      return false;
    }
  }

  /// Убирает зависшее подключение другого экрана по fingerprint.
  ///
  /// Возвращает `false`, если API не умеет управлять сессиями или запрос не
  /// прошёл: диалог покажет ошибку и оставит список открытым.
  Future<bool> disconnectClientSession(String id) async {
    final Object api = _api;
    if (api is! ClientSessionApi) return false;
    try {
      await api.closeClientSession(id);
      return true;
    } on Object {
      return false;
    }
  }

  /// Загружает постоянный реестр устройств для списка экранов.
  ///
  /// Старый сервер и встроенный агент не умеют реестр: тогда строки офлайн-
  /// устройств просто не показываются, а живые остаются как раньше.
  Future<List<ClientDeviceView>> loadClientDevices() async {
    final Object api = _api;
    if (api is! ClientDevicesApi) return const [];
    try {
      return await api.refreshClientDevices();
    } on Object {
      return const [];
    }
  }

  /// Умеет ли подключённый агент постоянный реестр устройств.
  ///
  /// Старый сервер и встроенный агент реестра не имеют: диалог экранов не
  /// показывает действия с устройством.
  bool get supportsClientDevices {
    final Object api = _api;
    return api is ClientDevicesApi && api.supportsClientDevices;
  }

  /// Умеет ли подключённый агент ручной выбор основного устройства.
  ///
  /// Старый сервер не присылает `supportsControl`: диалог экранов скрывает
  /// действие, а вычисленный `attention` продолжает работать как раньше.
  bool get supportsControl {
    final Object api = _api;
    return api is ClientSessionApi && api.supportsControl;
  }

  /// Умеет ли подключённый сервер передачу чата.
  bool get supportsHandoff => _handoffApi?.supportsHandoff ?? false;

  /// Умеет ли подключённый сервер адресные запросы к устройству.
  bool get supportsDeviceRequests =>
      _deviceRequestsApi?.supportsDeviceRequests ?? false;

  /// Умеет ли сервер переносить рабочую область целиком.
  ///
  /// Область — отдельная возможность: старый демон умеет только один чат,
  /// поэтому диалог экранов не предлагает перенос всей рабочей области.
  bool get supportsWorkspaceHandoff =>
      _handoffApi?.supportsHandoff == true &&
      _handoffApi?.supportsWorkspace == true;

  /// Просит другой экран продолжить [chatId] или всю рабочую область.
  ///
  /// Нужен списку экранов из боковой панели: он доступен на любом разделе,
  /// поэтому запрос можно начать, когда открыт проект, а чат лежит в
  /// неактивной вкладке. Черновик и правки сохраняются до запроса, иначе
  /// целевой экран увидел бы старую версию.
  Future<HandoffRequestProblem?> handoffTo(
    String chatId,
    String targetSessionId, {
    ClientHandoffMode mode = ClientHandoffMode.move,
    bool workspace = false,
  }) async {
    final api = _handoffApi;
    if (api == null || !api.supportsHandoff) {
      return HandoffRequestProblem.unsupported;
    }
    if (state.handoffOwnerOf(chatId) != null) {
      return HandoffRequestProblem.busy;
    }
    if (_drafts.conflictFor(chatId) != null) {
      return HandoffRequestProblem.draftConflict;
    }
    await _drafts.flush();
    if (_drafts.conflictFor(chatId) != null) {
      return HandoffRequestProblem.draftConflict;
    }
    try {
      // Позиция ленты переносится вместе с чатом: целевой экран откроет его
      // там, где пользователь остановился. Null — чат был у конца.
      final anchorSeq = await _anchors?.read(chatId);
      await api.requestHandoff(
        chatId,
        targetSessionId: targetSessionId,
        mode: mode,
        anchorSeq: anchorSeq,
        workspace: workspace,
      );
      return null;
    } on AgentApiException catch (error) {
      return switch (error.code) {
        'handoff_not_supported' ||
        'workspace_not_supported' => HandoffRequestProblem.unsupported,
        'handoff_in_progress' ||
        'handoff_unavailable' ||
        'chat_handed_off' => HandoffRequestProblem.busy,
        _ => HandoffRequestProblem.unavailable,
      };
    } on Object {
      return HandoffRequestProblem.unavailable;
    }
  }

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Возвращает `false`, если API не умеет ручной выбор или запрос не прошёл.
  Future<bool> takeControl(String deviceKey) async {
    final Object api = _api;
    if (api is! ClientSessionApi || !api.supportsControl) return false;
    try {
      await api.takeControl(deviceKey);
      return true;
    } on Object {
      return false;
    }
  }

  /// Снимает ручной выбор с устройства. `false` — запрос не прошёл.
  Future<bool> releaseControl(String deviceKey) async {
    final Object api = _api;
    if (api is! ClientSessionApi || !api.supportsControl) return false;
    try {
      await api.releaseControl(deviceKey);
      return true;
    } on Object {
      return false;
    }
  }

  /// Перечитывает снимок handoff.
  ///
  /// [force] нужен после перезапуска сервера: ревизия начинается заново, и
  /// защита от устаревшего ответа иначе отбросила бы свежий снимок.
  Future<void> refreshHandoffs({bool force = false}) async {
    final api = _handoffApi;
    if (api == null) return;
    try {
      final snapshot = await api.refreshHandoffs();
      if (isClosed) return;
      _applyHandoffSnapshot(snapshot, force: force);
    } on Object {
      // Старый сервер, сеть или обрыв: следующее событие и переподключение
      // повторят попытку. Список чатов продолжает работать.
    }
  }

  /// Перечитывает снимок запросов к этому устройству.
  ///
  /// [force] нужен после перезапуска сервера: ревизия начинается заново.
  Future<void> refreshDeviceRequests({bool force = false}) async {
    final api = _deviceRequestsApi;
    if (api == null) return;
    try {
      final snapshot = await api.refreshDeviceRequests();
      if (isClosed) return;
      _applyDeviceRequestSnapshot(snapshot, force: force);
    } on Object {
      // Если сервер перезапустился на версию без маршрута, старые карточки
      // больше некому подтвердить: состояние очищается, а не висит до срока.
      if (!api.supportsDeviceRequests && !isClosed) {
        emit(state.copyWith(incomingDeviceRequests: const []));
      }
      // Сеть или обрыв: следующее событие повторит попытку.
    }
  }

  /// Применяет снимок запросов, отбрасывая устаревший ответ.
  void _applyDeviceRequestSnapshot(
    DeviceRequestSnapshot snapshot, {
    bool force = false,
  }) {
    if (!force && snapshot.revision < _deviceRequestRevision) return;
    _deviceRequestRevision = snapshot.revision;
    emit(state.copyWith(incomingDeviceRequests: snapshot.pending));
  }

  /// Обновляет карточку по событию запроса.
  void _onDeviceRequestEvent(DeviceRequestEvent event) {
    if (isClosed) return;
    if (event.revision < _deviceRequestRevision) return;
    _deviceRequestRevision = event.revision;
    final pending = [...state.incomingDeviceRequests];
    switch (event) {
      case DeviceRequested():
        pending
          ..removeWhere((item) => item.id == event.request.id)
          ..add(event.request);
      case DeviceRequestResolved():
        pending.removeWhere((item) => item.id == event.request.id);
    }
    emit(state.copyWith(incomingDeviceRequests: pending));
  }

  /// Подтверждает запрос агента на этом устройстве.
  ///
  /// Возвращает `false`, если карточка уже истекла или сервер отклонил
  /// решение: карточка остаётся и позволяет повторить или отказать.
  Future<bool> acceptDeviceRequest(
    String requestId, {
    Map<String, Object?> result = const {},
  }) async {
    final api = _deviceRequestsApi;
    if (api == null) return false;
    try {
      await api.acceptDeviceRequest(requestId, result: result);
      if (!isClosed) {
        final next = [
          for (final item in state.incomingDeviceRequests)
            if (item.id != requestId) item,
        ];
        emit(state.copyWith(incomingDeviceRequests: next));
      }
      return true;
    } on Object {
      return false;
    }
  }

  /// Отклоняет запрос агента. Отказ доступен с любого экрана устройства.
  Future<bool> declineDeviceRequest(String requestId) async {
    final api = _deviceRequestsApi;
    if (api == null) return false;
    try {
      await api.declineDeviceRequest(requestId);
      if (!isClosed) {
        final next = [
          for (final item in state.incomingDeviceRequests)
            if (item.id != requestId) item,
        ];
        emit(state.copyWith(incomingDeviceRequests: next));
      }
      return true;
    } on Object {
      return false;
    }
  }

  /// Применяет снимок целиком, отбрасывая устаревший ответ.
  void _applyHandoffSnapshot(
    ClientHandoffSnapshot snapshot, {
    bool force = false,
  }) {
    if (!force && snapshot.revision < _handoffRevision) return;
    _handoffRevision = snapshot.revision;
    emit(
      state.copyWith(
        incomingHandoffs: snapshot.pending,
        handoffOwners: {
          for (final owner in snapshot.active)
            if (!owner.ownedByCurrent) owner.chatId: owner,
        },
      ),
    );
  }

  /// Обновляет состояние по событию handoff.
  ///
  /// Здесь живут входящие запросы (баннер оболочки) и владельцы чатов: по ним
  /// «Входящие» понимают, что решение примет другой экран.
  void _onHandoffEvent(ClientHandoffEvent event) {
    if (isClosed) return;
    if (event.revision < _handoffRevision) return;
    _handoffRevision = event.revision;
    final pending = [...state.incomingHandoffs];
    final owners = {...state.handoffOwners};
    switch (event) {
      case ClientHandoffRequested():
        pending
          ..removeWhere((item) => item.id == event.request.id)
          ..add(event.request);
      case ClientHandoffAccepted():
        pending.removeWhere((item) => item.id == event.handoffId);
        if (event.mode == ClientHandoffMode.move) {
          final chatIds =
              event.workspace == null || event.workspace!.chats.isEmpty
              ? [event.chatId]
              : [for (final chat in event.workspace!.chats) chat.id];
          for (final chatId in chatIds) {
            if (event.byCurrentSession) {
              owners.remove(chatId);
            } else {
              owners[chatId] = ClientHandoffOwnerView(
                handoffId: event.handoffId,
                chatId: chatId,
                ownerSessionId: event.toSessionId,
                ownerDeviceName: event.toDeviceName,
                mode: event.mode,
                generation: event.generation,
                acceptedAt: DateTime.now(),
                ownedByCurrent: false,
              );
            }
          }
        }
      case ClientHandoffDeclined():
        pending.removeWhere((item) => item.id == event.handoffId);
      case ClientHandoffCancelled():
        pending.removeWhere((item) => item.id == event.handoffId);
      case ClientHandoffEnded():
        owners.remove(event.chatId);
    }
    emit(state.copyWith(incomingHandoffs: pending, handoffOwners: owners));
  }

  /// Подтверждает входящий запрос. Целевой экран после этого открывает чат.
  ///
  /// Возвращает `false`, если запрос уже истёк или сервер его не принял:
  /// баннер остаётся на месте и позволяет повторить.
  Future<bool> acceptHandoff(String handoffId) async {
    final api = _handoffApi;
    if (api == null) return false;
    ClientHandoffRequestView? request;
    for (final item in state.incomingHandoffs) {
      if (item.id == handoffId) {
        request = item;
        break;
      }
    }
    // Источник передал позицию ленты для своего чата. Пишем её до запроса:
    // событие `handoffAccepted` приходит с сервера раньше ответа, и живой
    // `ChatBloc` должен уже видеть новое место. Если подтверждение не пройдёт,
    // вернём прежнюю позицию, чтобы отказ не сдвинул локальную ленту.
    final anchors = _anchors;
    final anchorSeq = request?.anchorSeq;
    final anchorChatId = request?.chatId ?? '';
    final restore =
        anchors != null && anchorSeq != null && anchorChatId.isNotEmpty
        ? (store: anchors, chatId: anchorChatId, seq: anchorSeq)
        : null;
    final previous = restore == null
        ? null
        : await restore.store.read(restore.chatId);
    if (restore != null) await restore.store.write(restore.chatId, restore.seq);
    try {
      await api.acceptHandoff(handoffId);
    } on Object {
      if (restore != null) {
        await restore.store.write(restore.chatId, previous);
      }
      return false;
    }
    if (!isClosed) {
      final next = [
        for (final item in state.incomingHandoffs)
          if (item.id != handoffId) item,
      ];
      emit(state.copyWith(incomingHandoffs: next));
    }
    return true;
  }

  /// Отклоняет входящий запрос. Источник увидит отказ и останется владельцем.
  Future<bool> declineHandoff(String handoffId) async {
    final api = _handoffApi;
    if (api == null) return false;
    try {
      await api.declineHandoff(handoffId);
      if (!isClosed) {
        final next = [
          for (final request in state.incomingHandoffs)
            if (request.id != handoffId) request,
        ];
        emit(state.copyWith(incomingHandoffs: next));
      }
      return true;
    } on Object {
      return false;
    }
  }

  /// Переименовывает устройство. `false` — запрос не прошёл.
  Future<bool> renameClientDevice(String id, String name) async {
    final Object api = _api;
    if (api is! ClientDevicesApi) return false;
    try {
      await api.renameClientDevice(id, name);
      await rememberCurrentDeviceName(
        settings: _settings,
        sessions: state.sessions,
        deviceId: id,
        name: name,
      );
      return true;
    } on Object {
      return false;
    }
  }

  /// Отключает остальные экраны устройства по его ключу.
  Future<bool> disconnectClientDevice(String id) async {
    final Object api = _api;
    if (api is! ClientDevicesApi) return false;
    try {
      await api.disconnectClientDevice(id);
      return true;
    } on Object {
      return false;
    }
  }

  /// Пересчитывает бейджи: идёт ход или ждётся approve/ответ.
  void _refreshActivity() {
    if (isClosed) return;
    final waiting = _api.waitingChatIds;
    final running = _api.runningChatIds;
    if (setEquals(running, state.runningIds) &&
        setEquals(waiting, state.waitingIds)) {
      return;
    }
    emit(state.copyWith(runningIds: running, waitingIds: waiting));
  }

  Future<void> rename(String chatId, String title) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty) return;
    await _api.renameChat(chatId, trimmed);
  }

  /// Ручное «прочитать всё»: двигает общий курсор до последнего сообщения.
  ///
  /// Список обновится сам: локальный агент пишет в БД, удалённый присылает
  /// `chatReadChanged` и перечитывает снимок.
  Future<Chat> markRead(Chat chat) =>
      _api.markChatRead(chat.id, seq: chat.lastMessageSeq);

  /// Отмечает прочитанным чат из входящих. Снимок входящих обновится по
  /// событию курсора: отдельно перечитывать список не нужно.
  ///
  /// Ошибка возвращается через [ChatListState.attentionError], как у остальных
  /// действий из входящих: экран не должен терять её в необработанном future.
  Future<bool> markAttentionRead(ChatAttention item) =>
      _attentionAction(() async {
        await _api.markChatRead(item.chatId, seq: item.lastMessageSeq);
      });

  /// Сколько отложенных задач чата ещё не сработало.
  ///
  /// null — прочитать не удалось. Тогда вопрос задать нельзя, и вызывающая
  /// сторона выбирает безопасный вариант сама.
  Future<int?> pendingScheduledTasks(String chatId) async {
    try {
      return await _api.pendingScheduledTasks(chatId);
    } on Object {
      return null;
    }
  }

  /// Форк текущего чата. Файлы на Host не копируются и не откатываются.
  /// [copyPendingTasks] — выбор пользователя, сделанный в диалоге переноса.
  Future<Chat?> fork(
    String chatId, {
    String? title,
    bool copyPendingTasks = false,
  }) async {
    try {
      return await _api.forkChat(
        chatId,
        title: title,
        copyPendingTasks: copyPendingTasks,
      );
    } on Object {
      return null;
    }
  }

  /// Удаление: сначала останавливаем активный ход, затем чистим БД и файлы логов чата.
  /// Если чат был последним в проекте, проект уходит в архив и живёт там неделю.
  ///
  /// Черновик и отложенные действия сразу не убираем: удаление обратимо, и
  /// отмена должна вернуть чат с неотправленной работой. Для окончательно
  /// удалённого чата черновик снимет ошибка `chat_not_found` при следующей
  /// записи, а отложенные действия отменит `ChatOutbox` при отправке.
  Future<void> delete(String chatId) async {
    await _api.deleteChat(chatId);
  }

  /// Отправляет накопленную очередь, не выпуская ошибку наружу.
  ///
  /// `ChatOutbox.flush` сам останавливается на ошибке транспорта и объясняет
  /// отменённые действия. Здесь ошибка может прийти только из неожиданного
  /// места (например, тестового API), и она не должна ломать список чатов.
  Future<void> _flushOutbox() async {
    final store = outbox;
    final api = chatApi;
    if (store == null || api == null) return;
    try {
      await store.flush(api, profileId: outboxProfile);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot flush chat outbox', error, stack);
    }
  }

  @override
  Future<void> close() async {
    await _chatsSub.cancel();
    await _hostsSub.cancel();
    await _activitySub.cancel();
    await _approvalSub.cancel();
    await _questionSub.cancel();
    await _resolutionSub?.cancel();
    await _statusSub.cancel();
    await _presenceSub?.cancel();
    await _handoffSub?.cancel();
    await _deviceRequestSub?.cancel();
    await _attentionSub?.cancel();
    await _reconnectSub?.cancel();
    return super.close();
  }
}
