import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:plugin_api/plugin_api.dart' as plugins;
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_request_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/guest_handoff_api.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/api/state_events_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/chat_snooze.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/exec/active_exec_registry.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/mcp/mcp_types.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/agent/turn/turn_file_kind.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';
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
import 'package:pw_client/src/client_session.dart';
import 'package:uuid/uuid.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// [AgentApi] поверх HTTP/SSE.
///
/// Используется для удалённых профилей. Локальный профиль работает через
/// `LocalAgentApi` без транспорта.
class RemoteAgentApi
    implements
        AgentApi,
        ChatApi,
        SideChatsApi,
        DataApi,
        HostsApi,
        ProjectsApi,
        AgentSettingsApi,
        SettingsChangeSource,
        ChatReconnectApi,
        StreamResumeApi,
        McpApi,
        PluginApi,
        SecurityAuditApi,
        PushApi,
        InteractionEventsApi,
        StateEventsApi,
        ClientSessionApi,
        ClientDevicesApi,
        ClientHandoffApi,
        ClientDeviceRequestsApi,
        HostHandoffApi,
        CompanionUploadApi,
        GuestHandoffApi,
        DeviceTrustApi,
        DevicePushApi,
        AgentOverviewApi,
        AttentionApi,
        AttentionDigestApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        UndoApi,
        SpeechApi {
  RemoteAgentApi({
    required this.baseUri,
    required this.token,
    http.Client? client,
    this.clientHeaders = const {},
    DeviceCapabilities? capabilities,
    this.mode = ClientSessionMode.interactive,
    this.timeout = const Duration(seconds: 30),
    this.reconnectBaseDelay = const Duration(seconds: 3),
    this.reconnectMaxDelay = const Duration(seconds: 60),
    this.reconnectJitter = 0.2,
    ClientSessionStore? sessionStore,
    ClientSessionChannel? sessionChannel,
    DeviceCredentialStore? deviceCredentials,
    this.localBootstrapToken = '',
    this.sessionKey = 'default',
    this.deviceCredentialSessionKey,
  }) : _client = client ?? http.Client(),
       _sessionStore = sessionStore ?? MemoryClientSessionStore(),
       _sessionChannel = sessionChannel ?? const NoopClientSessionChannel(),
       _deviceCredentials = deviceCredentials ?? MemoryDeviceCredentialStore() {
    // Публичное имя параметра не может быть приватным полем, поэтому манифест
    // присваивается в теле, а не через initializing formal.
    _capabilities = capabilities;
    // Ревизия переживает перезагрузку: иначе клиент снова пришлёт нулевой
    // номер, и сервер сочтёт его текущий манифест запоздавшим.
    _capabilitiesRevision = _storedCapabilitiesRevision();
    assert(
      reconnectBaseDelay > Duration.zero,
      'reconnectBaseDelay must be positive',
    );
    assert(
      reconnectMaxDelay >= reconnectBaseDelay,
      'reconnectMaxDelay must not be shorter than reconnectBaseDelay',
    );
    assert(
      reconnectJitter >= 0 && reconnectJitter <= 1,
      'reconnectJitter must be between 0 and 1',
    );
    _reconnectDelay = reconnectBaseDelay;
  }

  /// Корень сервера, например `http://127.0.0.1:7787`.
  final Uri baseUri;
  final String token;

  /// Токен локального bootstrap политики подтверждений.
  ///
  /// Заполняется только для профиля локального демона из `daemon.json`:
  /// файл с правами `0600` читает лишь приложение на машине агента. Пустая
  /// строка означает, что повысить политику до `destructive` этим экраном
  /// нельзя, даже если он подключён по loopback через туннель.
  final String localBootstrapToken;

  /// Может ли этот профиль выдать полное право локальным bootstrap.
  @override
  bool get canBootstrapApprovals => localBootstrapToken.isNotEmpty;

  /// Заголовки с информацией о клиенте: приложение, версия, сборка, платформа.
  final Map<String, String> clientHeaders;

  /// Текущий манифест возможностей устройства.
  ///
  /// `null` — старый клиент без манифеста: сервер сохраняет для него полный
  /// diff и все действия. Новый клиент объявляет поверхности, которые реально
  /// показывает, чтобы не получать лишнее. Манифест меняется вызовом
  /// [updateCapabilities], а не только новым рукопожатием.
  DeviceCapabilities? _capabilities;

  /// Текущий манифест возможностей для рукопожатия и наблюдателей.
  DeviceCapabilities? get capabilities => _capabilities;

  /// Режим представления, который уходит в рукопожатии.
  ///
  /// `monitor` — доска состояния: сервер не считает её присутствием, не
  /// направляет на неё push и отклоняет изменения общих данных. Обычный
  /// профиль и рабочие окна остаются `interactive`.
  final ClientSessionMode mode;

  /// Это доска состояния.
  bool get isMonitor => mode == ClientSessionMode.monitor;

  final Duration timeout;

  /// Начальная и максимальная пауза перед повторным открытием SSE.
  ///
  /// Параметры нужны тестам и профилям с медленной сетью: боевые значения
  /// не должны превращаться в бесконечный поток запросов к недоступному
  /// серверу.
  final Duration reconnectBaseDelay;
  final Duration reconnectMaxDelay;

  /// Доля случайной добавки к паузе, чтобы клиенты не переподключались
  /// одновременно.
  final double reconnectJitter;

  final http.Client _client;
  final _random = Random();

  /// Ключ профиля в [ClientSessionStore]. По нему один профиль не путает
  /// свою сессию с сессией другого сервера.
  final String sessionKey;

  /// Ключ сессии, под которым лежит секрет сопряжённого устройства.
  ///
  /// По умолчанию совпадает с [sessionKey]. Монитор — отдельная клиентская
  /// сессия, но не отдельное устройство: он должен предъявлять тот же секрет,
  /// что и рабочая область профиля. Иначе при включённом требовании доверия
  /// рукопожатие монитора отклонялось бы как непарное.
  final String? deviceCredentialSessionKey;

  final ClientSessionStore _sessionStore;
  final ClientSessionChannel _sessionChannel;
  final DeviceCredentialStore _deviceCredentials;

  /// Секрет продолжения сессии лежит рядом с id, но под отдельным ключом.
  /// Так существующие хранилища со старым значением id читаются как раньше,
  /// а список сессий и соседние окна секрета не видят.
  String get _resumeSecretKey => '$sessionKey.resume';

  /// Ключ секрета сопряжённого устройства.
  String get _deviceCredentialKey =>
      '${deviceCredentialSessionKey ?? sessionKey}.deviceCredential';

  /// Ключ ревизии манифеста.
  ///
  /// Назван по устройству, а не по окну: монитор и рабочая область профиля
  /// используют один ключ, когда делят хранилище, и продолжают общую
  /// нумерацию.
  String get _capabilitiesRevisionKey =>
      '${deviceCredentialSessionKey ?? sessionKey}.capabilitiesRevision';

  String? _sessionId;
  String? _instanceId;
  Future<void>? _sessionInFlight;
  Timer? _heartbeatTimer;
  Duration _heartbeatInterval = const Duration(seconds: 20);
  bool _focused = false;
  String? _activeChatId;

  /// Открытые чаты рабочей области. Null — клиент ещё не сообщал её.
  List<String>? _openChatIds;

  /// Активный раздел рабочей области.
  ClientWorkspaceArea? _activeArea;

  /// Проект, открытый в рабочей области.
  String? _activeProjectId;

  /// Клиент уже присылает рабочую область. Новые поля не отправляются, пока
  /// клиент ими не пользуется: старый сервер их игнорирует, а существующие
  /// тесты и клиенты не должны получать лишние изменения протокола.
  bool _workspacePresence = false;

  /// Видимость приложения из последнего обновления. `null` — старый клиент
  /// без поля: сервер тогда довольствуется одним `focused`.
  ClientVisibility? _visibility;

  /// Открытый чат находится у нижней границы ленты. Для старого сервера поле
  /// просто игнорируется.
  bool _activeChatAtEnd = true;

  /// Верхнее видимое сообщение для следящих экранов. `null` — у конца ленты.
  int? _lastVisibleSeq;

  /// Клиент уже публиковал позицию ленты. До первого вызова поле не уходит:
  /// старый сервер его игнорирует, а тесты присутствия не получают лишних
  /// изменений протокола.
  bool _visibleSeqPresence = false;

  /// Время последнего взаимодействия. Уходит на сервер как возраст, чтобы
  /// расхождение часов не решало, какое устройство активно.
  DateTime? _lastInteractionAt;

  /// Когда взаимодействие в последний раз отправлялось отдельным heartbeat.
  /// Ограничивает сеть при непрерывной прокрутке или наборе текста.
  DateTime? _lastInteractionPublishedAt;

  static const _interactionPublishInterval = Duration(seconds: 15);

  /// Монотонный номер состояния присутствия.
  ///
  /// Назначается каждой отправке и всегда растёт. Рукопожатие может вернуть
  /// ревизию переиспользованной сессии: клиент берёт максимум из локальной и
  /// серверной, поэтому reload не начинает нумерацию заново. Сервер применяет
  /// запрос, лишь если ревизия больше последней принятой: иначе периодический
  /// heartbeat, ушедший раньше, мог бы прийти позже свежего запроса и вернуть
  /// presence назад.
  int _presenceRevision = 0;

  /// Монотонный номер манифеста возможностей.
  ///
  /// Отдельный от [presenceRevision]: смена камеры или терминала не меняет
  /// фокус и открытый чат. Номер хранится в [ClientSessionStore] рядом с
  /// сессией: после перезагрузки клиент продолжает нумерацию, иначе сервер
  /// счёл бы его текущий манифест запоздавшим.
  int _capabilitiesRevision = 0;

  /// Сервер принимает обновление манифеста отдельным маршрутом.
  ///
  /// Старый демон его не знает: тогда наблюдатель остаётся статичным, а
  /// повторные запросы не уходят.
  var _supportsCapabilitiesUpdate = false;

  /// Очередь отправки манифеста: параллельные изменения схлопываются в
  /// последнее состояние, чтобы выдача разрешения не создавала шторм запросов.
  Future<void>? _capabilitiesInFlight;
  bool _capabilitiesDirty = false;
  DeviceCapabilities? _pendingCapabilities;

  /// Очередь отправки присутствия: одновременно выполняется не больше одного
  /// запроса, а накопленные изменения схлопываются в последнее состояние.
  Future<void>? _presenceInFlight;
  bool _presenceDirty = false;

  /// Чаты, тяжёлые события которых нужны открытым экранам этого клиента.
  ///
  /// Счётчик, а не множество: один чат может слушать несколько подписчиков,
  /// и событие перестаёт быть нужным только после последнего. Сервер отдаёт
  /// дельты, очередь и сообщения лишь для этих чатов, а глобальный поток
  /// остаётся лёгким.
  final _chatSubscriptions = <String, int>{};
  Future<void>? _subscriptionsInFlight;
  bool _subscriptionsDirty = false;

  static const _clientSessionHeader = 'x-client-session';

  /// Сессия текущего клиента. null — рукопожатие ещё не выполнено.
  String? get sessionId => _sessionId;

  /// Идентификатор запущенного сервера из последнего `/health` или handshake.
  String? get instanceId => _instanceId;

  /// Обновляет присутствие и сразу отправляет его вместе со списком экранов.
  @override
  void setPresence({
    bool? focused,
    String? activeChatId,
    bool clearActiveChat = false,
    ClientVisibility? visibility,
    bool? activeChatAtEnd,
    List<String>? openChatIds,
    ClientWorkspaceArea? activeArea,
    String? activeProjectId,
    bool clearActiveProject = false,
  }) {
    if (visibility != null) {
      _visibility = visibility;
      // Видимость и фокус описывают одно состояние. Держим `focused` в
      // согласии, чтобы старый сервер без `visibility` вёл себя как раньше.
      _focused = visibility == ClientVisibility.foreground;
    } else if (focused != null) {
      _focused = focused;
      // Сервер предпочитает `visibility`, поэтому обновление только `focused`
      // потерялось бы, если видимость уже отправлялась. Синхронизируем поле,
      // не затирая неизвестное клиенту `locked`.
      if (_visibility != null && _visibility != ClientVisibility.locked) {
        _visibility = focused
            ? ClientVisibility.foreground
            : ClientVisibility.background;
      }
    }
    if (activeChatAtEnd != null) _activeChatAtEnd = activeChatAtEnd;
    if (clearActiveChat) {
      _activeChatId = null;
    } else if (activeChatId != null) {
      _activeChatId = activeChatId;
    }
    if (openChatIds != null) {
      _workspacePresence = true;
      _openChatIds = [
        for (final id in {...openChatIds})
          if (id.isNotEmpty) id,
      ];
    }
    if (activeArea != null) {
      _workspacePresence = true;
      _activeArea = activeArea;
    }
    if (clearActiveProject) {
      _workspacePresence = true;
      _activeProjectId = null;
    } else if (activeProjectId != null) {
      _workspacePresence = true;
      _activeProjectId = activeProjectId;
    }
    if (!_disposed) unawaited(_publishPresence());
  }

  @override
  void noteInteraction([DateTime? at]) {
    if (_disposed) return;
    final now = at ?? DateTime.now();
    final previous = _lastInteractionAt;
    _lastInteractionAt = now;
    // До рукопожатия отдельный запрос не нужен: первый heartbeat отправит
    // отметку вместе с остальным присутствием.
    if (_sessionId == null) return;
    // Первое взаимодействие после простоя публикуем сразу: иначе ушедший в
    // фон компьютер ещё несколько секунд считался бы активным. При
    // непрерывном вводе ограничиваемся редкими heartbeat.
    final published = _lastInteractionPublishedAt;
    if (published != null &&
        now.difference(published) < _interactionPublishInterval) {
      return;
    }
    if (previous != null &&
        now.difference(previous) < _interactionPublishInterval) {
      return;
    }
    _lastInteractionPublishedAt = now;
    unawaited(_sendHeartbeat());
  }

  @override
  void setVisibleSeq(int? seq) {
    if (_disposed) return;
    if (_visibleSeqPresence && _lastVisibleSeq == seq) return;
    _visibleSeqPresence = true;
    _lastVisibleSeq = seq;
    // Перечитывать список экранов не нужно: позиция нужна только следящему
    // экрану, а он получит её в следующем снимке присутствия.
    unawaited(_sendHeartbeat());
  }

  @override
  Future<void> stopFollowing() async {
    await _send('DELETE', '/client/follow');
    await _refreshClientSessionsQuietly();
  }

  /// Отправляет актуальное присутствие и сразу перечитывает список экранов.
  ///
  /// После долгой фоновой вкладки heartbeat мог не дойти, и сессия успела
  /// истечь. Успешный heartbeat после возврата фокуса восстанавливает её, а
  /// повторное чтение снимает устаревший список, в котором текущего экрана нет.
  Future<void> _publishPresence() async {
    await _sendHeartbeat();
    if (!_disposed) await _refreshClientSessionsQuietly();
  }

  /// Ставит присутствие в очередь и отправляет самое свежее состояние.
  ///
  /// Параллельные вызовы не создают несколько запросов: если отправка уже
  /// идёт, новое состояние лишь помечается грязным, и текущий цикл отправит
  /// его следующим. Так порядок ревизий совпадает с порядком запросов, даже
  /// когда периодический heartbeat совпал с ручным изменением.
  Future<void> _flushPresence() {
    _presenceDirty = true;
    final inFlight = _presenceInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _presenceInFlight = done.future;
    unawaited(_drainPresence(done));
    return done.future;
  }

  Future<void> _drainPresence(Completer<void> done) async {
    try {
      while (_presenceDirty && !_disposed) {
        _presenceDirty = false;
        await _sendPresence();
      }
    } finally {
      _presenceInFlight = null;
      if (!done.isCompleted) done.complete();
    }
  }

  /// Текущая пауза перед следующей попыткой; после успеха сбрасывается.
  late Duration _reconnectDelay;

  final _statusChanges = StreamController<AgentStatus>.broadcast();
  final _sessionIdChanges = StreamController<String>.broadcast();
  var _status = AgentStatus.connecting;
  final _running = <String>{};
  final _waiting = <String>{};
  final _approvalChats = <String, String>{};
  final _questionChats = <String, String>{};
  final _editChats = <String, String>{};
  final _queues = <String, List<QueuedPrompt>>{};
  final _queueRevisions = <String, int>{};
  final _turnSnapshots = <String, TurnSnapshot>{};
  Map<String, dynamic>? _globalSettings;
  Future<void>? _settingsLoading;
  final _usageByChat = <String, Map<String, dynamic>>{};
  final _projectsByChat = <String, Project?>{};
  ModelCatalogState? _catalog;
  ModelRuntimeState? _runtime;
  LocalModelsState? _localModels;
  final _approvalsById = <String, ApprovalRequest>{};
  final _questionsById = <String, UserQuestion>{};
  final _editsById = <String, EditFileChangesRequest>{};
  final _events = StreamController<AgentEvent>.broadcast();
  final _approvals = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editChanges = StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _interactionDraftChanges =
      StreamController<InteractionDraftChange>.broadcast();
  final _clientSessionChanges =
      StreamController<List<ClientSessionView>>.broadcast();
  final _clientDeviceChanges =
      StreamController<List<ClientDeviceView>>.broadcast();
  List<ClientDeviceView> _clientDevices = const [];
  final _trustChanges = StreamController<DeviceTrustState>.broadcast();
  final _pairingEvents = StreamController<DevicePairingEvent>.broadcast();
  var _trustState = const DeviceTrustState();

  /// Поддерживает ли сервер сопряжение и доверие устройств.
  ///
  /// Признак — поле `trustRequired` в снимке реестра. Старый демон его не
  /// присылает, поэтому раздел сопряжения скрыт.
  var _supportsDeviceTrust = false;

  /// Поддерживает ли подключённый сервер постоянный реестр устройств.
  ///
  /// Признак — поле `devices` в снимке присутствия или успешный ответ
  /// `/client/devices`. Старый демон поле не присылает и отвечает 404, поэтому
  /// до первого успешного ответа действия с устройствами скрыты.
  var _supportsClientDevices = false;

  /// Поддерживает ли сервер отдельную политику подтверждений устройства.
  ///
  /// Признак — `supportsApprovalPolicy` в рукопожатии или снимке присутствия,
  /// а также успешный ответ маршрута изменения. Старый демон не знает ни поля,
  /// ни маршрута, поэтому интерфейс не предлагает менять политику.
  var _supportsApprovalPolicy = false;

  /// Поддерживает ли сервер адресные push-настройки устройств.
  ///
  /// Старый демон не знает маршрутов `/client/devices/{id}/push`. Признак
  /// появляется после первого успешного ответа; до него раздел скрыт.
  var _supportsDevicePush = false;

  /// Поддерживает ли сервер ручной выбор основного устройства.
  ///
  /// Признак — поле `supportsControl` в рукопожатии или снимке присутствия.
  /// Старый демон его не присылает, поэтому действие «Взять управление»
  /// скрыто, а вычисленный `attention` продолжает работать как раньше.
  var _supportsControl = false;

  /// Поддерживает ли сервер передачу чата на другой экран.
  ///
  /// Признак — поле `supportsHandoff` в рукопожатии или снимке handoff.
  /// Старый демон не знает маршрутов `/client/handoff`, поэтому действие в
  /// списке экранов скрыто.
  var _supportsHandoff = false;

  /// Поддерживает ли сервер перенос рабочей области целиком.
  ///
  /// Признак — `supportsWorkspace` в рукопожатии, снимке присутствия или
  /// снимке handoff. Новый сервер умеет искать все открытые чаты источника;
  /// старый принял бы только один чат, поэтому перенос области скрыт.
  var _supportsWorkspace = false;

  /// Поддерживает ли сервер режим слежения вторым экраном.
  ///
  /// Признак — `supportsFollow` в рукопожатии или снимке присутствия. Старый
  /// демон не знает `followSession` и `DELETE /client/follow`, поэтому источник
  /// предлагает ему только разовое «Показать здесь».
  var _supportsFollow = false;

  /// Поддерживает ли сервер режим монитора.
  ///
  /// Признак — поле `supportsMonitor` в рукопожатии или снимке присутствия.
  /// Старый демон не знает `mode: monitor`: страница монитора должна показать
  /// пояснение, а не притворяться, что работает только для чтения.
  var _supportsMonitor = false;

  /// Умеет ли подключённый сервер режим монитора.
  bool get supportsMonitor => _supportsMonitor;

  /// Поддерживает ли сервер боковые ветки от сообщения.
  ///
  /// Признак — поле `supportsSideChats` в рукопожатии или снимке присутствия.
  /// Старый демон не знает маршрутов `/chats/{id}/side-chats`, поэтому действие
  /// в шапке и у сообщений скрыто.
  var _supportsSideChats = false;

  /// Поддерживает ли сервер перенос чата на другой Host вместе с рабочей
  /// папкой.
  ///
  /// Признак — `supportsHostHandoff` в рукопожатии или снимке присутствия.
  /// Старый демон не знает маршрута `/chats/{id}/host-handoff`, поэтому
  /// смена хоста с копированием папки не предлагается.
  var _supportsHostHandoff = false;

  /// Поддерживает ли сервер живой PTY и lease терминала.
  ///
  /// Признак — `supportsRunControl` в рукопожатии или снимке присутствия.
  /// Старый демон не отдаёт поток терминала, поэтому удалённый экран
  /// показывает сохранённый вывод, как раньше.
  var _supportsRunControl = false;

  /// Поддерживает ли сервер окно «Добавить с телефона».
  ///
  /// Признак — `supportsCompanionUpload` в рукопожатии или снимке присутствия.
  /// Старый демон не умеет маршрут, поэтому кнопка в композере скрыта.
  var _supportsCompanionUpload = false;

  /// Поддерживает ли сервер гостевую ссылку на один чат.
  ///
  /// Признак — `supportsGuestHandoff` в рукопожатии или снимке присутствия.
  /// Старый демон не умеет маршрут, поэтому пункт меню скрыт.
  var _supportsGuestHandoff = false;

  /// Поддерживает ли сервер продолжение SSE по `Last-Event-ID`.
  ///
  /// Признак — `supportsSseReplay` в рукопожатии или снимке присутствия.
  /// Старый демон не понимает заголовок и всегда ждёт полного перечитывания,
  /// поэтому клиент сохраняет прежнее поведение, пока поле не пришло.
  var _supportsSseReplay = false;

  /// Признак — `supportsUndo` в рукопожатии или снимке присутствия. Старый
  /// сервер не ведёт журнал, и экран не показывает «Отменить».
  var _supportsUndo = false;
  final _undoChanges = StreamController<List<ActionUndo>>.broadcast();

  /// Последний принятый номер SSE-события в текущем `instanceId`.
  ///
  /// Нужен как `Last-Event-ID` при переподключении. Сбрасывается при смене
  /// экземпляра сервера: после перезапуска нумерация начинается заново, и
  /// старый номер означал бы чужое событие. Дельты и снимок шага тоже
  /// обновляют значение: сервер их не журналирует, но номер они занимают.
  int? _lastEventSeq;

  /// Последний принятый снимок handoff.
  ///
  /// События обновляют его инкрементально, а `refreshHandoffs` заменяет
  /// целиком: после обрыва SSE часть запросов могла не дойти.
  ClientHandoffSnapshot _handoffSnapshot = const ClientHandoffSnapshot();

  final _handoffChanges = StreamController<ClientHandoffEvent>.broadcast();

  /// Последний снимок запросов агента к этому устройству.
  ///
  /// Хранится, чтобы после переподключения или открытия оболочки карточка не
  /// зависела от того, успело ли прийти событие.
  DeviceRequestSnapshot _deviceRequestSnapshot = const DeviceRequestSnapshot();

  final _deviceRequestChanges =
      StreamController<DeviceRequestEvent>.broadcast();

  /// Поддерживает ли сервер адресные запросы к устройству.
  var _supportsDeviceRequests = false;

  final _closedGrants = StreamController<CompanionGrantClosed>.broadcast();
  final _receivedUploads =
      StreamController<CompanionUploadReceived>.broadcast();

  final _guestHandoffChanges = StreamController<GuestHandoffUpdate>.broadcast();

  final _agentOverviewChanges = StreamController<AgentOverview>.broadcast();
  AgentOverview _agentOverview = AgentOverview.empty;

  final _attentionChanges = StreamController<AttentionSnapshot>.broadcast();
  AttentionSnapshot _attentionSnapshot = AttentionSnapshot.empty;

  /// Поддерживает ли подключённый сервер отложенные напоминания.
  ///
  /// Старый демон не присылает в снимке входящих поле `snoozed`, поэтому до
  /// первого снимка действие «Напомнить позже» скрыто. Новый сервер присылает
  /// поле всегда, даже с пустым списком.
  bool _supportsSnooze = false;

  /// Сроки напоминаний, о которых сообщил сервер.
  ///
  /// Отдельный поток от снимка: возвращение чата во входящие уже видно по
  /// `chatStatusChanged`, а это событие объясняет, почему чат вернулся, и
  /// позволяет показать системное напоминание.
  final _attentionDue = StreamController<String>.broadcast();
  final _pauseDigestDue = StreamController<AttentionDigest>.broadcast();

  /// Поддерживает ли подключённый сервер общую паузу уведомлений.
  ///
  /// Признак — поле `pause` в снимке входящих: новый сервер присылает его
  /// даже со значением null, старый не присылает вовсе.
  bool _supportsPause = false;

  final _reconnects = StreamController<void>.broadcast();

  /// Поток продолжился с журнала без полной сверки.
  ///
  /// Отдельно от [reconnects]: подписчикам не нужно перечитывать уже
  /// загруженные данные, но тот, кто не успел загрузить состояние до обрыва,
  /// иначе не получит его из повторённых событий.
  final _resumes = StreamController<void>.broadcast();
  bool _reconnectPending = false;

  /// Нужно ли при ближайшей сверке будить открытый чат.
  ///
  /// `_notifyReconnect` и `_notifyResume` схлопываются в одну микрозадачу.
  /// Тяжёлая сверка важнее лёгкой: если за это время случился настоящий
  /// разрыв, чат должен перечитать снимок.
  bool _reconnectHeavyPending = false;

  /// SSE-поток оборвался и ещё не восстановлен.
  ///
  /// Пока флаг поднят, успешный REST-ответ не переводит статус в
  /// [AgentStatus.online]: события всё ещё не доставляются, и UI не должен
  /// показывать «на связи» до нового потока. Снимается только при получении
  /// очередного SSE-ответа со статусом 200.
  bool _streamBroken = false;

  /// Номер последнего запроса списка сессий. Ответы старых запросов не должны
  /// перезаписывать более новый снимок.
  int _clientSessionsRefreshSequence = 0;

  /// Последняя применённая ревизия снимка присутствия.
  ///
  /// Событие `clientSessionsChanged` несёт снимок целиком, но HTTP-ответ
  /// мог быть отправлен раньше события. Сравнение ревизий не даёт старому
  /// ответу перезаписать свежий снимок и наоборот.
  int _clientSessionsRevision = -1;

  /// Последний принятый снимок списка сессий.
  ///
  /// Хранится отдельно, потому что отклонённый устаревший ответ нельзя отдавать
  /// вызывающему: иначе вызывающий применил бы его к своему состоянию в обход
  /// защиты от гонки.
  List<ClientSessionView> _clientSessions = const [];
  final _catalogChanges = StreamController<ModelCatalogState>.broadcast();
  final _runtimeChanges = StreamController<ModelRuntimeState>.broadcast();
  final _localModelsChanges = StreamController<LocalModelsState>.broadcast();
  final _pinnedChanges = StreamController<List<String>>.broadcast();
  final _settingsChanges = StreamController<void>.broadcast();
  final _mcpStateChanges = StreamController<McpServerState>.broadcast();
  final _stateChanges = StreamController<String>.broadcast();
  final _draftChanges = StreamController<String>.broadcast();
  final _draftCrdtChanges = StreamController<DraftCrdtUpdate>.broadcast();
  final _draftPresenceChanges = StreamController<DraftCursor>.broadcast();
  final _draftPresenceLeft = StreamController<DraftPresenceLeft>.broadcast();

  /// Области, о которых уже сообщили, но ещё не отдали подписчикам.
  ///
  /// Всплеск `stateAreaChanged` или несколько сообщений подряд приходят
  /// почти одновременно. Склейка не даёт списку чатов перечитываться на
  /// каждое событие, а подписчикам — получать промежуточные снимки.
  final _pendingStateAreas = <String>{};
  Timer? _stateFlushTimer;
  McpSnapshot? _mcpSnapshot;

  static const _uuid = Uuid();

  var _eventsStarted = false;
  var _disposed = false;
  final _eventsReady = Completer<void>();

  @override
  AgentStatus get status => _status;

  @override
  Stream<AgentStatus> get statusChanges => _statusChanges.stream;

  @override
  Future<bool> checkConnection() async {
    try {
      final response = await _client
          .get(
            _url('/health'),
            headers: {...clientHeaders, 'x-request-id': _uuid.v4()},
          )
          .timeout(const Duration(seconds: 5));
      final online = response.statusCode == 200;
      if (online && response.body.isNotEmpty) {
        try {
          final body = jsonDecode(response.body);
          if (body is Map && body['instanceId'] is String) {
            _trackInstance(body['instanceId'] as String);
          }
        } on FormatException {
          // Health может быть от старого сервера без instanceId.
        }
      }
      _setStatus(
        online && !_streamBroken ? AgentStatus.online : AgentStatus.offline,
      );
      return online;
    } on Object {
      _setStatus(AgentStatus.offline);
      return false;
    }
  }

  @override
  Set<String> get runningChatIds => Set.unmodifiable(_running);

  @override
  Set<String> get waitingChatIds => Set.unmodifiable(_waiting);

  @override
  Future<AgentOverview> agentOverview() async {
    final json = await _get('/agent/overview');
    final snapshot = _agentOverviewFrom(json);
    // Ответ на запрос не рассылается в `agentOverviewChanges`: это не
    // push-событие, и подписчик не должен принимать свой же запрос за чужое
    // изменение. High-water ревизии всё равно поднимаем, чтобы запоздавшее
    // SSE-событие не перетерло уже прочитанный снимок.
    if (snapshot.revision >= _agentOverview.revision) {
      _agentOverview = snapshot;
    }
    return snapshot;
  }

  @override
  Stream<AgentOverview> get agentOverviewChanges =>
      _agentOverviewChanges.stream;

  /// Ответ `GET /agent/overview` мог прийти после SSE-события: без проверки
  /// ревизии старый HTTP-ответ вернул бы уже снятый ход.
  void _applyAgentOverview(AgentOverview snapshot) {
    if (snapshot.revision < _agentOverview.revision) return;
    _agentOverview = snapshot;
    if (!_agentOverviewChanges.isClosed) {
      _agentOverviewChanges.add(snapshot);
    }
  }

  @override
  Future<AttentionSnapshot> attention() async {
    final json = await _get('/attention');
    // Наличие поля, а не пустота списка: старый сервер его не присылает вовсе.
    _supportsSnooze = json.containsKey('snoozed');
    _supportsPause = json.containsKey('pause');
    final snapshot = _attentionSnapshotFrom(json);
    _applyAttention(snapshot);
    return snapshot;
  }

  @override
  bool get supportsSnooze => _supportsSnooze;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _attentionChanges.stream;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    // Origin подписывает сервер своей сессией: клиент не выбирает устройство.
    await _send('DELETE', '/attention/$chatId');
  }

  @override
  bool get supportsUndo => _supportsUndo;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async {
    final json = await _get('/actions');
    final actions = _undoActionsFrom(json);
    _applyUndoActions(actions);
    _supportsUndo = true;
    return actions;
  }

  @override
  Stream<List<ActionUndo>> get undoChanges => _undoChanges.stream;

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    final json = await _send('POST', '/actions/$id/undo');
    _applyUndoActions(_undoActionsFrom(json));
    _supportsUndo = true;
  }

  static List<ActionUndo> _undoActionsFrom(Object? json) {
    if (json is! Map) return const [];
    return [
      for (final item in json['actions'] as List? ?? const [])
        if (item is Map) ActionUndo.fromJson(Map<String, dynamic>.from(item)),
    ];
  }

  void _applyUndoActions(List<ActionUndo> actions) =>
      _publishUndoActions(actions);

  Future<void> _refreshUndoQuietly() async {
    // Без сессии запрос всё равно потребует рукопожатия: не превращаем
    // обновление журнала в лишнюю попытку подключения к недоверенному серверу.
    if (_sessionId == null) return;
    try {
      final json = await _get('/actions');
      _supportsUndo = true;
      _applyUndoActions(_undoActionsFrom(json));
    } on Object {
      // Старый сервер или обрыв: следующее событие повторит попытку.
    }
  }

  void _publishUndoActions(List<ActionUndo> actions) {
    if (!_undoChanges.isClosed) _undoChanges.add(actions);
  }

  @override
  Future<AttentionDigest> attentionDigest() async {
    final json = await _get('/attention/digest');
    return _attentionDigestFrom(json);
  }

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) async {
    try {
      await _send(
        'PUT',
        '/attention/$chatId/snooze',
        body: {'until': until.toUtc().toIso8601String()},
      );
      _supportsSnooze = true;
    } on AgentApiException catch (error) {
      // Сервер без маршрута: интерфейс должен убрать действие, а не повторять
      // заведомо неуспешный запрос.
      if (_isMissingSnoozeRoute(error)) _supportsSnooze = false;
      rethrow;
    }
  }

  @override
  Future<void> unsnoozeAttention(String chatId) async {
    try {
      await _send('DELETE', '/attention/$chatId/snooze');
      _supportsSnooze = true;
    } on AgentApiException catch (error) {
      if (_isMissingSnoozeRoute(error)) _supportsSnooze = false;
      rethrow;
    }
  }

  /// Ошибка означает, что подключённый сервер не знает маршрут напоминаний.
  ///
  /// `404 chat_not_found` сюда не входит: это ответ нового сервера на
  /// откладывание несуществующего чата, и он не должен скрывать действие.
  static bool _isMissingSnoozeRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  @override
  Stream<String> get attentionDue => _attentionDue.stream;

  @override
  bool get supportsPause => _supportsPause;

  @override
  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async {
    try {
      await _send(
        'PUT',
        '/attention/pause',
        body: {'until': until.toUtc().toIso8601String(), 'reason': reason.name},
      );
      _supportsPause = true;
    } on AgentApiException catch (error) {
      if (_isMissingPauseRoute(error)) _supportsPause = false;
      rethrow;
    }
  }

  @override
  Future<void> resumeNotifications() async {
    try {
      await _send('DELETE', '/attention/pause');
      _supportsPause = true;
    } on AgentApiException catch (error) {
      if (_isMissingPauseRoute(error)) _supportsPause = false;
      rethrow;
    }
  }

  @override
  Stream<AttentionDigest> get pauseDigestDue => _pauseDigestDue.stream;

  /// Ошибка означает, что подключённый сервер не знает маршрут паузы.
  static bool _isMissingPauseRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  /// Применяет снимок, только если он не старше уже показанного.
  ///
  /// Ответ `GET /attention` мог прийти после SSE-события: без проверки
  /// ревизии старый снимок вернул бы уже закрытую карточку.
  void _applyAttention(AttentionSnapshot snapshot) {
    if (snapshot.revision < _attentionSnapshot.revision) return;
    _attentionSnapshot = snapshot;
    if (!_attentionChanges.isClosed) _attentionChanges.add(snapshot);
  }

  @override
  Stream<AgentEvent> get events => _events.stream;

  /// Поток событий одного чата и подписка на его тяжёлые SSE-события.
  ///
  /// Поток широковещательный, как и у локальной сессии: несколько слушателей
  /// получают одни и те же события. Пока поток слушают, чат входит в набор
  /// подписок сервера: только для него приходят дельты ответа, полная очередь
  /// и сообщения. После последнего слушателя набор сжимается, и окно
  /// перестаёт получать чужой трафик.
  Stream<AgentEvent> _chatEvents(String chatId) {
    late StreamController<AgentEvent> controller;
    StreamSubscription<AgentEvent>? upstream;

    void subscribe() {
      _chatSubscriptions.update(
        chatId,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      unawaited(_syncChatSubscriptions());
      upstream = _events.stream
          .where((event) => event.chatId == chatId)
          .listen(
            controller.add,
            onError: (Object error, StackTrace stack) =>
                controller.addError(error, stack),
            onDone: () => unawaited(controller.close()),
          );
    }

    void unsubscribe() {
      // Захватываем подписку до нового onListen: широковещательный поток
      // можно слушать повторно, и старый onCancel не должен отменить новый.
      final current = upstream;
      upstream = null;
      final remaining = (_chatSubscriptions[chatId] ?? 1) - 1;
      if (remaining <= 0) {
        _chatSubscriptions.remove(chatId);
      } else {
        _chatSubscriptions[chatId] = remaining;
      }
      unawaited(_syncChatSubscriptions());
      unawaited(current?.cancel());
    }

    controller = StreamController<AgentEvent>.broadcast(
      onListen: subscribe,
      onCancel: unsubscribe,
    );
    return controller.stream;
  }

  /// Отправляет серверу актуальный набор открытых чатов.
  ///
  /// Запросы сериализуются: если набор изменился во время отправки, уходит
  /// последнее состояние, а не накопленная очередь. Так сервер не получает
  /// промежуточный набор после свежего из-за перестановки сети.
  Future<void> _syncChatSubscriptions() {
    if (_disposed) return Future<void>.value();
    _subscriptionsDirty = true;
    final inFlight = _subscriptionsInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _subscriptionsInFlight = done.future;
    unawaited(_drainChatSubscriptions(done));
    return done.future;
  }

  /// Завершается, когда сервер получил актуальный набор открытых чатов.
  ///
  /// Обычно ждать не нужно: снимок чата читается после подписки. Метод нужен
  /// сценариям и тестам, где важно не потерять самое первое тяжёлое событие,
  /// пришедшее сразу после открытия потока.
  Future<void> syncChatSubscriptions() => _syncChatSubscriptions();

  Future<void> _drainChatSubscriptions(Completer<void> done) async {
    try {
      while (_subscriptionsDirty && !_disposed) {
        _subscriptionsDirty = false;
        final chatIds = _chatSubscriptions.keys.toList()..sort();
        try {
          await _send(
            'PUT',
            '/client/subscriptions',
            body: {'chatIds': chatIds},
          );
        } on Object {
          // Старый сервер не знает маршрут, а сеть может быть недоступна.
          // Следующее открытие чата или переподключение повторит попытку.
          break;
        }
      }
    } finally {
      _subscriptionsInFlight = null;
      if (!done.isCompleted) done.complete();
    }
  }

  @override
  Stream<ApprovalRequest> get approvals => _approvals.stream;

  @override
  Stream<UserQuestion> get questions => _questions.stream;

  @override
  Stream<InteractionDraftChange> get interactionDrafts =>
      _interactionDraftChanges.stream;

  @override
  Stream<EditFileChangesRequest> get editChanges => _editChanges.stream;

  @override
  Stream<InteractionResolution> get resolutions => _resolutions.stream;

  @override
  Stream<List<ClientSessionView>> get clientSessions =>
      _clientSessionChanges.stream;

  @override
  Stream<List<ClientDeviceView>> get clientDevices =>
      _clientDeviceChanges.stream;

  @override
  bool get supportsClientDevices => _supportsClientDevices;

  @override
  bool get supportsApprovalPolicy => _supportsApprovalPolicy;

  @override
  bool get supportsDevicePush => _supportsDevicePush;

  @override
  bool get supportsControl => _supportsControl;

  /// Умеет ли сервер продолжать SSE с пропущенных событий.
  ///
  /// Не часть публичного интерфейса `AgentApi`: это транспортная деталь
  /// клиента, но тесты и диагностика могут её прочитать.
  bool get supportsSseReplay => _supportsSseReplay;

  @override
  bool get canResumeStream => _canReplayAfterBreak;

  @override
  Stream<SharedResource> get sharedStateChanges =>
      _stateChanges.stream.expand((area) {
        // После обрыва перечитываем все ресурсы: часть событий могла не дойти.
        if (area == 'reconnect') return SharedResource.values;
        final resource = SharedResource.fromArea(area);
        return resource == null ? const <SharedResource>[] : [resource];
      });

  /// Поток оборвался или восстановился, либо сервер перезапустился.
  ///
  /// Подписчики перечитывают снимки в обоих случаях: после обрыва часть
  /// событий могла не дойти, а после восстановления нужен ещё один снимок,
  /// чтобы догнать то, что случилось до нового потока.
  @override
  Stream<void> get reconnects => _reconnects.stream;

  /// Поток догнал журнал без полной сверки.
  @override
  Stream<void> get resumes => _resumes.stream;

  /// Изменения настроек, включая пришедшие из другого окна.
  @override
  Stream<void> get settingsChanges => _settingsChanges.stream;

  Future<void> _refreshClientSessionsQuietly() async {
    try {
      await refreshClientSessions();
    } on Object {
      // Следующее событие или открытие чата попробует снова.
    }
  }

  /// Читает список сессий.
  ///
  /// Снимок — это состояние на момент ответа. Если два запроса уйдут
  /// одновременно, более старый ответ может прийти позже и перезаписать
  /// свежий: один экран покажет трёх клиентов, другой двух. Поэтому ответ
  /// применяется, только если после его отправки не начался более новый запрос.
  ///
  /// Возвращается последний принятый снимок. Устаревший ответ не отдаётся
  /// вызывающему даже как результат: применять его к своему состоянию нельзя.
  /// Снимок с уже применённой ревизией тоже не публикуется в
  /// [clientSessions]: подписчик, который сам запросил обновление, иначе
  /// получал бы событие на каждый свой запрос и мог зациклиться.
  @override
  Future<List<ClientSessionView>> refreshClientSessions() async {
    final sequence = ++_clientSessionsRefreshSequence;
    final json = await _get('/client/sessions');
    final sessions = _clientSessionsFrom(json);
    if (sequence != _clientSessionsRefreshSequence) return _clientSessions;
    if (json['supportsControl'] == true) _supportsControl = true;
    if (json['supportsHandoff'] == true) _supportsHandoff = true;
    if (json['supportsWorkspace'] == true) _supportsWorkspace = true;
    if (json['supportsFollow'] == true) _supportsFollow = true;
    if (json['supportsMonitor'] == true) _supportsMonitor = true;
    if (json['supportsSideChats'] == true) _supportsSideChats = true;
    if (json['supportsHostHandoff'] == true) _supportsHostHandoff = true;
    if (json['supportsRunControl'] == true) _supportsRunControl = true;
    if (json['supportsDeviceRequests'] == true) {
      _supportsDeviceRequests = true;
    }
    if (json['supportsCompanionUpload'] == true) {
      _supportsCompanionUpload = true;
    }
    if (json['supportsGuestHandoff'] == true) {
      _supportsGuestHandoff = true;
    }
    if (json['supportsSseReplay'] == true) _supportsSseReplay = true;
    if (json['supportsUndo'] == true) _supportsUndo = true;
    if (json['supportsApprovalPolicy'] == true) {
      _supportsApprovalPolicy = true;
    }
    final revision = json['presenceRevision'];
    if (revision is num && revision.toInt() < _clientSessionsRevision) {
      return _clientSessions;
    }
    var announced = true;
    if (revision is num) {
      final value = revision.toInt();
      // Одинаковая ревизия — тот же снимок. Повторная отправка в поток
      // заставила бы подписчиков, которые сами же запросили обновление
      // (например, ProfileNoticeBridge), бесконечно его пересматривать.
      announced = value > _clientSessionsRevision;
      _clientSessionsRevision = value;
    }
    _clientSessions = sessions;
    _applyClientDevices(json);
    if (announced && !_clientSessionChanges.isClosed) {
      _clientSessionChanges.add(sessions);
    }
    return sessions;
  }

  @override
  bool get supportsCapabilitiesUpdate => _supportsCapabilitiesUpdate;

  /// Читает сохранённую ревизию манифеста.
  ///
  /// Битая или отрицательная запись считается отсутствующей: нумерация должна
  /// продолжиться, а не сломать рукопожатие.
  int _storedCapabilitiesRevision() {
    final raw = _sessionStore.read(_capabilitiesRevisionKey);
    if (raw == null) return 0;
    final parsed = int.tryParse(raw);
    return parsed == null || parsed < 0 ? 0 : parsed;
  }

  /// Запоминает ревизию и сохраняет её между перезагрузками.
  ///
  /// Номер только растёт: ответ сервера и локальный инкремент могут прийти в
  /// любом порядке, а откат снова сделал бы текущий манифест «устаревшим».
  void _rememberCapabilitiesRevision(int revision) {
    if (revision <= _capabilitiesRevision) return;
    _capabilitiesRevision = revision;
    _sessionStore.write(_capabilitiesRevisionKey, '$revision');
  }

  @override
  Future<void> updateCapabilities(DeviceCapabilities capabilities) {
    _pendingCapabilities = capabilities;
    _capabilitiesDirty = true;
    final inFlight = _capabilitiesInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _capabilitiesInFlight = done.future;
    unawaited(_drainCapabilities(done));
    return done.future;
  }

  /// Отправляет накопленные изменения манифеста по одному запросу.
  ///
  /// Разрешение на камеру и событие жизненного цикла могут прийти подряд:
  /// отправлять каждое отдельно незачем. Пока запрос летит, следующее
  /// состояние только помечается грязным, и цикл отправит последнее.
  Future<void> _drainCapabilities(Completer<void> done) async {
    try {
      while (_capabilitiesDirty && !_disposed) {
        _capabilitiesDirty = false;
        final next = _pendingCapabilities;
        if (next == null) continue;
        await _sendCapabilities(next);
      }
    } finally {
      _capabilitiesInFlight = null;
      if (!done.isCompleted) done.complete();
    }
  }

  /// Публикует один манифест и принимает серверное состояние.
  ///
  /// Локальное значение ставится сразу: интерфейс не должен ждать сети, чтобы
  /// перестать показывать отозванное действие. Ответ авторитетен: при
  /// конфликте ревизий сервер возвращает свой манифест, и клиент догоняет его,
  /// а не остаётся со своим. Принятый номер сохраняется в [ClientSessionStore]:
  /// после перезагрузки клиент продолжает нумерацию, а не шлёт ноль.
  Future<void> _sendCapabilities(DeviceCapabilities capabilities) async {
    _capabilities = capabilities;
    try {
      await _ensureSession();
      if (_disposed || _sessionId == null) return;
      _rememberCapabilitiesRevision(_capabilitiesRevision + 1);
      final revision = _capabilitiesRevision;
      final json = await _send(
        'PUT',
        '/client/capabilities',
        body: {
          'capabilitiesRevision': revision,
          'capabilities': capabilities.toJson(),
        },
      );
      _supportsCapabilitiesUpdate = true;
      if (json is Map) {
        final accepted = json['capabilitiesRevision'];
        if (accepted is num && accepted.isFinite) {
          _rememberCapabilitiesRevision(accepted.toInt());
        }
        final manifest = DeviceCapabilities.fromJson(json['capabilities']);
        if (manifest != null) _capabilities = manifest;
      }
    } on AgentApiException catch (error) {
      // Старый демон не знает маршрута: повторять бессмысленно. Сеть и
      // временные ошибки сервера оставляют возможность включённой, чтобы
      // следующее изменение попробовало снова.
      if (error.status == 404 || error.status == 405) {
        _supportsCapabilitiesUpdate = false;
        return;
      }
    } on Object {
      // Следующее изменение или рукопожатие синхронизирует манифест.
    }
  }

  /// Закрывает другое подключение по fingerprint из списка экранов.
  ///
  /// Сырой `sessionId` клиенту неизвестен, поэтому маршрут принимает тот же
  /// короткий fingerprint, который отдаёт `GET /client/sessions`. Сервер
  /// отвечает `204` и для уже исчезнувшей сессии: устаревший список не должен
  /// превращать уборку в ошибку. Список перечитывается сразу, чтобы диалог
  /// обновился даже без живого SSE.
  @override
  Future<void> closeClientSession(String id) async {
    await _send('DELETE', '/client/sessions/${Uri.encodeComponent(id)}');
    await _refreshClientSessionsQuietly();
  }

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Маршрут идемпотентен. После успеха список перечитывается сразу: если SSE
  /// задержался, шапка и список экранов всё равно покажут новый выбор.
  @override
  Future<void> takeControl(String deviceKey) async {
    await _send(
      'PUT',
      '/client/devices/${Uri.encodeComponent(deviceKey)}/control',
    );
    _supportsControl = true;
    await _refreshClientSessionsQuietly();
  }

  /// Снимает ручной выбор с устройства.
  ///
  /// Сервер отпускает выбор только у того устройства, которое было основным;
  /// повторный запрос ничего не меняет.
  @override
  Future<void> releaseControl(String deviceKey) async {
    await _send(
      'DELETE',
      '/client/devices/${Uri.encodeComponent(deviceKey)}/control',
    );
    _supportsControl = true;
    await _refreshClientSessionsQuietly();
  }

  @override
  bool get supportsHandoff => _supportsHandoff;

  @override
  bool get supportsWorkspace => _supportsWorkspace;

  /// Умеет ли подключённый сервер режим слежения вторым экраном.
  ///
  /// Не входит в [ClientHandoffApi]: источник проверяет не сервер, а манифест
  /// целевого экрана. Поле оставлено публичным для диагностики и будущих
  /// поверхностей, которые не открывают диалог экранов.
  bool get supportsFollow => _supportsFollow;

  @override
  bool get supportsSideChats => _supportsSideChats;

  @override
  bool get supportsHostHandoff => _supportsHostHandoff;

  /// Сервер отдаёт живой PTY и lease терминала.
  bool get supportsRunControl => _supportsRunControl;

  @override
  bool get supportsCompanionUpload => _supportsCompanionUpload;

  /// Открывает окно «Добавить с телефона» для черновика [chatId].
  ///
  /// Сервер возвращает короткоживущий секрет и короткий код. Ссылка строится
  /// на клиенте: так она указывает на тот адрес, по которому это устройство
  /// уже подключено, и не зависит от `Host` в запросе. Если демон задал
  /// публичный адрес (`baseUrl`), он важнее: за SSH-туннелем локальный
  /// `127.0.0.1` телефону недоступен.
  @override
  Future<CompanionUploadGrant> createCompanionGrant(
    String chatId, {
    List<String>? chatIds,
    bool deposit = false,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/client/companion/grants',
        body: {
          'chatId': chatId,
          if (deposit) 'deposit': true,
          'chatIds': ?chatIds,
        },
      );
      _supportsCompanionUpload = true;
      final map = _asMap(json);
      final secret = _string(map, 'secret');
      final code = _string(map, 'code');
      final path = _string(map, 'path');
      final base = _string(map, 'baseUrl');
      final expiresInMs = _int(map, 'expiresInMs');
      final root = base.isEmpty ? baseUri : Uri.parse(base);
      // Сохраняем префикс reverse proxy: `baseUrl` может быть
      // `https://host/pw`, и страница живёт по `/pw/companion`.
      final prefix = root.path.replaceAll(RegExp(r'/+$'), '');
      final page = path.isEmpty ? '/companion' : path;
      final link = root.replace(
        path: '$prefix$page',
        query: null,
        fragment: 's=$secret&c=$code',
      );
      return CompanionUploadGrant(
        id: _string(map, 'grantId'),
        url: link.toString(),
        code: code,
        // Остаток срока вычисляет сервер: часы устройства могут расходиться
        // с демоном, а QR должен жить ровно столько, сколько окно на сервере.
        expiresAt: expiresInMs > 0
            ? DateTime.now().toUtc().add(Duration(milliseconds: expiresInMs))
            : _time(map, 'expiresAt'),
        maxBytes: _int(map, 'maxBytes'),
        maxAttachments: _int(map, 'maxAttachments'),
        allowText: map['allowText'] == true,
        allowAttachments: map['allowAttachments'] == true,
        mode: map['mode'] == CompanionUploadMode.deposit.name
            ? CompanionUploadMode.deposit
            : CompanionUploadMode.draft,
        chats: _companionChats(map['chats']),
      );
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsCompanionUpload = false;
      rethrow;
    }
  }

  @override
  Future<void> revokeCompanionGrant(String grantId) async {
    await _send(
      'DELETE',
      '/client/companion/grants/${Uri.encodeComponent(grantId)}',
    );
  }

  @override
  bool get supportsGuestHandoff => _supportsGuestHandoff;

  /// Открывает гостевую ссылку на [chatId].
  ///
  /// Ссылка строится на клиенте, как и у загрузки с телефона: так она указывает
  /// на адрес, по которому это устройство уже подключено. Публичный адрес
  /// демона (`baseUrl`) важнее: за SSH-туннелем `127.0.0.1` чужому экрану
  /// недоступен.
  @override
  Future<GuestHandoffGrant> createGuestHandoff(
    String chatId,
    GuestHandoffScope scope,
  ) async {
    try {
      final json = await _send(
        'POST',
        '/client/handoff/guest',
        body: {'chatId': chatId, 'scope': scope.name},
      );
      _supportsGuestHandoff = true;
      final map = _asMap(json);
      final secret = _string(map, 'secret');
      final path = _string(map, 'path');
      final base = _string(map, 'baseUrl');
      final expiresInMs = _int(map, 'expiresInMs');
      final root = base.isEmpty ? baseUri : Uri.parse(base);
      // Сохраняем префикс reverse proxy: `baseUrl` может быть
      // `https://host/pw`, и страница живёт по `/pw/handoff`.
      final prefix = root.path.replaceAll(RegExp(r'/+$'), '');
      final page = path.isEmpty ? '/handoff' : path;
      final link = root.replace(
        path: '$prefix$page',
        query: null,
        fragment: 's=$secret',
      );
      return GuestHandoffGrant(
        id: _string(map, 'grantId'),
        url: link.toString(),
        chatId: _string(map, 'chatId'),
        chatTitle: _string(map, 'chatTitle'),
        scope: GuestHandoffScope.parse(map['scope']) ?? scope,
        // Остаток срока считает сервер: часы устройства могут расходиться,
        // а ссылка должна жить ровно столько, сколько запись на сервере.
        expiresAt: expiresInMs > 0
            ? DateTime.now().toUtc().add(Duration(milliseconds: expiresInMs))
            : _time(map, 'expiresAt'),
      );
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsGuestHandoff = false;
      rethrow;
    }
  }

  @override
  Future<void> confirmGuestHandoff(String grantId, String code) async {
    await _send(
      'POST',
      '/client/handoff/guest/${Uri.encodeComponent(grantId)}/confirm',
      body: {'code': code},
    );
  }

  @override
  Future<void> revokeGuestHandoff(String grantId) async {
    await _send(
      'DELETE',
      '/client/handoff/guest/${Uri.encodeComponent(grantId)}',
    );
  }

  @override
  Stream<GuestHandoffUpdate> get guestHandoffUpdates =>
      _guestHandoffChanges.stream;

  @override
  Stream<ClientHandoffEvent> get handoffEvents => _handoffChanges.stream;

  @override
  Stream<CompanionGrantClosed> get closedGrants => _closedGrants.stream;

  @override
  Stream<CompanionUploadReceived> get receivedUploads =>
      _receivedUploads.stream;

  /// Читает снимок handoff.
  ///
  /// Старый демон отвечает 404/501: признак поддержки снимается, действие в
  /// интерфейсе скрывается, а остальная синхронизация продолжает работать.
  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async {
    try {
      final json = await _get('/client/handoffs');
      _supportsHandoff = json['supportsHandoff'] == true;
      _supportsWorkspace = json['supportsWorkspace'] == true;
      final snapshot = _handoffSnapshotFrom(json);
      // Снимок заменяет локальное состояние целиком: события могли не дойти,
      // пока SSE был закрыт, и частичное слияние оставило бы фантомный запрос.
      _handoffSnapshot = snapshot;
      return snapshot;
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) {
        _supportsHandoff = false;
        _supportsWorkspace = false;
      }
      rethrow;
    }
  }

  /// Просит целевой экран продолжить чат.
  ///
  /// Ответ приходит до подтверждения: это ещё не передача, а запрос. Событие
  /// `handoffAccepted`/`handoffDeclined` придёт по SSE.
  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/client/handoff',
        body: {
          'chatId': chatId,
          'targetSession': targetSessionId,
          'mode': mode.wireName,
          'anchorSeq': ?anchorSeq,
          if (workspace) 'workspace': true,
        },
      );
      _supportsHandoff = true;
      return _handoffRequestFrom(_asMap(json));
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) {
        _supportsHandoff = false;
        _supportsWorkspace = false;
      }
      rethrow;
    }
  }

  @override
  Future<void> acceptHandoff(String handoffId) async {
    await _send(
      'POST',
      '/client/handoff/${Uri.encodeComponent(handoffId)}/accept',
    );
    await _refreshHandoffsQuietly();
  }

  @override
  Future<void> declineHandoff(String handoffId) async {
    await _send(
      'POST',
      '/client/handoff/${Uri.encodeComponent(handoffId)}/decline',
    );
    await _refreshHandoffsQuietly();
  }

  @override
  Future<void> cancelHandoff(String handoffId) async {
    // Снимок после отмены читает вызывающий: ему нужно знать, свободен ли чат
    // на самом деле, а второй запрос здесь был бы лишним.
    await _send('DELETE', '/client/handoff/${Uri.encodeComponent(handoffId)}');
  }

  Future<void> _refreshHandoffsQuietly() async {
    try {
      await refreshHandoffs();
    } on Object {
      // Следующее событие или переподключение повторит попытку.
    }
  }

  /// Событие handoff из SSE обновляет снимок и рассылается подписчикам.
  void _applyHandoffEvent(ClientHandoffEvent event) {
    if (event.revision < _handoffSnapshot.revision) return;
    final pending = [..._handoffSnapshot.pending];
    final outgoing = [..._handoffSnapshot.outgoing];
    final active = [..._handoffSnapshot.active];
    switch (event) {
      case ClientHandoffRequested():
        pending
          ..removeWhere((item) => item.id == event.request.id)
          ..add(event.request);
      case ClientHandoffAccepted():
        final index = pending.indexWhere((item) => item.id == event.handoffId);
        final request = index < 0 ? null : pending.removeAt(index);
        outgoing.removeWhere((item) => item.id == event.handoffId);
        if (event.mode == ClientHandoffMode.move) {
          final chatIds =
              event.workspace == null || event.workspace!.chats.isEmpty
              ? [event.chatId]
              : [for (final chat in event.workspace!.chats) chat.id];
          active.removeWhere((item) => chatIds.contains(item.chatId));
          for (final chatId in chatIds) {
            active.add(
              ClientHandoffOwnerView(
                handoffId: event.handoffId,
                chatId: chatId,
                ownerSessionId: event.toSessionId,
                ownerDeviceName: event.toDeviceName,
                mode: event.mode,
                generation: event.generation,
                acceptedAt: request?.createdAt ?? DateTime.now(),
                ownedByCurrent: event.byCurrentSession,
                revision: event.revision,
              ),
            );
          }
        }
      case ClientHandoffDeclined():
        pending.removeWhere((item) => item.id == event.handoffId);
        outgoing.removeWhere((item) => item.id == event.handoffId);
      case ClientHandoffCancelled():
        pending.removeWhere((item) => item.id == event.handoffId);
        outgoing.removeWhere((item) => item.id == event.handoffId);
      case ClientHandoffEnded():
        active.removeWhere((item) => item.chatId == event.chatId);
    }
    _handoffSnapshot = ClientHandoffSnapshot(
      pending: pending,
      outgoing: outgoing,
      active: active,
      revision: event.revision,
    );
    if (!_handoffChanges.isClosed) _handoffChanges.add(event);
  }

  static bool _isMissingHandoffRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  @override
  bool get supportsDeviceRequests => _supportsDeviceRequests;

  @override
  Stream<DeviceRequestEvent> get deviceRequestEvents =>
      _deviceRequestChanges.stream;

  /// Читает снимок запросов этого устройства.
  ///
  /// Устаревший ответ не возвращается вызывающему: события и HTTP-ответы идут
  /// вперемешку, и уже закрытый запрос не должен снова появиться карточкой.
  @override
  Future<DeviceRequestSnapshot> refreshDeviceRequests() async {
    try {
      final json = await _get('/client/device-requests');
      _supportsDeviceRequests =
          json['supportsDeviceRequests'] == true || _supportsDeviceRequests;
      final revision = _int(json, 'revision');
      final pending = <DeviceRequestView>[];
      final raw = json['pending'];
      if (raw is List) {
        for (final item in raw) {
          final request = DeviceRequestView.fromJson(item, revision: revision);
          if (request == null) continue;
          pending.add(request);
        }
      }
      final snapshot = DeviceRequestSnapshot(
        pending: pending,
        revision: revision,
      );
      if (snapshot.revision >= _deviceRequestSnapshot.revision) {
        _deviceRequestSnapshot = snapshot;
      }
      return _deviceRequestSnapshot;
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  @override
  Future<void> acceptDeviceRequest(
    String requestId, {
    Map<String, Object?> result = const {},
  }) async {
    try {
      await _send(
        'POST',
        '/client/device-requests/${Uri.encodeComponent(requestId)}/accept',
        body: {'result': result},
      );
      _supportsDeviceRequests = true;
      await _refreshDeviceRequestsQuietly();
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  @override
  Future<void> declineDeviceRequest(String requestId, {String? reason}) async {
    try {
      await _send(
        'POST',
        '/client/device-requests/${Uri.encodeComponent(requestId)}/decline',
        body: {'reason': ?reason},
      );
      _supportsDeviceRequests = true;
      await _refreshDeviceRequestsQuietly();
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  Future<void> _refreshDeviceRequestsQuietly() async {
    try {
      await refreshDeviceRequests();
    } on Object {
      // Следующее событие или переподключение повторит попытку.
    }
  }

  /// Обновляет снимок по SSE и рассылает событие подписчикам.
  void _applyDeviceRequestEvent(DeviceRequestEvent event) {
    if (event.revision < _deviceRequestSnapshot.revision) return;
    final pending = [..._deviceRequestSnapshot.pending];
    switch (event) {
      case DeviceRequested():
        pending
          ..removeWhere((item) => item.id == event.request.id)
          ..add(event.request);
      case DeviceRequestResolved():
        pending.removeWhere((item) => item.id == event.request.id);
    }
    _deviceRequestSnapshot = DeviceRequestSnapshot(
      pending: pending,
      revision: event.revision,
    );
    if (!_deviceRequestChanges.isClosed) _deviceRequestChanges.add(event);
  }

  @override
  Future<List<ClientDeviceView>> refreshClientDevices() async {
    try {
      final json = await _get('/client/devices');
      // Маршрут ответил: даже пустой список означает новый сервер.
      _supportsClientDevices = true;
      _applyClientDevices(json);
      return _clientDevices;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
  }

  /// Переименовывает устройство и обновляет снимок реестра.
  ///
  /// Список перечитывается, а не правится по ответу: вместе с именем сервер
  /// мог обновить последнюю активность и состав живых сессий. Сессии тоже
  /// перечитываются: подпись живого устройства берётся из снимка присутствия,
  /// и без нового снимка диалог показал бы старое имя, если событие SSE
  /// задержалось.
  @override
  Future<void> renameClientDevice(String id, String name) async {
    try {
      await _send(
        'PATCH',
        '/client/devices/${Uri.encodeComponent(id)}',
        body: {'name': name},
      );
      _supportsClientDevices = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<void> setClientDeviceApprovalPolicy(
    String id,
    DeviceApprovalPolicy policy, {
    required int expectedRevision,
    bool bootstrap = false,
  }) async {
    try {
      await _send(
        'PUT',
        '/client/devices/${Uri.encodeComponent(id)}/approval-policy',
        body: {
          'approvalPolicy': policy.wireName,
          'expectedRevision': expectedRevision,
          if (bootstrap) 'bootstrap': true,
          // Токен уходит только вместе с bootstrap и только у локального
          // профиля. Сервер требует его вместо одного лишь loopback.
          if (bootstrap && localBootstrapToken.isNotEmpty)
            'localToken': localBootstrapToken,
        },
      );
      _supportsClientDevices = true;
      _supportsApprovalPolicy = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) {
        _supportsClientDevices = false;
        _supportsApprovalPolicy = false;
      }
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<void> disconnectClientDevice(String id) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(id)}/sessions',
      );
      _supportsClientDevices = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  @override
  bool get supportsDeviceTrust => _supportsDeviceTrust;

  @override
  DeviceTrustState get trustState => _trustState;

  @override
  Stream<DeviceTrustState> get trustChanges => _trustChanges.stream;

  @override
  Stream<DevicePairingEvent> get pairingEvents => _pairingEvents.stream;

  @override
  Future<DeviceTrustState> refreshDeviceTrust() async {
    await refreshClientDevices();
    return _trustState;
  }

  @override
  Future<DevicePairingOffer> startDevicePairing() async {
    try {
      final json = await _send('POST', '/client/pairing/start');
      _supportsDeviceTrust = true;
      final map = _asMap(json);
      final id = map['id'];
      final code = map['code'];
      final expiresAt = _date(map['expiresAt']);
      if (id is! String ||
          id.isEmpty ||
          code is! String ||
          code.isEmpty ||
          expiresAt == null) {
        throw const AgentApiException(
          500,
          'bad_response',
          'pairing response is incomplete',
        );
      }
      return DevicePairingOffer(id: id, code: code, expiresAt: expiresAt);
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
  }

  @override
  Future<void> cancelDevicePairing(String id) async {
    await _send('DELETE', '/client/pairing/${Uri.encodeComponent(id)}');
  }

  @override
  Future<void> revokeDeviceTrust(String deviceId) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(deviceId)}/trust',
      );
      _supportsDeviceTrust = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<DeviceTrustUpdate> setTrustRequired(bool required) async {
    try {
      final json = await _send(
        'PUT',
        '/client/devices/trust',
        body: {'required': required, 'expectedRevision': _trustState.revision},
      );
      _supportsDeviceTrust = true;
      final map = _asMap(json);
      final state = DeviceTrustState(
        required: map['required'] == true,
        revision: map['revision'] is num
            ? (map['revision'] as num).toInt()
            : _trustState.revision + 1,
        degraded: map['trustDegraded'] == true,
        recoveryKeySet: map['recoveryKeySet'] == true,
        devicePaired: map['devicePaired'] == true || _trustState.devicePaired,
        canPairCurrentDevice: map['canPairCurrentDevice'] == true,
      );
      _applyTrustState(state);
      return DeviceTrustUpdate(
        state: state,
        recoveryKey: map['recoveryKey'] is String
            ? map['recoveryKey'] as String
            : null,
      );
    } on AgentApiException catch (error) {
      if (error.code == 'trust_revision_conflict') {
        // Снимок устарел: перечитываем, чтобы следующая попытка отправляла
        // актуальную ревизию, а не тот же отказ.
        await _refreshClientDevicesQuietly();
      }
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
  }

  @override
  Future<void> recoverDeviceTrust(String recoveryKey) async {
    final Object? json;
    try {
      json = await _sendRaw(
        'POST',
        '/client/trust/recover',
        body: {'recoveryKey': recoveryKey},
        session: null,
      );
    } on AgentApiException {
      _setStatus(AgentStatus.offline);
      rethrow;
    }
    final map = _asMap(json);
    _applyTrustState(
      DeviceTrustState(
        required: false,
        revision: map['revision'] is num
            ? (map['revision'] as num).toInt()
            : _trustState.revision,
        degraded: false,
        recoveryKeySet: false,
        canPairCurrentDevice: true,
      ),
    );
    // Сессии не было: открываем её заново уже без требования. Ключ уже
    // сгорел на сервере, поэтому отказ нового рукопожатия не делает
    // восстановление неуспешным: профиль догонит следующий повтор.
    try {
      await _restartSession();
    } on Object {
      // Ошибка уже отметила профиль офлайн; отдельного сообщения не нужно.
    }
  }

  @override
  Future<void> claimDevicePairing(String code) async {
    final Object? json;
    try {
      json = await _sendRaw(
        'POST',
        '/client/pairing/claim',
        body: {'code': code},
        session: null,
      );
    } on AgentApiException {
      // Без сессии профиль не «на связи», даже если сервер ответил отказом.
      _setStatus(AgentStatus.offline);
      rethrow;
    }
    final map = _asMap(json);
    final token = map['deviceToken'];
    if (token is! String || token.isEmpty) {
      throw const AgentApiException(
        500,
        'bad_response',
        'deviceToken is missing in pairing response',
      );
    }
    await _deviceCredentials.write(_deviceCredentialKey, token);
    _supportsDeviceTrust = true;
    await _restartSession();
  }

  @override
  Future<void> pairCurrentDevice() async {
    final json = await _send('POST', '/client/devices/self/pair');
    final map = _asMap(json);
    final token = map['deviceToken'];
    if (token is! String || token.isEmpty) {
      throw const AgentApiException(
        500,
        'bad_response',
        'deviceToken is missing in self-pairing response',
      );
    }
    await _deviceCredentials.write(_deviceCredentialKey, token);
    _supportsDeviceTrust = true;
    _applyTrustState(
      DeviceTrustState(
        required: _trustState.required,
        revision: _trustState.revision,
        degraded: _trustState.degraded,
        recoveryKeySet: _trustState.recoveryKeySet,
        devicePaired: true,
      ),
    );
    await _restartSession();
  }

  /// Начинает рукопожатие заново после смены ключа устройства.
  ///
  /// Текущая сессия могла остаться непроверенной, а сервер — уже пометить
  /// устройство доверенным. Сначала дожидаемся возможного рукопожатия без
  /// ключа (его мог начать `checkConnection`): single-flight вернул бы именно
  /// его, и результат зависел бы от гонки с таймером переподключения.
  Future<void> _restartSession() async {
    final pending = _sessionInFlight;
    if (pending != null) {
      try {
        await pending;
      } on Object {
        // Ожидаемый отказ без ключа: ниже начинаем рукопожатие заново.
      }
    }
    _sessionId = null;
    _sessionStore.delete(sessionKey);
    _sessionStore.delete(_resumeSecretKey);
    try {
      await _ensureSession();
    } on AgentApiException catch (error) {
      // Сервер отверг именно этот секрет: хранить мёртвый ключ незачем.
      if (error.code == 'device_not_trusted') {
        await _deviceCredentials.delete(_deviceCredentialKey);
      }
      rethrow;
    }
  }

  @override
  Future<DevicePushRegistration?> devicePush(String deviceId) async {
    try {
      final json = await _get(
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
      );
      _supportsDevicePush = true;
      return _devicePushFromEnvelope(json);
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
  }

  @override
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    try {
      await _send(
        'PUT',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
        body: {
          'token': token,
          'platform': platform,
          // Смещение зоны едет вместе с токеном: сервер не знает, где стоит
          // устройство, и иначе считал бы тихие часы в чужом времени.
          'utcOffsetMinutes': ?utcOffsetMinutes,
        },
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    try {
      await _send(
        'PATCH',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
        body: {
          'policy': policy.wireName,
          'quietHours': {
            'enabled': quietHours.enabled,
            'startMinutes': quietHours.startMinutes,
            'endMinutes': quietHours.endMinutes,
            'utcOffsetMinutes': quietHours.utcOffsetMinutes,
          },
          'expectedRevision': ?expectedRevision,
        },
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<void> revokeDevicePushToken(String deviceId) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  @override
  Future<void> testDevicePush(String deviceId) async {
    try {
      await _send(
        'POST',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push/test',
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
  }

  /// Достаёт настройки из конверта `{deviceId, push}`.
  DevicePushRegistration? _devicePushFromEnvelope(Map<String, dynamic> json) =>
      _devicePushRegistration(
        json['push'],
        deviceId: '${json['deviceId'] ?? ''}',
      );

  /// Разбирает объект push-настроек из снимка устройства или конверта.
  static DevicePushRegistration? _devicePushRegistration(
    Object? raw, {
    required String deviceId,
  }) {
    if (raw is! Map) return null;
    final quiet = raw['quietHours'];
    return DevicePushRegistration(
      deviceId: '${raw['deviceId'] ?? deviceId}',
      policy: DevicePushPolicy.parse(raw['policy']),
      quietHours: quiet is Map
          ? DeviceQuietHours(
              enabled: quiet['enabled'] == true,
              startMinutes: quiet['startMinutes'] is num
                  ? (quiet['startMinutes'] as num).toInt()
                  : 22 * 60,
              endMinutes: quiet['endMinutes'] is num
                  ? (quiet['endMinutes'] as num).toInt()
                  : 8 * 60,
              utcOffsetMinutes: quiet['utcOffsetMinutes'] is num
                  ? (quiet['utcOffsetMinutes'] as num).toInt()
                  : 0,
            )
          : const DeviceQuietHours(),
      hasToken: raw['hasToken'] == true,
      revision: raw['revision'] is num ? (raw['revision'] as num).toInt() : 0,
      platform: '${raw['platform'] ?? ''}',
      tokenUpdatedAt: _date(raw['tokenUpdatedAt']),
      revokedAt: _date(raw['revokedAt']),
    );
  }

  /// Ошибка означает, что подключённый сервер не знает маршруты устройств.
  ///
  /// `404 device_not_found` сюда не входит: это ответ нового сервера на
  /// переименование неизвестного устройства, и он не должен скрывать
  /// действие реестра.
  static bool _isMissingDevicesRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  Future<void> _refreshClientDevicesQuietly() async {
    try {
      await refreshClientDevices();
    } on Object {
      // Следующее событие присутствия или открытие списка повторит попытку.
    }
  }

  /// Применяет снимок реестра устройств из ответа или события.
  ///
  /// Публикует поток только при реальном изменении: снимок приходит вместе с
  /// каждым heartbeat-событием присутствия, и повторная отправка заставляла бы
  /// открытый список перестраиваться без причины.
  void _applyClientDevices(Map<String, dynamic> json) {
    final raw = json['devices'];
    if (raw is! List) return;
    // Поле присылает только новый сервер, даже когда список пуст.
    _supportsClientDevices = true;
    // Политика подтверждений появилась вместе с полем в строке устройства:
    // даже `none` означает новый сервер, старый поля не присылает.
    if (json['supportsApprovalPolicy'] == true ||
        raw.any((item) => item is Map && item.containsKey('approvalPolicy'))) {
      _supportsApprovalPolicy = true;
    }
    // Ключ `push` в строке устройства появился вместе с адресными
    // настройками. Даже `null` означает новый сервер: старый поля не
    // присылает вовсе.
    if (raw.any((item) => item is Map && item.containsKey('push'))) {
      _supportsDevicePush = true;
    }
    final devices = [
      for (final item in raw)
        if (item is Map) _clientDeviceView(Map<String, dynamic>.from(item)),
    ];
    final changed = !_sameClientDevices(_clientDevices, devices);
    _clientDevices = devices;
    if (changed && !_clientDeviceChanges.isClosed) {
      _clientDeviceChanges.add(devices);
    }
    // Новый сервер присылает настройку доверия даже при значении `false`.
    // Сопряжённость берём из ответа сервера: он знает, предъявило ли это
    // представление ключ. Запись в списке устройств говорит только о том, что
    // доверие на агенте ещё не отозвано, а клиент мог уже потерять ключ.
    if (json.containsKey('trustRequired')) {
      _supportsDeviceTrust = true;
      final paired = json['devicePaired'];
      _applyTrustState(
        DeviceTrustState(
          required: json['trustRequired'] == true,
          revision: json['trustRevision'] is num
              ? (json['trustRevision'] as num).toInt()
              : _trustState.revision,
          degraded: json['trustDegraded'] == true,
          recoveryKeySet: json['recoveryKeySet'] == true,
          devicePaired: paired is bool ? paired : _trustState.devicePaired,
          canPairCurrentDevice: json['canPairCurrentDevice'] == true,
        ),
      );
    }
  }

  /// Применяет настройку доверия и публикует её при изменении.
  void _applyTrustState(DeviceTrustState state) {
    if (state == _trustState) return;
    _trustState = state;
    if (!_trustChanges.isClosed) _trustChanges.add(state);
  }

  /// Применяет снимок присутствия из события, не делая отдельный запрос.
  ///
  /// Устаревший снимок отбрасывается по монотонной ревизии: событие и
  /// HTTP-ответ могут прийти в любом порядке.
  void _applyClientSessions(Map<String, dynamic> json) {
    if (json['supportsControl'] == true) _supportsControl = true;
    if (json['supportsHandoff'] == true) _supportsHandoff = true;
    if (json['supportsWorkspace'] == true) _supportsWorkspace = true;
    if (json['supportsFollow'] == true) _supportsFollow = true;
    if (json['supportsMonitor'] == true) _supportsMonitor = true;
    if (json['supportsSideChats'] == true) _supportsSideChats = true;
    if (json['supportsHostHandoff'] == true) _supportsHostHandoff = true;
    if (json['supportsRunControl'] == true) _supportsRunControl = true;
    if (json['supportsDeviceRequests'] == true) {
      _supportsDeviceRequests = true;
    }
    if (json['supportsCompanionUpload'] == true) {
      _supportsCompanionUpload = true;
    }
    if (json['supportsGuestHandoff'] == true) {
      _supportsGuestHandoff = true;
    }
    if (json['supportsSseReplay'] == true) _supportsSseReplay = true;
    if (json['supportsUndo'] == true) _supportsUndo = true;
    if (json['supportsApprovalPolicy'] == true) {
      _supportsApprovalPolicy = true;
    }
    final revision = json['presenceRevision'];
    if (revision is num) {
      final value = revision.toInt();
      if (value < _clientSessionsRevision) return;
      _clientSessionsRevision = value;
    }
    final sessions = _clientSessionsFrom(json);
    // Событие уже новее любого запроса, начатого до него. Увеличиваем номер,
    // чтобы запоздавший ответ не перезаписал этот снимок.
    _clientSessionsRefreshSequence++;
    _clientSessions = sessions;
    _applyClientDevices(json);
    if (!_clientSessionChanges.isClosed) {
      _clientSessionChanges.add(sessions);
    }
  }

  @override
  late final ChatStore chatStore = _RemoteChatStore(this);

  @override
  late final SettingsStore settings = _RemoteSettings(this);

  @override
  late final ProjectStore projectStore = _RemoteProjectStore(this);

  @override
  late final ProjectsStore projects = _RemoteProjects(this);

  @override
  late final ModelStore models = _RemoteModels(this);

  @override
  ModelRuntimeSource get modelRuntime => models;

  @override
  late final LocalModelsSource localModels = _RemoteLocalModels(this);

  @override
  late final HostStore hostStore = _RemoteHosts(this);

  late final _RemoteExec _remoteExec = _RemoteExec(this);

  @override
  late final ExecStore registry = _remoteExec;

  @override
  late final InteractionsStore broker = _RemoteInteractions(this);

  @override
  ChatSessionApi session(String chatId) => _RemoteChatSession(this, chatId);

  @override
  Future<AppLimits> limits() async => const AppLimits();

  @override
  Chat draftChat({required String hostId, Host? host}) {
    final now = DateTime.now();
    final policyName = settings.cached(SettingsRepository.keyDefaultPolicy);
    return Chat(
      id: _uuid.v4(),
      hostId: hostId,
      workspace: host?.defaultWorkspace,
      title: '',
      createdAt: now,
      updatedAt: now,
      policyMode:
          PolicyMode.values.asNameMap()[policyName ?? ''] ?? PolicyMode.ask,
    );
  }

  /// Завершается после установки первого SSE-соединения.
  Future<void> get eventsReady => _eventsReady.future;

  /// Открывает SSE-подписку. Вызывает менеджер профилей, а не сам конструктор:
  /// клиент может быть создан для проверки соединения без живого потока.
  Future<void> startEvents() async {
    if (_eventsStarted || _disposed) return;
    _eventsStarted = true;
    _setStatus(AgentStatus.connecting);
    unawaited(_listen());
  }

  Future<void> dispose() async {
    _disposed = true;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _stateFlushTimer?.cancel();
    _stateFlushTimer = null;
    _pendingStateAreas.clear();
    _chatSubscriptions.clear();
    final session = _sessionId;
    if (session != null) {
      try {
        // Явное закрытие не обязательно: TTL всё равно уберёт сессию. Но
        // при штатном выходе не оставляем её висеть до минуты.
        await _sendRaw(
          'DELETE',
          '/client/session',
          session: session,
        ).timeout(const Duration(seconds: 2));
      } on Object {
        // Сеть уже недоступна — сессия истечёт по TTL.
      }
      _sessionId = null;
      // Соседний экземпляр того же профиля мог за время ожидания пройти
      // рукопожатие и записать свой id. Стираем только свой.
      if (_sessionStore.read(sessionKey) == session) {
        _sessionStore.delete(sessionKey);
        _sessionStore.delete(_resumeSecretKey);
      }
    }
    await _statusChanges.close();
    await _sessionIdChanges.close();
    await _events.close();
    await _approvals.close();
    await _questions.close();
    await _editChanges.close();
    await _resolutions.close();
    await _interactionDraftChanges.close();
    await _clientSessionChanges.close();
    await _clientDeviceChanges.close();
    await _trustChanges.close();
    await _pairingEvents.close();
    await _handoffChanges.close();
    await _deviceRequestChanges.close();
    await _closedGrants.close();
    await _receivedUploads.close();
    await _guestHandoffChanges.close();
    await _agentOverviewChanges.close();
    await _attentionChanges.close();
    await _attentionDue.close();
    await _undoChanges.close();
    await _pauseDigestDue.close();
    await _reconnects.close();
    await _resumes.close();
    await _catalogChanges.close();
    await _runtimeChanges.close();
    await _localModelsChanges.close();
    await _pinnedChanges.close();
    await _settingsChanges.close();
    await _mcpStateChanges.close();
    await _stateChanges.close();
    await _draftChanges.close();
    await _draftCrdtChanges.close();
    await _draftPresenceChanges.close();
    await _draftPresenceLeft.close();
    _client.close();
  }

  @override
  Future<void> saveHost(
    Host host, {
    String? secret,
    String? privateKeyPem,
    Map<String, String>? environment,
    int? expectedRevision,
  }) async {
    await _send(
      'PUT',
      '/hosts/${host.id}',
      body: {
        ..._hostBody(host),
        'secret': ?secret,
        'privateKeyPem': ?privateKeyPem,
        'environment': ?environment,
        'expectedRevision': ?expectedRevision,
      },
    );
  }

  @override
  Future<void> deleteHost(String id) async {
    await _send('DELETE', '/hosts/$id');
  }

  @override
  Future<void> testHost(Host host) async {
    await _send('POST', '/hosts/${host.id}/test', body: _hostBody(host));
  }

  @override
  Future<List<Host>> hosts() async {
    final json = await _get('/hosts');
    return [
      for (final item in (json['hosts'] as List? ?? const []))
        _host(Map<String, dynamic>.from(item as Map)),
    ];
  }

  @override
  Stream<List<Chat>> watchChats() =>
      _watchStateList(load: chats, relevant: (area) => area == 'chats');

  @override
  Stream<List<Host>> watchHosts() =>
      _watchStateList(load: hosts, relevant: (area) => area == 'hosts');

  @override
  Future<List<Chat>> chats() async {
    final json = await _get('/chats');
    final chats = <Chat>[];
    for (final item in (json['chats'] as List? ?? const [])) {
      final map = Map<String, dynamic>.from(item as Map);
      final chat = _chat(map);
      chats.add(chat);
      _trackChatState(chat.id, map);
    }
    return chats;
  }

  @override
  Future<Chat?> chat(String id) async {
    try {
      final json = await _get('/chats/$id');
      final map = Map<String, dynamic>.from(json['chat'] as Map);
      // Состояние CRDT приходит рядом с чатом: в списке оно слишком тяжёлое,
      // а открытому экрану нужно для продолжения набора без потери чужих
      // символов.
      if (json['draftCrdt'] != null) map['draftCrdt'] = json['draftCrdt'];
      final chat = _chat(map);
      _trackChatState(chat.id, map);
      _syncCards(chat.id, json);
      await _loadGlobalSettings();
      await _loadChatState(chat.id);
      await _loadModels();
      return chat;
    } on AgentApiException catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<Chat> createChat(String hostId) async {
    final json = await _send('POST', '/chats', body: {'hostId': hostId});
    final map = Map<String, dynamic>.from(json as Map);
    final chat = _chat(map);
    _trackChatState(chat.id, map);
    return chat;
  }

  @override
  @override
  Future<void> saveChat(Chat chat) async {
    await _send('PUT', '/chats/${chat.id}', body: _chatBody(chat));
  }

  @override
  Future<void> renameChat(String chatId, String title) =>
      updateChat(chatId, title: title);

  @override
  Future<void> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    await _send(
      'PATCH',
      '/chats/$chatId',
      body: {
        'title': ?title,
        'model': ?model,
        'reasoning': ?reasoning?.name,
        'policyMode': ?policyMode?.name,
        'workspace': ?workspace,
        if (workspaceSpecified) 'workspaceSpecified': true,
      },
    );
  }

  @override
  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) =>
      chatStore.markRead(chatId, seq: seq, expectedRevision: expectedRevision);

  @override
  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  }) async {
    final query = Uri(
      queryParameters: {
        'targetHostId': targetHostId,
        'targetWorkspace': ?targetWorkspace,
      },
    ).query;
    final json = await _get('/chats/$chatId/host-handoff?$query');
    return _hostHandoffPreview(json);
  }

  @override
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    final json = await _send(
      'POST',
      '/chats/$chatId/host-handoff',
      body: {
        'targetHostId': targetHostId,
        'targetWorkspace': ?targetWorkspace,
        'expectedRevision': ?expectedRevision,
      },
    );
    final map = Map<String, dynamic>.from(json as Map);
    final chatJson = Map<String, dynamic>.from(map['chat'] as Map);
    final chat = _chat(chatJson);
    _trackChatState(chat.id, chatJson);
    return HostHandoffResult(
      chat: chat,
      workspaceCopied: map['workspaceCopied'] == true,
      workspace: map['workspace'] is String ? map['workspace'] as String : null,
      bytes: (map['bytes'] as num?)?.toInt() ?? 0,
    );
  }

  HostHandoffPreview _hostHandoffPreview(Map<String, dynamic> json) =>
      HostHandoffPreview(
        chatId: '${json['chatId'] ?? ''}',
        sourceHostId: '${json['sourceHostId'] ?? ''}',
        targetHostId: '${json['targetHostId'] ?? ''}',
        sourceWorkspace: json['sourceWorkspace'] is String
            ? json['sourceWorkspace'] as String
            : null,
        targetWorkspace: json['targetWorkspace'] is String
            ? json['targetWorkspace'] as String
            : null,
        sourceExists: json['sourceExists'] == true,
        targetExists: json['targetExists'] == true,
        targetEmpty: json['targetEmpty'] is bool
            ? json['targetEmpty'] as bool
            : null,
        workspaceTransfer: json['workspaceTransfer'] == true,
        maxBytes: (json['maxBytes'] as num?)?.toInt() ?? 0,
        issue:
            HostHandoffIssue.parse(json['issue']) ??
            (json['issue'] == null ? null : HostHandoffIssue.unknown),
      );

  @override
  Future<int> pendingScheduledTasks(
    String chatId, {
    String? untilMessageId,
  }) async {
    final suffix = untilMessageId == null
        ? ''
        : '?${Uri(queryParameters: {'untilMessageId': untilMessageId}).query}';
    final json = await _get('/chats/$chatId/scheduled-tasks$suffix');
    return (json['count'] as num?)?.toInt() ?? 0;
  }

  @override
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/chats/$chatId/forks',
        body: {
          'title': ?title,
          'untilMessageId': ?untilMessageId,
          if (copyPendingTasks) 'copyPendingTasks': true,
        },
      );
      final map = Map<String, dynamic>.from(json as Map);
      final chat = _chat(map);
      _trackChatState(chat.id, map);
      return chat;
    } on AgentApiException catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/chats/$chatId/side-chats',
        body: {'messageId': messageId, 'title': ?title},
      );
      final map = Map<String, dynamic>.from(json as Map);
      final chat = _chat(map);
      _trackChatState(chat.id, map);
      return chat;
    } on AgentApiException catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<List<Chat>> sideChats(String chatId) async {
    final json = await _get('/chats/$chatId/side-chats');
    final chats = <Chat>[];
    for (final item in (json['chats'] as List? ?? const [])) {
      final map = Map<String, dynamic>.from(item as Map);
      final chat = _chat(map);
      chats.add(chat);
      _trackChatState(chat.id, map);
    }
    return chats;
  }

  @override
  Future<List<String>> deleteChat(String chatId, {ActionOrigin? origin}) async {
    // Подпись действия — сессия на сервере, а не поле клиента.
    final json = await _send('DELETE', '/chats/$chatId');
    // Ответ мог прийти раньше события журнала: без отдельного чтения
    // «Отменить» не появилось бы, если SSE в этот момент переподключался.
    unawaited(_refreshUndoQuietly());
    _running.remove(chatId);
    _waiting.remove(chatId);
    final ids = json is Map
        ? [
            for (final id in json['chatIds'] as List? ?? const [])
              if (id is String) id,
          ]
        : const <String>[];
    // Старый сервер отвечал 204 без тела: открытый экран всё равно нужно
    // закрыть, поэтому корневой id подставляем сами.
    return ids.isEmpty ? [chatId] : ids;
  }

  @override
  Future<List<ChatMessage>> messages(String chatId) async {
    final json = await _get('/chats/$chatId/messages');
    return [
      for (final item in (json['messages'] as List? ?? const []))
        _message(Map<String, dynamic>.from(item as Map)),
    ];
  }

  @override
  Future<List<ToolRun>> runs(String chatId) async {
    final json = await _get('/chats/$chatId/runs');
    return [
      for (final item in (json['runs'] as List? ?? const []))
        _run(Map<String, dynamic>.from(item as Map)),
    ];
  }

  @override
  Future<List<SearchHit>> search(SearchQuery query) async {
    final params = {
      'q': query.text,
      'scope': query.scope.name,
      'limit': '${query.limit}',
      if (query.projectId != null) 'projectId': query.projectId!,
      if (query.chatId != null) 'chatId': query.chatId!,
    };
    final suffix = Uri(queryParameters: params).query;
    final json = await _get('/search?$suffix');
    return [
      for (final item in (json['hits'] as List? ?? const []))
        if (item is Map) _searchHit(Map<String, dynamic>.from(item)),
    ];
  }

  @override
  Future<void> openChat(String chatId) async {
    await _send('PUT', '/chats/$chatId/presence');
    await _trySyncSession(chatId);
    await _loadGlobalSettings();
    await _loadChatState(chatId);
    await _loadModels();
  }

  Future<void> _loadGlobalSettings() {
    if (_globalSettings != null) return Future<void>.value();
    return _settingsLoading ??= _fetchGlobalSettings().whenComplete(
      () => _settingsLoading = null,
    );
  }

  Future<void> _fetchGlobalSettings() async {
    try {
      _globalSettings = await _get('/settings');
      if (!_settingsChanges.isClosed) _settingsChanges.add(null);
    } on AgentApiException {
      // Настройки не критичны для чтения чата.
    }
  }

  /// Перечитывает настройки после изменения в другом клиенте. Событие
  /// отдаётся подписчикам только после успешного ответа: иначе UI увидел бы
  /// null вместо прежнего значения при временной ошибке.
  Future<void> _refreshSettingsFromRemote() async {
    try {
      final json = await _get('/settings');
      _globalSettings = json;
      final snapshot = _snapshotFrom(json);
      _snapshot = snapshot;
      _publishCatalog(snapshot.catalog);
      if (!_pinnedChanges.isClosed) _pinnedChanges.add(snapshot.pinnedModels);
      if (!_settingsChanges.isClosed) _settingsChanges.add(null);
    } on Object {
      // Следующее событие или открытие настроек попробует снова.
    }
  }

  Future<void> _refreshModelsFromRemote() async {
    try {
      await _loadModels();
      await _loadRuntime();
    } on Object {
      // Следующее событие или открытие моделей попробует снова.
    }
  }

  void _publishSettings([Map<String, dynamic>? patch]) {
    if (patch != null) {
      _globalSettings = {...?_globalSettings, ...patch};
    }
    if (!_settingsChanges.isClosed) _settingsChanges.add(null);
  }

  Future<void> _loadChatState(String chatId) async {
    try {
      final usage = await _get('/chats/$chatId/usage');
      _usageByChat[chatId] = usage;
      final project = await _get('/chats/$chatId/project');
      final raw = project['project'];
      _projectsByChat[chatId] = raw is Map
          ? _project(Map<String, dynamic>.from(raw))
          : null;
    } on AgentApiException {
      // Чат всё равно можно открыть.
    }
  }

  Future<void> _loadModels() async {
    try {
      _publishCatalog(_catalogFrom(await _get('/models')));
    } on AgentApiException {
      // Каталог не критичен для журнала.
    }
  }

  Future<void> _loadRuntime() async {
    try {
      _publishRuntime(
        ModelRuntimeState.fromJson(await _get('/models/runtime')),
      );
    } on AgentApiException {
      // Runtime не критичен для журнала: провайдер мог быть без него.
    }
  }

  void _publishRuntime(ModelRuntimeState runtime) {
    _runtime = runtime;
    if (!_runtimeChanges.isClosed) _runtimeChanges.add(runtime);
  }

  Future<void> _loadLocalModels() async {
    try {
      _publishLocalModels(
        LocalModelsState.fromJson(await _get('/models/files')),
      );
    } on AgentApiException {
      // Старый демон не умеет локальные модели: раздел просто скрыт.
      _publishLocalModels(const LocalModelsState(supported: false));
    }
  }

  void _publishLocalModels(LocalModelsState state) {
    _localModels = state;
    if (!_localModelsChanges.isClosed) _localModelsChanges.add(state);
  }

  @override
  Future<void> send(
    String chatId,
    String text, {
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    String? clientMessageId,
    // Удалённый сервер сам подписывает действие сессией рукопожатия:
    // клиент не должен выбирать, с какого устройства он выглядит.
    ActionOrigin? origin,
  }) async {
    await _send(
      'POST',
      '/chats/$chatId/messages',
      body: {
        'text': text,
        'sendNow': sendNow,
        'kind': kind.name,
        'attachments': [
          for (final attachment in attachments) _attachmentBody(attachment),
        ],
        'mentions': [for (final mention in mentions) mention.toJson()],
        // Идентификатор создаётся здесь, если вызывающий не сохранил свой.
        // Повтор того же тела запроса (например, после обновления сессии)
        // несёт тот же id, и сервер не создаёт второе сообщение.
        'clientMessageId': clientMessageId ?? _uuid.v4(),
      },
    );
    await _trySyncSession(chatId);
  }

  Future<void> _trySyncSession(String chatId) async {
    try {
      await _syncSession(chatId);
    } on Object {
      // Очередь — дополнительная информация; без неё чат всё равно работает.
    }
  }

  Future<void> _syncSession(String chatId) async {
    final json = await _get('/chats/$chatId/session');
    final revision = _int(json, 'queueRevision');
    final current = _queueRevisions[chatId] ?? 0;
    if (revision < current) return;
    _queueRevisions[chatId] = revision;
    _queues[chatId] = [
      for (final item in (json['queue'] as List? ?? const []))
        if (item is Map) _queuedPrompt(Map<String, dynamic>.from(item)),
    ];
    if (json['isRunning'] == true) {
      _running.add(chatId);
    } else {
      _running.remove(chatId);
    }
    final turn = json['turnSnapshot'];
    if (turn is Map) {
      _turnSnapshots[chatId] = _turnSnapshot(
        Map<String, dynamic>.from(turn),
        // Верхние поля повторяют снимок для старых сборок сервера и явно
        // называют состояние. Предпочитаем `turnSnapshot`, если он есть.
        paused: json['paused'] == true,
        pauseRequested: json['pauseRequested'] == true,
      );
    } else if (json['isRunning'] != true) {
      _turnSnapshots.remove(chatId);
    }
  }

  @override
  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    final query = reason == null || reason.isEmpty
        ? ''
        : '?reason=${Uri.encodeQueryComponent(reason)}';
    await _send('DELETE', '/chats/$chatId/turn$query');
  }

  /// Просит остановить ход на границе шага.
  ///
  /// [origin] не передаётся: удалённый сервер подписывает действие сессией
  /// рукопожатия. Принятый запрос сервер подтверждает событием `pauseChanged`,
  /// а сам ход завершается `turnFinished` с `end: paused`.
  @override
  Future<void> pause(String chatId, {ActionOrigin? origin}) async {
    await _send('POST', '/chats/$chatId/turn/pause');
  }

  @override
  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    final body = <String, Object?>{'action': action.name};
    if (reason != null) body['reason'] = reason;
    await _send('PUT', '/approvals/$id/decision', body: body);
    _approvalsById.remove(id);
    final chatId = _approvalChats.remove(id);
    if (chatId != null && !_hasPending(chatId)) _waiting.remove(chatId);
  }

  /// [answerId] приходит из действия системного уведомления; сервер по нему
  /// отличает повторную доставку от нового ответа.
  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) async {
    await _send(
      'PUT',
      '/questions/$id/answer',
      body: {'answer': text, 'answerId': answerId},
    );
    _questionsById.remove(id);
    final chatId = _questionChats.remove(id);
    if (chatId != null && !_hasPending(chatId)) _waiting.remove(chatId);
  }

  /// Сохраняет черновик ответа на вопрос по сети.
  ///
  /// Ошибки `409 draft_conflict` и `404 question_not_found` приходят как
  /// [AgentApiException] с сервера и не превращаются в пустой успех.
  Future<InteractionDraft> saveQuestionDraft(
    String id,
    String text, {
    int? expectedRevision,
  }) async {
    final json = await _send(
      'PUT',
      '/questions/$id/draft',
      body: {'text': text, 'expectedRevision': ?expectedRevision},
    );
    final draft = _interactionDraft(json is Map ? json['draft'] : null);
    final current = _questionsById[id];
    if (current != null && draft.revision >= current.answerDraft.revision) {
      _questionsById[id] = current.copyWith(answerDraft: draft);
    }
    return draft;
  }

  /// Сохраняет черновик причины отказа. Правила те же, что у вопроса.
  Future<InteractionDraft> saveApprovalDraft(
    String id,
    String text, {
    int? expectedRevision,
  }) async {
    final json = await _send(
      'PUT',
      '/approvals/$id/draft',
      body: {'text': text, 'expectedRevision': ?expectedRevision},
    );
    final draft = _interactionDraft(json is Map ? json['draft'] : null);
    final current = _approvalsById[id];
    if (current != null && draft.revision >= current.answerDraft.revision) {
      _approvalsById[id] = current.copyWith(answerDraft: draft);
    }
    return draft;
  }

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) async {
    await _send(
      'PUT',
      '/edit-file-changes/$id/decision',
      body: {'choice': choice.name},
    );
    _editsById.remove(id);
    final chatId = _editChats.remove(id);
    if (chatId != null && !_hasPending(chatId)) _waiting.remove(chatId);
  }

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async {
    await _syncCardsFromServer(chatId);
    return pendingApprovalsSync(chatId);
  }

  @override
  Future<List<UserQuestion>> pendingQuestions(String chatId) async {
    await _syncCardsFromServer(chatId);
    return pendingQuestionsSync(chatId);
  }

  @override
  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async {
    await _syncCardsFromServer(chatId);
    return pendingEditFileChangesSync(chatId);
  }

  List<ApprovalRequest> pendingApprovalsSync(String chatId) => [
    for (final value in _approvalsById.values)
      if (value.chatId == chatId) value,
  ];

  List<UserQuestion> pendingQuestionsSync(String chatId) => [
    for (final value in _questionsById.values)
      if (value.chatId == chatId) value,
  ];

  List<EditFileChangesRequest> pendingEditFileChangesSync(String chatId) => [
    for (final value in _editsById.values)
      if (value.chatId == chatId) value,
  ];

  Future<void> _syncCardsFromServer(String chatId) async {
    final json = await _get('/chats/$chatId');
    _syncCards(chatId, json);
  }

  /// Применяет черновик вопроса из SSE или ответа на сохранение.
  ///
  /// Ревизия монотонна: запоздавшее событие не должно вернуть старый текст.
  /// Карточки может уже не быть — тогда событие лишь сообщает экрану, что
  /// текст изменился, а живая карточка появится в следующем снимке.
  void _applyQuestionDraft(Map<String, dynamic> json) {
    final id = _string(json, 'questionId');
    final chatId = _string(json, 'chatId');
    final draft = _interactionDraft(json['draft']);
    final current = _questionsById[id];
    if (current != null) {
      if (draft.revision < current.answerDraft.revision) return;
      _questionsById[id] = current.copyWith(answerDraft: draft);
    }
    if (!_interactionDraftChanges.isClosed) {
      _interactionDraftChanges.add(
        InteractionDraftChange(
          kind: InteractionDraftKind.question,
          cardId: id,
          chatId: chatId,
          draft: draft,
        ),
      );
    }
  }

  /// Применяет черновик причины отказа. Правила те же, что у вопроса.
  void _applyApprovalDraft(Map<String, dynamic> json) {
    final id = _string(json, 'requestId');
    final chatId = _string(json, 'chatId');
    final draft = _interactionDraft(json['draft']);
    final current = _approvalsById[id];
    if (current != null) {
      if (draft.revision < current.answerDraft.revision) return;
      _approvalsById[id] = current.copyWith(answerDraft: draft);
    }
    if (!_interactionDraftChanges.isClosed) {
      _interactionDraftChanges.add(
        InteractionDraftChange(
          kind: InteractionDraftKind.approval,
          cardId: id,
          chatId: chatId,
          draft: draft,
        ),
      );
    }
  }

  void _syncCards(String chatId, Map<String, dynamic> json) {
    _approvalsById.removeWhere((_, value) => value.chatId == chatId);
    _questionsById.removeWhere((_, value) => value.chatId == chatId);
    _editsById.removeWhere((_, value) => value.chatId == chatId);
    // Карты для _hasPending хранят id, а не объекты. Если событие закрытия
    // потерялось при обрыве, без этой чистки бейдж ожидания останется навсегда.
    _approvalChats.removeWhere((_, value) => value == chatId);
    _questionChats.removeWhere((_, value) => value == chatId);
    _editChats.removeWhere((_, value) => value == chatId);
    for (final item in (json['approvals'] as List? ?? const [])) {
      final request = _approval(Map<String, dynamic>.from(item as Map));
      _approvalsById[request.id] = request;
      _approvalChats[request.id] = request.chatId;
    }
    for (final item in (json['questions'] as List? ?? const [])) {
      final question = _question(Map<String, dynamic>.from(item as Map));
      _questionsById[question.id] = question;
      _questionChats[question.id] = question.chatId;
    }
    for (final item in (json['editFileChanges'] as List? ?? const [])) {
      final request = _editChangesRequest(
        Map<String, dynamic>.from(item as Map),
      );
      _editsById[request.id] = request;
      _editChats[request.id] = request.chatId;
    }
    _waiting.removeWhere((id) => id == chatId && !_hasPending(chatId));
    if (_hasPending(chatId)) _waiting.add(chatId);
  }

  @override
  Future<void> resumeAfterRestart() => Future<void>.value();

  AgentSettingsSnapshot? _snapshot;

  @override
  Future<AgentSettingsSnapshot> load() async {
    final json = await _get('/settings');
    // Тот же ответ питает синхронный кэш `settings.cached`: новый чат строит
    // первый кадр до любых await и должен видеть модель по умолчанию.
    _globalSettings = json;
    _snapshot = _snapshotFrom(json);
    _publishCatalog(_snapshot!.catalog);
    return _snapshot!;
  }

  void _publishCatalog(ModelCatalogState catalog) {
    _catalog = catalog;
    if (!_catalogChanges.isClosed) _catalogChanges.add(catalog);
  }

  @override
  Stream<ModelCatalogState> watchCatalog() async* {
    if (_snapshot == null) {
      try {
        await load();
      } on AgentApiException {
        // Каталог обновится при следующем открытии или запросе.
      }
    }
    yield _catalog ?? const ModelCatalogState();
    yield* _catalogChanges.stream;
  }

  @override
  Stream<List<String>> watchPinnedModels() async* {
    if (_snapshot == null) {
      try {
        await load();
      } on AgentApiException {
        // Закрепления обновятся при следующем открытии или запросе.
      }
    }
    yield _snapshot?.pinnedModels ?? const [];
    yield* _pinnedChanges.stream;
  }

  @override
  Future<void> writeSetting(
    String key,
    String? value, {
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/$key', body: {'value': value});
    _publishSettings({key: value});
  }

  @override
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  }) async {
    if (values.isEmpty) return;
    try {
      await _send('PUT', '/settings', body: {'values': values});
    } on AgentApiException catch (error) {
      // Старый демон не знает пакетную запись: сохраняем по одному ключу.
      // Журнала undo у него всё равно нет, поэтому частичная отмена не
      // появится.
      if (error.status != 404 && error.status != 501) rethrow;
      for (final entry in values.entries) {
        await writeSetting(entry.key, entry.value);
      }
      return;
    }
    _publishSettings(values);
  }

  @override
  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    ActionOrigin? origin,
  }) async {
    final json = {
      'group': value.group,
      'expandWhileActive': value.expandWhileActive,
      'thoughts': value.thoughts.name,
      'tools': value.tools.name,
    };
    await _send('PUT', '/settings/steps', body: json);
    _publishSettings({'steps': json});
  }

  @override
  Future<void> savePinnedModels(
    List<String> ids, {
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/pinned', body: {'pinnedModels': ids});
    _publishSettings({'pinnedModels': ids});
    if (!_pinnedChanges.isClosed) _pinnedChanges.add(ids);
  }

  @override
  Future<void> saveDenylist(
    List<String> patterns, {
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/denylist', body: {'denylist': patterns});
    _publishSettings({'denylist': patterns});
  }

  @override
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  }) async {
    final encoded = profile.encode();
    await _send(
      'PUT',
      '/settings/security-profile',
      body: {'profile': encoded},
    );
    _publishSettings({'securityProfile': encoded});
  }

  @override
  Future<void> saveLimits(AppLimits limits, {ActionOrigin? origin}) async {
    final json = limits.toMap();
    await _send('PUT', '/settings/limits', body: {'limits': json});
    _publishSettings({'limits': json});
  }

  @override
  Future<void> refreshModels() async {
    await _send('POST', '/models/refresh');
    await _loadModels();
  }

  @override
  Future<void> rememberModels(List<String> ids) async {
    await _send('POST', '/models/remember', body: {'ids': ids});
  }

  @override
  Future<List<LlmProviderStatus>> providerStatuses() async {
    final json = await _get('/providers');
    return _providerStatusesFrom(json);
  }

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async {
    final json = await _send('POST', '/providers/$providerId/check');
    return _providerStatusFrom(Map<String, dynamic>.from(json as Map));
  }

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    await _send('PUT', '/providers/$providerId', body: {'baseUrl': baseUrl});
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    final json = await _send(
      'POST',
      '/providers/$providerId/key',
      body: {'key': key},
    );
    return _providerStatusFrom(Map<String, dynamic>.from(json as Map));
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    await _send('DELETE', '/providers/$providerId/key');
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    await _send('PUT', '/providers/$providerId', body: {'enabled': enabled});
  }

  @override
  Future<McpSnapshot> mcpSnapshot() async {
    final snapshot = mcpSnapshotFromJson(await _get('/mcp'));
    _mcpSnapshot = snapshot;
    for (final state in snapshot.states.values) {
      if (!_mcpStateChanges.isClosed) _mcpStateChanges.add(state);
    }
    return snapshot;
  }

  @override
  Stream<McpServerState> watchStates() async* {
    final snapshot = _mcpSnapshot;
    if (snapshot != null) yield* Stream.fromIterable(snapshot.states.values);
    yield* _mcpStateChanges.stream;
  }

  @override
  Future<void> ensureReady() async {
    await _send('POST', '/mcp/ready');
  }

  @override
  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
    await _send(
      'PUT',
      '/mcp/servers/${server.id}',
      body: {...mcpServerToJson(server), 'expectedRevision': ?expectedRevision},
    );
  }

  @override
  Future<void> delete(McpServerConfig server) async {
    await _send('DELETE', '/mcp/servers/${server.id}');
  }

  @override
  Future<void> restart(McpServerConfig server) async {
    await _send('POST', '/mcp/servers/${server.id}/restart');
  }

  @override
  Future<void> refreshTools(McpServerConfig server) async {
    await _send('POST', '/mcp/servers/${server.id}/tools/refresh');
  }

  @override
  Future<McpImportResult> importConfig() async {
    final json = await _send('POST', '/mcp/import', body: const {});
    return mcpImportFromJson(Map<String, dynamic>.from(json as Map));
  }

  @override
  Future<McpImportResult> importConfigText(
    String raw, {
    String? sourcePath,
  }) async {
    final json = await _send(
      'POST',
      '/mcp/import',
      body: {'text': raw, 'sourcePath': ?sourcePath},
    );
    return mcpImportFromJson(Map<String, dynamic>.from(json as Map));
  }

  @override
  Future<String> exportConfig() async {
    final json = await _get('/mcp/export');
    return '${json['text'] ?? ''}';
  }

  @override
  Future<PluginSnapshot> pluginSnapshot() async =>
      pluginSnapshotFromJson(await _get('/plugins'));

  @override
  Future<Set<String>> missingDependencies(String id) async {
    final json = await _get('/plugins/$id/missing-dependencies');
    return _ids(json);
  }

  @override
  Future<Set<String>> dependents(String id) async {
    final json = await _get('/plugins/$id/dependents');
    return _ids(json);
  }

  @override
  Future<void> setEnabled(
    Set<String> ids, {
    required bool enabled,
    int? expectedRevision,
  }) async {
    await _send(
      'PUT',
      '/plugins/enabled',
      body: {
        'ids': ids.toList()..sort(),
        'enabled': enabled,
        'expectedRevision': ?expectedRevision,
      },
    );
  }

  @override
  plugins.PluginSettings settingsFor(String id) =>
      _RemotePluginSettings(this, id);

  @override
  Future<void> refresh() async {
    await _send('POST', '/plugins/refresh');
  }

  @override
  Future<SecurityReport> run({
    SecurityRunMode mode = SecurityRunMode.gui,
  }) async => securityReportFromJson(await _get('/security/audit'));

  @override
  Future<PushSettings> pushSettings() async {
    final json = await _get('/push');
    return PushSettings(
      enabled: json['enabled'] == true,
      relayUrl: '${json['relayUrl'] ?? ''}',
      hasToken: json['hasToken'] == true,
      revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    );
  }

  @override
  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    await _send(
      'PUT',
      '/push',
      body: {
        'enabled': settings.enabled,
        'relayUrl': settings.relayUrl,
        'token': ?token,
        'clearToken': clearToken,
        'expectedRevision': ?expectedRevision,
      },
    );
  }

  @override
  Future<void> testPush() async {
    await _send('POST', '/push/test');
  }

  @override
  Future<Project?> find({required String hostId, required String workspace}) =>
      projects.find(hostId: hostId, workspace: workspace);

  @override
  Future<List<WorkspaceEntry>> searchMentions(String projectId, String query) =>
      projects.searchMentions(projectId, query);

  @override
  Stream<List<Project>> watchProjects() => _watchStateList(
    load: () async {
      final json = await _get('/projects');
      return [
        for (final item in (json['projects'] as List? ?? const []))
          if (item is Map) _project(Map<String, dynamic>.from(item)),
      ];
    },
    relevant: _projectListChanged,
  );

  @override
  Stream<Map<String, int>> watchChatCounts() => _watchStateList(
    load: () async {
      final json = await _get('/projects/counts');
      return {
        for (final entry in (json['counts'] as Map? ?? const {}).entries)
          '${entry.key}': entry.value is num ? (entry.value as num).toInt() : 0,
      };
    },
    relevant: _projectListChanged,
  );

  @override
  Stream<List<PolicyProfile>> watchPolicyProfiles() => _watchStateList(
    load: () async {
      final json = await _get('/policy-profiles');
      return [
        for (final item in (json['profiles'] as List? ?? const []))
          if (item is Map) _policy(Map<String, dynamic>.from(item)),
      ];
    },
    relevant: (area) => area == 'projects',
  );

  @override
  Stream<ProjectMemory?> watchMemory(String projectId) => _watchStateList(
    load: () async {
      final json = await _get('/projects/$projectId/memory');
      final item = json['memory'];
      return item is Map ? _memory(Map<String, dynamic>.from(item)) : null;
    },
    relevant: _projectListChanged,
  );

  @override
  Stream<List<ProjectSkill>> watchSkills(String projectId) => _watchStateList(
    load: () async {
      final json = await _get('/projects/$projectId/skills');
      return [
        for (final item in (json['skills'] as List? ?? const []))
          if (item is Map) _skill(Map<String, dynamic>.from(item)),
      ];
    },
    relevant: (area) => area == 'projects',
  );

  @override
  Stream<List<Chat>> watchProjectChats(String projectId) => _watchStateList(
    load: () async {
      final json = await _get('/projects/$projectId/chats');
      return [
        for (final item in (json['chats'] as List? ?? const []))
          if (item is Map) _chat(Map<String, dynamic>.from(item)),
      ];
    },
    relevant: _projectListChanged,
  );

  @override
  Future<void> saveProject(Project project, {int? expectedRevision}) async {
    await _send(
      'PUT',
      '/projects/${project.id}',
      body: {..._projectBody(project), 'expectedRevision': ?expectedRevision},
    );
  }

  @override
  Future<void> deleteProject(String id) async {
    await _send('DELETE', '/projects/$id');
  }

  @override
  Future<void> setTrustAgentsMd(String projectId, bool trusted) async {
    final project = await _projectById(projectId);
    await saveProject(
      project.copyWith(trustAgentsMd: trusted),
      expectedRevision: project.revision,
    );
  }

  @override
  Future<void> setSkillTrusted(
    String projectId,
    String name, {
    required bool trusted,
  }) async {
    await _send(
      'PUT',
      '/projects/$projectId/skills/$name',
      body: {'trusted': trusted},
    );
  }

  @override
  Future<void> trustWorkspace(String projectId) async {
    await _send('POST', '/projects/$projectId/trust');
  }

  @override
  Future<void> reviseMemory(String projectId, String instruction) async {
    await _send(
      'POST',
      '/projects/$projectId/memory',
      body: {'instruction': instruction},
    );
  }

  @override
  Future<void> savePolicyProfile(PolicyProfile profile) async {
    await _send(
      'PUT',
      '/policy-profiles/${profile.id}',
      body: _policyBody(profile),
    );
  }

  @override
  Future<void> deletePolicyProfile(String id) async {
    await _send('DELETE', '/policy-profiles/$id');
  }

  @override
  Future<List<String>> readDenylist() async {
    await _loadGlobalSettings();
    return [
      for (final item in (_globalSettings?['denylist'] as List? ?? const []))
        if (item is String) item,
    ];
  }

  @override
  Future<SecurityProfile> readSecurityProfile() async {
    await _loadGlobalSettings();
    final raw = _globalSettings?['securityProfile'];
    return raw is String
        ? SecurityProfile.decode(raw)
        : const SecurityProfile();
  }

  Future<Project> _projectById(String id) async {
    final json = await _get('/projects');
    for (final item in (json['projects'] as List? ?? const [])) {
      if (item is Map && item['id'] == id) {
        return _project(Map<String, dynamic>.from(item));
      }
    }
    throw AgentApiException(404, 'project_not_found', 'project $id not found');
  }

  bool _projectListChanged(String area) => area == 'projects';

  /// Начальное значение и обновления после SSE `stateAreaChanged`.
  Stream<T> _watchStateList<T>({
    required Future<T> Function() load,
    required bool Function(String area) relevant,
  }) async* {
    try {
      yield await load();
    } on Object {
      // Сервер недоступен: оставляем список пустым, статус уйдёт в offline.
      // SSE-переподключение или следующее state-событие попробует снова.
    }
    yield* _stateChanges.stream
        .where((area) => area == 'reconnect' || relevant(area))
        .asyncExpand((_) async* {
          try {
            yield await load();
          } on Object {
            // Следующее событие попробует снова.
          }
        });
  }

  void _publishState(String area) {
    if (_stateChanges.isClosed) return;
    _pendingStateAreas.add(area);
    _stateFlushTimer ??= Timer(
      const Duration(milliseconds: 30),
      _flushStateAreas,
    );
  }

  void _flushStateAreas() {
    _stateFlushTimer?.cancel();
    _stateFlushTimer = null;
    if (_stateChanges.isClosed || _pendingStateAreas.isEmpty) return;
    final areas = [..._pendingStateAreas];
    _pendingStateAreas.clear();
    for (final area in areas) {
      if (_stateChanges.isClosed) return;
      _stateChanges.add(area);
    }
  }

  @override
  Future<DataUsage> usage() async =>
      DataUsage.fromJson(await _get('/data/usage'));

  @override
  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    final json = await _send(
      'POST',
      '/data/history/clear',
      body: {'olderThanDays': ?olderThanDays},
    );
    return HistoryClearResult.fromJson(_asMap(json));
  }

  @override
  Future<void> resetSettings() async {
    await _send('POST', '/data/settings/reset', body: const {});
  }

  Future<Map<String, dynamic>> _get(String path) async =>
      _asMap(await _send('GET', path));

  Future<Object?> _send(String method, String path, {Object? body}) async {
    await _ensureSession();
    final session = _sessionId;
    if (session == null) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    try {
      return await _sendRaw(method, path, body: body, session: session);
    } on AgentApiException catch (error) {
      // Оба кода сервер возвращает до маршрута: запрос не выполнен, повтор
      // безопасен. session_required может появиться из-за гонки с другим
      // запросом, который уже сбросил сессию.
      if (error.code != 'session_expired' && error.code != 'session_required') {
        rethrow;
      }
      if (_sessionId == session) _sessionId = null;
      await _ensureSession();
      final next = _sessionId;
      if (next == null) {
        return Future<Object?>.error(
          const AgentApiException(
            503,
            'session_unavailable',
            'client session is not available',
          ),
        );
      }
      return _sendRaw(method, path, body: body, session: next);
    }
  }

  Future<Object?> _sendRaw(
    String method,
    String path, {
    Object? body,
    required String? session,
  }) async {
    final request = http.Request(method, _url(path));
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Accept'] = 'application/json';
    for (final entry in clientHeaders.entries) {
      request.headers[entry.key] = entry.value;
    }
    if (session != null) {
      request.headers[_clientSessionHeader] = session;
    }
    request.headers['x-request-id'] = _uuid.v4();
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final http.Response response;
    try {
      final streamed = await _client.send(request).timeout(timeout);
      // Таймаут покрывает и тело ответа: сеть может отдать заголовки и
      // замолчать. Иначе зависший запрос остаётся в единственной очереди
      // присутствия навсегда, и смена экрана больше не доходит до сервера.
      response = await http.Response.fromStream(streamed).timeout(timeout);
    } on http.ClientException {
      _setStatus(AgentStatus.offline);
      rethrow;
    } on TimeoutException {
      _setStatus(AgentStatus.offline);
      rethrow;
    }
    final failed = response.statusCode < 200 || response.statusCode >= 300;
    final error = failed ? _error(response) : null;
    // 401, потерянная сессия и отказ по доверию устройства означают, что
    // профиль сейчас не может работать с агентом. Оставлять его «на связи»
    // нельзя: интерфейс продолжит показывать разделы, которые будут падать.
    final sessionLost =
        response.statusCode == 401 ||
        error?.code == 'session_expired' ||
        error?.code == 'session_required' ||
        error?.code == 'device_not_trusted' ||
        error?.code == 'device_trust_degraded';
    _setStatus(
      sessionLost || _streamBroken ? AgentStatus.offline : AgentStatus.online,
    );
    if (error != null) throw error;
    if (response.body.isEmpty) return null;
    return jsonDecode(response.body);
  }

  /// Рукопожатие ровно один раз на клиент, даже при параллельных запросах.
  Future<void> _ensureSession() {
    if (_disposed) return Future<void>.value();
    if (_sessionId != null) return Future<void>.value();
    return _sessionInFlight ??= _handshake().whenComplete(
      () => _sessionInFlight = null,
    );
  }

  Future<void> _handshake() async {
    var previous = _sessionStore.read(sessionKey);
    var previousSecret = _sessionStore.read(_resumeSecretKey);
    if (previous != null && previous.isNotEmpty) {
      var active = false;
      try {
        active = await _sessionChannel.isActive(previous);
      } on Object {
        // Хранилище вкладок необязательно: сервер всё равно проверит id.
      }
      if (active) {
        _sessionStore.delete(sessionKey);
        _sessionStore.delete(_resumeSecretKey);
        previous = null;
        previousSecret = null;
      }
    }
    final deviceToken = await _deviceCredentials.read(_deviceCredentialKey);
    final Object? json;
    try {
      json = await _sendRaw(
        'POST',
        '/client/handshake',
        body: {
          'protocol': 1,
          'previousSessionId': ?previous,
          'previousSessionSecret': ?previousSecret,
          if (deviceToken != null && deviceToken.isNotEmpty)
            'deviceToken': deviceToken,
          if (isMonitor) 'mode': mode.name,
          if (_capabilities != null) ...{
            'capabilities': _capabilities!.toJson(),
            'capabilitiesRevision': _capabilitiesRevision,
          },
        },
        session: null,
      );
    } on AgentApiException catch (error) {
      // Рукопожатие не состоялось: профиль не должен выглядеть «на связи»
      // из-за того, что HTTP-ответ всё же пришёл.
      _setStatus(AgentStatus.offline);
      // Сервер знает устройство, но секрет больше не действует (например,
      // доверие отозвали). Хранить мёртвый секрет незачем: следующее
      // сопряжение выдаст новый. Другие коды (сбой хранилища агента) ключ не
      // отменяют: стирать его из-за временной ошибки нельзя.
      if (error.code == 'device_not_trusted' &&
          deviceToken != null &&
          deviceToken.isNotEmpty) {
        await _deviceCredentials.delete(_deviceCredentialKey);
      }
      // Требование включено, а доверенных устройств на агенте не осталось:
      // без этого признака интерфейс не подскажет, что доступ открывается
      // ключом восстановления.
      if (error.code == 'device_trust_degraded') {
        _applyTrustState(
          DeviceTrustState(
            required: true,
            revision: _trustState.revision,
            degraded: true,
            recoveryKeySet: _trustState.recoveryKeySet,
          ),
        );
      }
      rethrow;
    }
    if (_disposed) return;
    final map = _asMap(json);
    final sessionId = map['sessionId'];
    if (sessionId is! String || sessionId.isEmpty) {
      throw const AgentApiException(
        500,
        'bad_response',
        'sessionId is missing in handshake response',
      );
    }
    final previousSessionId = _sessionId;
    _sessionId = sessionId;
    // Новая сессия не наследует журнал старой: номера событий привязаны к
    // представлению, а сервер уже не помнит, что именно оно успело увидеть.
    if (previousSessionId != sessionId) {
      _lastEventSeq = null;
      if (!_disposed) _sessionIdChanges.add(sessionId);
    }
    _sessionStore.write(sessionKey, sessionId);
    final resumeSecret = map['resumeSecret'];
    if (resumeSecret is String && resumeSecret.isNotEmpty) {
      _sessionStore.write(_resumeSecretKey, resumeSecret);
    } else {
      // Старый сервер секрет не выдаёт: не оставляем чужой секрет рядом с
      // новым id, иначе следующее рукопожатие отправит его впустую.
      _sessionStore.delete(_resumeSecretKey);
    }
    if (map['instanceId'] is String) {
      _trackInstance(map['instanceId'] as String);
    }
    // Продолжаем нумерацию присутствия с серверного значения, чтобы reload
    // не начинал ревизии заново и не получал отказ от собственной сессии.
    final revision = map['presenceRevision'];
    if (revision is num && revision.isFinite) {
      _presenceRevision = max(_presenceRevision, revision.toInt());
    }
    // Манифест тоже продолжает нумерацию с серверного значения: иначе после
    // reload клиент отправил бы ревизию, которую сервер уже отклоняет.
    // Номер сохраняется: следующий запуск использует его сразу в рукопожатии.
    final capabilitiesRevision = map['capabilitiesRevision'];
    if (capabilitiesRevision is num && capabilitiesRevision.isFinite) {
      _rememberCapabilitiesRevision(capabilitiesRevision.toInt());
    }
    // Манифест открытого окна не подменяем ответом: сервер возвращает эхо
    // присланного набора, а сохранённый в реестре набор может описывать другое
    // окно или прошлую версию приложения.
    if (map['supportsCapabilitiesUpdate'] == true) {
      _supportsCapabilitiesUpdate = true;
    }
    if (map['supportsControl'] == true) _supportsControl = true;
    if (map['supportsHandoff'] == true) _supportsHandoff = true;
    if (map['supportsWorkspace'] == true) _supportsWorkspace = true;
    if (map['supportsFollow'] == true) _supportsFollow = true;
    if (map['supportsMonitor'] == true) _supportsMonitor = true;
    if (map['supportsSideChats'] == true) _supportsSideChats = true;
    if (map['supportsHostHandoff'] == true) _supportsHostHandoff = true;
    if (map['supportsCompanionUpload'] == true) {
      _supportsCompanionUpload = true;
    }
    if (map['supportsGuestHandoff'] == true) {
      _supportsGuestHandoff = true;
    }
    if (map['supportsSseReplay'] == true) _supportsSseReplay = true;
    if (map['supportsUndo'] == true) _supportsUndo = true;
    if (map['supportsApprovalPolicy'] == true) {
      _supportsApprovalPolicy = true;
    }
    if (map['supportsRunControl'] == true) _supportsRunControl = true;
    if (map['supportsDeviceRequests'] == true) {
      _supportsDeviceRequests = true;
    }
    final heartbeat = map['heartbeatIntervalMs'];
    if (heartbeat is num && heartbeat > 0) {
      _heartbeatInterval = Duration(
        milliseconds: heartbeat.clamp(5000, 60000).toInt(),
      );
    }
    if (map.containsKey('trustRequired')) {
      _supportsDeviceTrust = true;
      _applyTrustState(
        DeviceTrustState(
          required: map['trustRequired'] == true,
          revision: map['trustRevision'] is num
              ? (map['trustRevision'] as num).toInt()
              : _trustState.revision,
          degraded: map['trustDegraded'] == true,
          recoveryKeySet: map['recoveryKeySet'] == true,
          devicePaired: map['devicePaired'] == true,
          canPairCurrentDevice: map['canPairCurrentDevice'] == true,
        ),
      );
    }
    _startHeartbeat();
  }

  /// Запоминает instanceId и сбрасывает runtime-снимки при смене экземпляра.
  void _trackInstance(String instanceId) {
    if (instanceId.isEmpty) return;
    final changed = _instanceId != null && _instanceId != instanceId;
    _instanceId = instanceId;
    if (!changed) return;
    // Сервер перезапустился: ревизии очереди и снимки шага относятся к
    // прошлому экземпляру и не должны перетирать новые данные.
    _running.clear();
    _waiting.clear();
    _queues.clear();
    _queueRevisions.clear();
    _turnSnapshots.clear();
    _approvalsById.clear();
    _approvalChats.clear();
    _questionsById.clear();
    _questionChats.clear();
    _editsById.clear();
    _editChats.clear();
    // Снимок присутствия тоже принадлежит прошлому экземпляру: сервер
    // начинает нумерацию ревизий заново, и без сброса все новые события
    // выглядели бы устаревшими, а список экранов застыл бы на старых данных.
    _clientSessionsRevision = -1;
    // Внимание устроено так же: ревизия живёт в сервисе нового сервера и
    // начинается с нуля. Без сброса запоздавший high-water mark отбрасывал бы
    // каждый свежий `chatStatusChanged`, и входящие застыли бы до тех пор,
    // пока новая ревизия не перегонит старую.
    _attentionSnapshot = AttentionSnapshot.empty;
    // Пульт тоже принадлежит прошлому экземпляру: его ревизия начинается с
    // нуля, и старый снимок не должен перетирать новый.
    _agentOverview = AgentOverview.empty;
    // Возможность откладывать относится к прошлому экземпляру: новый сервер
    // может быть старой версии, поэтому до первого снимка действие скрыто.
    _supportsSnooze = false;
    _supportsPause = false;
    // Реестр устройств тоже принадлежит прошлому экземпляру: новый сервер
    // может не иметь маршрутов, а старый список не должен всплыть до сверки.
    _supportsClientDevices = false;
    _supportsApprovalPolicy = false;
    _supportsDevicePush = false;
    _supportsDeviceTrust = false;
    // Новый сервер может быть старой версии: до рукопожатия не показываем
    // динамическое обновление манифеста.
    _supportsCapabilitiesUpdate = false;
    // Передача чата тоже живёт в памяти сервера: после restart старый
    // владелец не должен блокировать ввод, а события новой нумерации —
    // отбрасываться high-water mark прошлого экземпляра.
    _supportsHandoff = false;
    _supportsWorkspace = false;
    _supportsFollow = false;
    _supportsMonitor = false;
    _supportsSideChats = false;
    _supportsHostHandoff = false;
    _supportsRunControl = false;
    _supportsCompanionUpload = false;
    _supportsGuestHandoff = false;
    _supportsSseReplay = false;
    _supportsUndo = false;
    _publishUndoActions(const []);
    // Номера SSE относятся к прошлому запуску: после смены instanceId
    // `Last-Event-ID` с прежним числом означал бы чужое событие.
    _lastEventSeq = null;
    _handoffSnapshot = const ClientHandoffSnapshot();
    // Запросы к устройству тоже живут в памяти сервера. Ревизия нового
    // экземпляра начинается с нуля: без сброса старый pending-снимок
    // возвращался бы из refresh, а новые события отбрасывались как устаревшие.
    _deviceRequestSnapshot = const DeviceRequestSnapshot();
    _supportsDeviceRequests = false;
    _clientDevices = const [];
    _applyTrustState(const DeviceTrustState());
    _notifyReconnect();
  }

  void _startHeartbeat() {
    if (_disposed) return;
    _heartbeatTimer?.cancel();
    _heartbeatTimer = Timer.periodic(_heartbeatInterval, (_) {
      unawaited(_sendHeartbeat());
    });
  }

  Future<void> _sendHeartbeat() => _flushPresence();

  /// Отправляет один снимок присутствия.
  ///
  /// Ревизия назначается после рукопожатия, перед самой отправкой: сервер
  /// мог вернуть более высокую ревизию переиспользованной сессии, и снимок
  /// обязан быть новее неё, иначе сервер отклонил бы изменившееся присутствие
  /// как устаревшее.
  ///
  /// Ответ несёт принятую сервером ревизию. Если наша отстала (например,
  /// сессию делит другая вкладка), запрос отклонён как устаревший, но мы
  /// догоняем сервер и отправляем следующее состояние уже с принятым номером,
  /// а не остаёмся незамеченными до перезагрузки.
  Future<void> _sendPresence() async {
    if (_disposed) return;
    try {
      // Присутствие должно дойти до сервера сразу, а не только со следующим
      // периодическим heartbeat: иначе push может уйти в уже открытый чат.
      await _ensureSession();
      if (_disposed || _sessionId == null) return;
      final revision = ++_presenceRevision;
      final interaction = _lastInteractionAt;
      final json = await _send(
        'PUT',
        '/client/session',
        body: {
          // Монитор не создаёт присутствие пользователя: даже на старом
          // сервере без поля `mode` он остаётся экраном без фокуса и без
          // открытого чата, поэтому не подавляет уведомления.
          'focused': !isMonitor && _focused,
          'activeChatId': isMonitor ? null : _activeChatId,
          // Новые поля отправляем только когда клиент ими пользуется:
          // старый сервер их проигнорирует, а старые тесты и клиенты не
          // получают лишних изменений протокола. Монитору они не нужны:
          // его рабочая область не переносится и не считается вниманием.
          if (!isMonitor && _visibility != null)
            'visibility': _visibility!.name,
          if (!isMonitor && interaction != null)
            'idleMs': max(
              0,
              DateTime.now().difference(interaction).inMilliseconds,
            ),
          if (!isMonitor && _visibility != null)
            'activeChatAtEnd': _activeChatAtEnd,
          // Рабочая область отправляется только клиентом, который её знает:
          // старый сервер поля игнорирует, а тесты присутствия не получают
          // лишних изменений протокола.
          if (!isMonitor && _workspacePresence) ...{
            if (_openChatIds != null)
              'openChatIds': ([..._openChatIds!]..sort()),
            'activeArea': _activeArea?.name,
            'activeProjectId': _activeProjectId,
          },
          // Позиция ленты нужна следящему экрану. Явный null означает «у
          // конца»; отсутствие поля не затирает опубликованное значение.
          if (!isMonitor && _visibleSeqPresence)
            'lastVisibleSeq': _lastVisibleSeq,
          'presenceRevision': revision,
        },
      );
      if (json is Map) {
        final accepted = json['presenceRevision'];
        if (accepted is num && accepted.isFinite) {
          _presenceRevision = max(_presenceRevision, accepted.toInt());
        }
      }
    } on Object {
      // Следующий запрос или SSE-переподключение восстановит сессию.
    }
  }

  Future<Map<String, dynamic>> getJson(String path) => _get(path);

  Future<Object?> sendJson(String method, String path, {Object? body}) =>
      _send(method, path, body: body);

  /// Забирает управление терминалом запуска или просит его.
  Future<RunControlState> claimRunControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool request = false,
  }) async {
    final json = await _send(
      'POST',
      '/chats/$chatId/runs/$runId/claim',
      body: {
        'kind': RunControlKind.terminal.name,
        'expectedGeneration': ?expectedGeneration,
        if (request) 'request': true,
      },
    );
    return _runControlState(json, runId: runId, chatId: chatId);
  }

  /// Освобождает управление или снимает собственный запрос.
  Future<RunControlState> releaseRunControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool handoffToRequester = false,
  }) async {
    final json = await _send(
      'DELETE',
      '/chats/$chatId/runs/$runId/claim',
      body: {
        'expectedGeneration': ?expectedGeneration,
        if (handoffToRequester) 'handoffToRequester': true,
      },
    );
    return _runControlState(json, runId: runId, chatId: chatId);
  }

  RunControlState _runControlState(
    Object? json, {
    required String runId,
    required String chatId,
  }) {
    final map = _asMap(json);
    return RunControlState.fromJson(map['claim'] ?? map) ??
        RunControlState(
          runId: runId,
          chatId: chatId,
          kind: RunControlKind.terminal,
          generation: 0,
        );
  }

  /// Открывает отдельный SSE-поток терминала запуска.
  ///
  /// Это не общий журнал событий: поток живёт, пока открыт терминал, не
  /// участвует в replay и не сдвигает `Last-Event-ID`.
  Future<http.StreamedResponse> openTerminalStream(
    String chatId,
    String runId,
  ) async {
    await _ensureSession();
    final session = _sessionId;
    if (session == null) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    final request = http.Request(
      'GET',
      _url('/chats/$chatId/runs/$runId/terminal'),
    );
    request.headers['Authorization'] = 'Bearer $token';
    request.headers['Accept'] = 'text/event-stream';
    for (final entry in clientHeaders.entries) {
      request.headers[entry.key] = entry.value;
    }
    request.headers[_clientSessionHeader] = session;
    request.headers['x-request-id'] = _uuid.v4();
    final response = await _client.send(request);
    if (response.statusCode == 200) return response;
    final body = await response.stream.bytesToString();
    throw _error(
      http.Response(
        body,
        response.statusCode,
        headers: response.headers,
        request: response.request,
        reasonPhrase: response.reasonPhrase,
      ),
    );
  }

  Map<String, dynamic> _asMap(Object? value) {
    if (value is Map) return Map<String, dynamic>.from(value);
    throw const AgentApiException(500, 'bad_response', 'expected JSON object');
  }

  AgentApiException _error(http.Response response) {
    final requestId =
        response.headers['x-request-id'] ?? _requestIdFromBody(response.body);
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['error'] is Map) {
        final error = decoded['error'] as Map;
        return AgentApiException(
          response.statusCode,
          '${error['code'] ?? 'http_error'}',
          '${error['message'] ?? response.reasonPhrase ?? 'HTTP error'}',
          requestId: requestId,
        );
      }
    } on FormatException {
      // Ниже отдаём общий ответ.
    }
    return AgentApiException(
      response.statusCode,
      'http_${response.statusCode}',
      response.reasonPhrase ?? 'HTTP ${response.statusCode}',
      requestId: requestId,
    );
  }

  static String? _requestIdFromBody(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map && decoded['requestId'] is String) {
        return decoded['requestId'] as String;
      }
    } on FormatException {
      // Не JSON — заголовок остаётся единственным источником.
    }
    return null;
  }

  Uri _url(String path) => baseUri.resolve('/api/v1$path');

  /// Меняет статус и при возвращении из offline просит подписчиков сверить
  /// снимки.
  ///
  /// [reconcileOnResume] `false` используется, когда SSE-сервер подтвердил
  /// продолжение журнала: пропущенные события придут потоком, и полное
  /// перечитывание было бы лишним. Старый сервер поля не присылает, поэтому
  /// для него поведение не меняется.
  void _setStatus(AgentStatus status, {bool reconcileOnResume = true}) {
    if (_disposed || _status == status) return;
    final wasOffline = _status == AgentStatus.offline;
    _status = status;
    if (!_statusChanges.isClosed) _statusChanges.add(status);
    // После offline списки могли быть очищены. Просим подписчиков
    // перечитать их, когда связь вернулась.
    if (status == AgentStatus.online && wasOffline && reconcileOnResume) {
      _notifyReconnect();
    }
  }

  /// Сообщает подписчикам, что нужно сверить снимки: связь восстановилась,
  /// экземпляр сервера сменился или SSE-поток оборвался.
  ///
  /// Один переход может быть замечен несколькими путями сразу (успешный запрос
  /// поднимает статус, повторное рукопожатие меняет `instanceId`, новый поток
  /// продолжает прерванный). Уведомление откладывается на микрозадачу и
  /// схлопывается, иначе подписчики получили бы два одинаковых обновления.
  void _notifyReconnect() {
    // Журнал undo мог измениться, пока поток был оборван. Снимок дешевле
    // потерянной кнопки «Отменить» после переподключения.
    unawaited(_refreshUndoQuietly());
    _scheduleReconcile(heavy: true);
  }

  /// Мягкая сверка после подтверждённого продолжения журнала.
  ///
  /// Списки, которые экран очистил на время offline, перечитываются, а
  /// открытый чат нет: пропущенные события придут повтором, и полный
  /// `_reload` ему не нужен.
  void _notifyResume() => _scheduleReconcile(heavy: false);

  /// Ставит сверку в очередь, не теряя более тяжёлый запрос.
  void _scheduleReconcile({required bool heavy}) {
    if (_disposed) return;
    _reconnectHeavyPending = _reconnectHeavyPending || heavy;
    if (_reconnectPending) return;
    _reconnectPending = true;
    scheduleMicrotask(() {
      _reconnectPending = false;
      final heavyNow = _reconnectHeavyPending;
      _reconnectHeavyPending = false;
      if (_disposed) return;
      _flushStateAreas();
      if (!_stateChanges.isClosed) _stateChanges.add('reconnect');
      if (heavyNow && !_reconnects.isClosed) _reconnects.add(null);
      if (!heavyNow && !_resumes.isClosed) _resumes.add(null);
      if (_sessionId == null) return;
      unawaited(_refreshSettingsFromRemote());
      unawaited(_refreshModelsFromRemote());
      unawaited(_refreshClientSessionsQuietly());
      unawaited(_loadRuntimeQuietly());
      unawaited(_loadLocalModelsQuietly());
    });
  }

  /// Читает runtime, не выпуская сетевую ошибку наружу.
  ///
  /// Вызывается из уведомления о сверке, где сервер может быть уже недоступен:
  /// необработанная ошибка `unawaited`-футуры попала бы в зону приложения.
  Future<void> _loadRuntimeQuietly() async {
    try {
      await _loadRuntime();
    } on Object {
      // Следующее событие или переподключение повторит чтение.
    }
  }

  /// Читает файлы локальных моделей, не выпуская сетевую ошибку наружу.
  ///
  /// Отличается от публичного `refresh` у `LocalModelsSource`: там ошибка
  /// нужна вызывающему, а здесь это фоновая сверка после обрыва.
  Future<void> _loadLocalModelsQuietly() async {
    try {
      await _loadLocalModels();
    } on Object {
      // Следующее событие или переподключение повторит чтение.
    }
  }

  /// Фиксирует обрыв SSE-потока, даже если он завершился «нормально».
  ///
  /// Обычные HTTP-запросы в этот момент могут продолжать работать, поэтому
  /// восстановление не откладывается до следующего подключения: статус сразу
  /// переводится в [AgentStatus.offline], а снимки настроек, присутствия,
  /// моделей и состояния ходов перечитываются немедленно. Пока поток не
  /// вернётся, [_streamBroken] держит статус offline, чтобы REST-ответы не
  /// выдавали себя за восстановление. События, пришедшие между этим снимком и
  /// повторным подключением, догоняются вторым уведомлением при установке
  /// нового потока.
  ///
  /// Повторные неудачные попытки переподключения не шлют сверку заново:
  /// подписчиков будит только первый переход в разрыв.
  ///
  /// Если сервер умеет продолжать журнал, сверка откладывается до исхода
  /// переподключения: успешный replay догонит пропущенное без полного
  /// перечитывания, а `reset` попросит его сам.
  void _markStreamBroken() {
    final wasBroken = _streamBroken;
    _streamBroken = true;
    _setStatus(AgentStatus.offline);
    if (!wasBroken && !_canReplayAfterBreak) _notifyReconnect();
  }

  /// Есть ли чем продолжить поток после обрыва.
  bool get _canReplayAfterBreak =>
      _supportsSseReplay && _instanceId != null && _lastEventSeq != null;

  Future<void> _listen() async {
    while (!_disposed) {
      try {
        await _ensureSession();
        // Набор открытых чатов живёт на сессии и теряется при её истечении.
        // Повторяем его при каждом подключении, но не ждём: недоступный
        // сервер не должен задерживать сам SSE на таймаут REST-запроса.
        unawaited(_syncChatSubscriptions());
        final session = _sessionId;
        if (session == null) {
          throw const AgentApiException(
            502,
            'session_unavailable',
            'client session is not available',
          );
        }
        final request = http.Request('GET', _url('/events'));
        request.headers['Authorization'] = 'Bearer $token';
        request.headers['Accept'] = 'text/event-stream';
        // Продолжение журнала возможно только в рамках того же запуска
        // сервера: номер из прошлого `instanceId` не значит ничего.
        final lastSeq = _lastEventSeq;
        final instanceId = _instanceId;
        if (_supportsSseReplay &&
            lastSeq != null &&
            instanceId != null &&
            instanceId.isNotEmpty) {
          request.headers['Last-Event-ID'] = '$instanceId:$lastSeq';
        }
        for (final entry in clientHeaders.entries) {
          request.headers[entry.key] = entry.value;
        }
        request.headers[_clientSessionHeader] = session;
        request.headers['x-request-id'] = _uuid.v4();
        final response = await _client.send(request);
        if (response.statusCode == 401) {
          // Неверный токен не станет верным от повторного запроса: останавливаем
          // цикл, иначе клиент будет долбить сервер каждые несколько секунд.
          await _discardResponse(response);
          _markStreamBroken();
          return;
        }
        if (response.statusCode == 410 && _sessionId == session) {
          // Сессия истекла или сервер перезапустился. Следующая попытка
          // сначала пройдёт рукопожатие; повтор запроса безопасен. Если
          // параллельный запрос уже получил новую сессию, её не трогаем.
          _sessionId = null;
        }
        if (response.statusCode != 200) {
          final status = response.statusCode;
          await _discardResponse(response);
          throw AgentApiException(
            status,
            'events_failed',
            'SSE connection failed',
          );
        }
        // Новый поток снимает запрет на online и сам сообщает о сверке:
        // статус мог остаться offline, а события между последним снимком и
        // этим потоком уже потеряны. Если сервер подтвердил продолжение
        // журнала, события не потеряны и полная сверка не нужна.
        final replay = response.headers['x-sse-replay'];
        final resumed = replay == 'replayed';
        // Сброс мог прийти только заголовком, если поток оборвался до события
        // `reset`. Новые номера начинаются раньше прежнего места, и старый
        // high-water mark не должен отбросить их как повтор.
        if (replay == 'reset') _lastEventSeq = null;
        final recovered = _streamBroken;
        _streamBroken = false;
        // При подтверждённом продолжении список ресурсов всё равно нужно
        // перечитать (часть экранов очистила его на offline), но открытый чат
        // не перезагружаем: его состояние догоняют события журнала.
        _setStatus(AgentStatus.online, reconcileOnResume: false);
        if (recovered) {
          if (resumed) {
            _notifyResume();
          } else {
            _notifyReconnect();
          }
        }
        _reconnectDelay = reconnectBaseDelay;
        if (!_eventsReady.isCompleted) _eventsReady.complete();
        await _consume(response.stream);
        // Поток мог закончиться без исключения: сервер закрыл соединение,
        // прокси срезал его по таймауту простоя или сеть закрылась по FIN.
        // Для клиента это такой же разрыв, как и ошибка: за время потока
        // события `messageAdded`/`chatChanged` могли не дойти, instanceId
        // остался прежним, и статус `online` вводил бы UI в заблуждение.
        _markStreamBroken();
      } on AgentApiException catch (error) {
        _markStreamBroken();
        if (error.status == 401) return;
      } on Object {
        _markStreamBroken();
        // Ниже пауза и повторное подключение.
      }
      if (_disposed) break;
      await Future<void>.delayed(_nextReconnectDelay());
    }
  }

  /// Дочитывает тело неуспешного SSE-ответа, чтобы освободить соединение.
  ///
  /// `HttpClient` держит сокет, пока поток ответа не прочитан до конца.
  /// Раньше при повторяющихся `410`/`5xx` тело бросали как есть, и каждый
  /// такой ответ оставлял соединение висеть. Ошибка чтения не важна:
  /// соединение уже непригодно, а следующий цикл откроет новое. Ожидание
  /// ограничено: сервер или прокси, который отдал ошибку с бесконечным телом,
  /// не должен останавливать переподключение.
  Future<void> _discardResponse(http.StreamedResponse response) async {
    final finished = Completer<void>();
    final subscription = response.stream.listen(
      // ignore: no-empty-block, тело неуспешного ответа не нужно, важно дочитать его
      (_) {},
      onDone: () {
        if (!finished.isCompleted) finished.complete();
      },
      onError: (Object _) {
        if (!finished.isCompleted) finished.complete();
      },
      cancelOnError: true,
    );
    try {
      await finished.future.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      // Тело не закончилось: отменяем чтение и освобождаем соединение.
      await subscription.cancel();
    }
  }

  /// Следующая пауза: экспоненциальный рост до [reconnectMaxDelay] плюс
  /// случайная добавка, чтобы несколько клиентов не били сервер синхронно.
  Duration _nextReconnectDelay() {
    final delay = _reconnectDelay;
    final doubled = delay * 2;
    _reconnectDelay = doubled > reconnectMaxDelay ? reconnectMaxDelay : doubled;
    final maxJitterMs = (delay.inMilliseconds * reconnectJitter).round();
    final jitter = maxJitterMs <= 0 ? 0 : _random.nextInt(maxJitterMs + 1);
    return delay + Duration(milliseconds: jitter);
  }

  /// Дочитывает SSE-поток и передаёт события в [_dispatch].
  ///
  /// Строка `id:` хранит `instanceId:seq`. Она нужна, чтобы отбросить повтор
  /// после переподключения и запомнить место для следующего
  /// `Last-Event-ID`. Старый сервер `id:` не присылает — тогда дедупликации
  /// нет, и клиент ведёт себя как раньше.
  Future<void> _consume(Stream<List<int>> stream) async {
    String? event;
    String? id;
    final data = StringBuffer();
    final lines = stream
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      if (line.isEmpty) {
        if (event != null && data.isNotEmpty) {
          _dispatch(event, data.toString(), eventId: id);
        }
        event = null;
        id = null;
        data.clear();
        continue;
      }
      if (line.startsWith(':')) continue;
      if (line.startsWith('id:')) {
        id = line.replaceFirst('id:', '').trim();
      } else if (line.startsWith('event:')) {
        event = line.replaceFirst('event:', '').trim();
      } else if (line.startsWith('data:')) {
        data.writeln(line.replaceFirst('data:', '').trimLeft());
      }
    }
  }

  void _trackChatState(String chatId, Map<String, dynamic> json) {
    if (json['running'] == true) {
      _running.add(chatId);
    } else {
      _running.remove(chatId);
    }
    if (json['waiting'] == true) {
      _waiting.add(chatId);
    } else {
      _waiting.remove(chatId);
    }
  }

  bool _hasPending(String chatId) =>
      _approvalChats.containsValue(chatId) ||
      _questionChats.containsValue(chatId) ||
      _editChats.containsValue(chatId);

  /// Принимает событие, если оно новее последнего и из того же экземпляра.
  ///
  /// Повтор бывает не только при нашем переподключении: сервер мог успеть
  /// записать событие в журнал и в живой поток. Дедупликация по `seq` не даёт
  /// применить его дважды. Номер из чужого `instanceId` не трогает
  /// [_lastEventSeq]: после смены сервера он не значит ничего.
  bool _acceptSseEvent(Map<String, dynamic> json, String? eventId) {
    final id =
        eventId ??
        (json['eventId'] is String ? json['eventId'] as String : null);
    if (id == null || id.isEmpty) return true;
    // Формат `instanceId:seq`. Другая форма означает чужой или будущий
    // формат: не дедуплицируем, чтобы не отбросить полезное событие.
    final parts = id.split(':');
    if (parts.length != 2) return true;
    final instance = parts.first;
    final current = _instanceId;
    if (current != null && instance != current) return true;
    var seq = json['seq'] is num ? (json['seq'] as num).toInt() : null;
    seq ??= int.tryParse(parts[1]);
    if (seq == null) return true;
    final last = _lastEventSeq;
    if (last != null && seq <= last) return false;
    _lastEventSeq = seq;
    return true;
  }

  /// Разбирает одно SSE-событие.
  ///
  /// [eventId] приходит из строки `id:`. По нему клиент отбрасывает повтор,
  /// если сервер прислал уже принятое событие, и запоминает место для
  /// `Last-Event-ID`. Событие без `id:` (старый сервер или служебный `reset`)
  /// обрабатывается как раньше.
  void _dispatch(String event, String raw, {String? eventId}) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return;
    final json = Map<String, dynamic>.from(decoded);
    if (!_acceptSseEvent(json, eventId)) return;
    switch (event) {
      case 'reset':
        // Сервер не смог продолжить журнал: снимки могли разойтись, а
        // `reset` — единственный сигнал, который нельзя потерять. Сбрасываем
        // номер: новые события могли начать нумерацию раньше последнего
        // принятого, и без этого клиент отбросил бы их как повтор.
        _lastEventSeq = null;
        _notifyReconnect();
      case 'approval':
        final request = _approval(json);
        _approvalChats[request.id] = request.chatId;
        _approvalsById[request.id] = request;
        _waiting.add(request.chatId);
        _approvals.add(request);
      case 'question':
        final question = _question(json);
        _questionChats[question.id] = question.chatId;
        _questionsById[question.id] = question;
        _waiting.add(question.chatId);
        _questions.add(question);
      case 'editFileChanges':
        final request = _editChangesRequest(json);
        _editChats[request.id] = request.chatId;
        _editsById[request.id] = request;
        _waiting.add(request.chatId);
        _editChanges.add(request);
      case 'questionDraftChanged':
        _applyQuestionDraft(json);
      case 'approvalDraftChanged':
        _applyApprovalDraft(json);
      case 'approvalResolved':
        final chatId = _string(json, 'chatId');
        final id = _string(json, 'requestId');
        _approvalChats.remove(id);
        _approvalsById.remove(id);
        if (!_hasPending(chatId)) _waiting.remove(chatId);
        _resolutions.add(
          ApprovalResolved(
            chatId: chatId,
            requestId: id,
            action: _approvalActionName(json['action']),
            origin: ActionOrigin.fromJson(json['origin']),
          ),
        );
      case 'questionResolved':
        final chatId = _string(json, 'chatId');
        final id = _string(json, 'questionId');
        _questionChats.remove(id);
        _questionsById.remove(id);
        if (!_hasPending(chatId)) _waiting.remove(chatId);
        _resolutions.add(
          QuestionResolved(
            chatId: chatId,
            questionId: id,
            origin: ActionOrigin.fromJson(json['origin']),
          ),
        );
      case 'editFileChangesResolved':
        final chatId = _string(json, 'chatId');
        final id = _string(json, 'requestId');
        _editChats.remove(id);
        _editsById.remove(id);
        if (!_hasPending(chatId)) _waiting.remove(chatId);
        _resolutions.add(
          EditFileChangesResolved(
            chatId: chatId,
            requestId: id,
            choice: _editChoiceName(json['choice']),
            origin: ActionOrigin.fromJson(json['origin']),
          ),
        );
      case 'clientSessionsChanged':
        if (json['sessions'] is List) {
          _applyClientSessions(json);
        } else {
          // Старый сервер присылал пустое событие: снимок читается запросом.
          unawaited(_refreshClientSessionsQuietly());
        }
      case 'devicePaired':
        final pairingId = _string(json, 'pairingId');
        final trustedAt = _date(json['trustedAt']);
        if (pairingId.isNotEmpty && trustedAt != null) {
          if (!_pairingEvents.isClosed) {
            _pairingEvents.add(
              DevicePairingEvent(
                pairingId: pairingId,
                deviceId: _string(json, 'deviceId'),
                deviceName: _string(json, 'deviceName'),
                trustedAt: trustedAt,
              ),
            );
          }
        }
      case 'deviceRequested':
        final request = DeviceRequestView.fromJson(
          json,
          revision: _int(json, 'revision'),
        );
        if (request != null) {
          _supportsDeviceRequests = true;
          _applyDeviceRequestEvent(
            DeviceRequested(request, revision: request.revision),
          );
        }
      case 'deviceRequestResolved':
        final request = DeviceRequestView.fromJson(
          json,
          revision: _int(json, 'revision'),
        );
        if (request != null) {
          _supportsDeviceRequests = true;
          _applyDeviceRequestEvent(
            DeviceRequestResolved(request, revision: request.revision),
          );
        }
      case 'handoffRequested':
        _applyHandoffEvent(
          ClientHandoffRequested(
            _handoffRequestFrom(json),
            revision: _int(json, 'revision'),
          ),
        );
      case 'handoffAccepted':
        _applyHandoffEvent(
          ClientHandoffAccepted(
            handoffId: _string(json, 'handoffId'),
            chatId: _string(json, 'chatId'),
            toSessionId: _string(json, 'toSessionId'),
            toDeviceName: _string(json, 'toDeviceName'),
            mode: ClientHandoffMode.parse(json['mode']),
            generation: _int(json, 'generation'),
            byCurrentSession: json['byCurrentSession'] == true,
            canRelease: json['canRelease'] == true,
            workspace: ClientWorkspace.fromJson(json['workspace']),
            revision: _int(json, 'revision'),
          ),
        );
      case 'handoffDeclined':
        _applyHandoffEvent(
          ClientHandoffDeclined(
            handoffId: _string(json, 'handoffId'),
            chatId: _string(json, 'chatId'),
            revision: _int(json, 'revision'),
          ),
        );
      case 'handoffCancelled':
        _applyHandoffEvent(
          ClientHandoffCancelled(
            handoffId: _string(json, 'handoffId'),
            chatId: _string(json, 'chatId'),
            reason: _string(json, 'reason'),
            revision: _int(json, 'revision'),
          ),
        );
      case 'handoffEnded':
        _applyHandoffEvent(
          ClientHandoffEnded(
            handoffId: _string(json, 'handoffId'),
            chatId: _string(json, 'chatId'),
            generation: _int(json, 'generation'),
            reason: _string(json, 'reason'),
            revision: _int(json, 'revision'),
          ),
        );
      case 'agentOverviewChanged':
        _applyAgentOverview(_agentOverviewFrom(json));
      case 'chatStatusChanged':
        // Новый сервер присылает `snoozed` в каждом снимке. Отсутствие поля
        // у старого демона не должно сбрасывать уже известную возможность:
        // после обновления демона снимок снова придёт с пустым списком.
        if (json.containsKey('snoozed')) _supportsSnooze = true;
        if (json.containsKey('pause')) _supportsPause = true;
        _applyAttention(_attentionSnapshotFrom(json));
      case 'notificationDigestDue':
        if (!_pauseDigestDue.isClosed) {
          _pauseDigestDue.add(_attentionDigestFrom(json));
        }
      case 'attentionDue':
        final chatId = _string(json, 'chatId');
        if (chatId.isNotEmpty && !_attentionDue.isClosed) {
          _attentionDue.add(chatId);
        }
      case 'undoChanged':
        _supportsUndo = true;
        _applyUndoActions(_undoActionsFrom(json));
      case 'turnStarted':
        final chatId = _string(json, 'chatId');
        _running.add(chatId);
        _turnSnapshots.remove(chatId);
        _events.add(AgentTurnStarted(chatId));
      case 'turnSnapshot':
        final chatId = _string(json, 'chatId');
        final snapshot = _turnSnapshot(json);
        _turnSnapshots[chatId] = snapshot;
        if (snapshot.isRunning) {
          _running.add(chatId);
        } else {
          _running.remove(chatId);
        }
        _events.add(
          AgentTurnSnapshot(
            chatId,
            text: snapshot.text,
            reasoning: snapshot.reasoning,
            isRunning: snapshot.isRunning,
            paused: snapshot.paused,
            pauseRequested: snapshot.pauseRequested,
            recovery: snapshot.recovery,
          ),
        );
      case 'pauseChanged':
        final chatId = _string(json, 'chatId');
        final requested = json['requested'] == true;
        final snapshot = _turnSnapshots[chatId];
        if (snapshot != null) {
          _turnSnapshots[chatId] = TurnSnapshot(
            text: snapshot.text,
            reasoning: snapshot.reasoning,
            isRunning: snapshot.isRunning,
            paused: snapshot.paused,
            pauseRequested: requested,
            recovery: snapshot.recovery,
          );
        }
        _events.add(AgentPauseChanged(chatId, requested: requested));
      case 'turnFinished':
        final chatId = _string(json, 'chatId');
        final end = _turnEnd(_string(json, 'end'));
        _running.remove(chatId);
        if (end == TurnEnd.paused) {
          // Пауза оставляет ход «продолжаемым»: снимок нужен экрану, который
          // откроется после события, чтобы сразу показать «Продолжить».
          _turnSnapshots[chatId] = const TurnSnapshot(paused: true);
        } else {
          _turnSnapshots.remove(chatId);
        }
        _events.add(
          AgentTurnFinished(
            chatId,
            end,
            origin: ActionOrigin.fromJson(json['origin']),
          ),
        );
        _publishState('chats');
        _publishState('projects');
      case 'messageAdded':
        _events.add(
          AgentMessageAdded(
            _string(json, 'chatId'),
            _message(Map<String, dynamic>.from(json['message'] as Map)),
          ),
        );
        _publishState('chats');
      case 'textDelta':
        _events.add(
          AgentTextDelta(
            _string(json, 'chatId'),
            '${json['text'] ?? ''}',
            reset: json['reset'] == true,
          ),
        );
      case 'reasoningDelta':
        _events.add(
          AgentReasoningDelta(
            _string(json, 'chatId'),
            '${json['text'] ?? ''}',
            reset: json['reset'] == true,
          ),
        );
      case 'runChanged':
        final run = _run(Map<String, dynamic>.from(json['run'] as Map));
        if (!run.isActive) _remoteExec.forget(run.id);
        _events.add(AgentRunChanged(_string(json, 'chatId'), run));
      case 'runClaimChanged':
        final claim = RunControlState.fromJson(json['claim']);
        if (claim != null) {
          _events.add(
            AgentRunClaimChanged(
              _string(json, 'chatId'),
              runId: claim.runId,
              claim: claim,
              reason: _string(json, 'reason'),
            ),
          );
        }
      case 'queueChanged':
        final chatId = _string(json, 'chatId');
        final revision = _int(json, 'queueRevision');
        final current = _queueRevisions[chatId] ?? 0;
        if (revision < current) break;
        final items = json['items'];
        if (items is List) {
          _queueRevisions[chatId] = revision;
          _queues[chatId] = [
            for (final item in items)
              if (item is Map) _queuedPrompt(Map<String, dynamic>.from(item)),
          ];
        } else {
          // Старый сервер присылал только size: догружаем снимок.
          unawaited(_trySyncSession(chatId));
        }
        _events.add(
          AgentQueueChanged(
            chatId,
            _queues[chatId] ?? const [],
            revision: revision,
          ),
        );
      case 'failure':
        _events.add(
          AgentFailureRaised(
            _string(json, 'chatId'),
            GenericFailure('${json['message'] ?? ''}'),
          ),
        );
      case 'trustNeeded':
        _events.add(
          AgentTrustNeeded(
            _string(json, 'chatId'),
            json['workspace'] as String?,
          ),
        );
      case 'usage':
        _events.add(
          AgentUsageUpdated(
            _string(json, 'chatId'),
            _int(json, 'promptTokens'),
            _int(json, 'limit'),
            estimated: json['estimated'] == true,
            contextWindowKnown: json['contextWindowKnown'] as bool? ?? true,
            dailyCostUsd: _double(json['dailyCostUsd']),
            dailyBudgetUsd: _double(json['dailyBudgetUsd']),
          ),
        );
      case 'stateChanged':
        _events.add(AgentStateChanged(_string(json, 'chatId')));
      case 'chatChanged':
        _events.add(AgentStateChanged(_string(json, 'chatId')));
      case 'chatReadChanged':
        // Курсор прочтения — часть снимка списка чатов. Отдельного события
        // для ленты не нужно: позиция прокрутки остаётся у устройства.
        _publishState('chats');
      case 'chatDeleted':
        final chatId = _string(json, 'chatId');
        _running.remove(chatId);
        _waiting.remove(chatId);
        _turnSnapshots.remove(chatId);
        _queues.remove(chatId);
        _queueRevisions.remove(chatId);
        _events.add(AgentChatDeleted(chatId));
      case 'stateAreaChanged':
        final area = _string(json, 'area');
        if (area == 'settings') {
          unawaited(_refreshSettingsFromRemote());
        } else if (area == 'models') {
          unawaited(_refreshModelsFromRemote());
        }
        _publishState(area);
      case 'modelRuntime':
        _publishRuntime(ModelRuntimeState.fromJson(json['runtime']));
      case 'localModels':
        _publishLocalModels(LocalModelsState.fromJson(json));
      case 'draftChanged':
        if (!_draftChanges.isClosed) {
          _draftChanges.add(_string(json, 'chatId'));
        }
      case 'draftCrdtChanged':
        if (!_draftCrdtChanges.isClosed) {
          _draftCrdtChanges.add(
            DraftCrdtUpdate(
              chatId: _string(json, 'chatId'),
              revision: _int(json, 'revision'),
              draftRevision: _int(json, 'draftRevision'),
              state: DraftCrdtState.fromJson(json['state']),
            ),
          );
        }
      case 'draftPresenceChanged':
        if (!_draftPresenceChanges.isClosed) {
          _draftPresenceChanges.add(
            DraftCursor(
              chatId: _string(json, 'chatId'),
              sessionId: _string(json, 'sessionId'),
              deviceName: _string(json, 'deviceName'),
              offset: _int(json, 'offset'),
              selectionEnd: json['selectionEnd'] is num
                  ? (json['selectionEnd'] as num).toInt()
                  : null,
              updatedAt: _time(json, 'updatedAt'),
              own: json['own'] == true,
            ),
          );
        }
      case 'draftPresenceLeft':
        if (!_draftPresenceLeft.isClosed) {
          _draftPresenceLeft.add(
            DraftPresenceLeft(
              chatId: _string(json, 'chatId'),
              sessionId: _string(json, 'sessionId'),
            ),
          );
        }
      case 'companionUploadReceived':
        if (!_receivedUploads.isClosed) {
          _receivedUploads.add(
            CompanionUploadReceived(
              grantId: _string(json, 'grantId'),
              chatId: _string(json, 'chatId'),
              kind: _string(json, 'kind'),
              name: json['name'] is String ? json['name'] as String : null,
              chars: _int(json, 'chars'),
            ),
          );
        }
      case 'companionGrantClosed':
        if (!_closedGrants.isClosed) {
          _closedGrants.add(
            CompanionGrantClosed(
              grantId: _string(json, 'grantId'),
              chatId: _string(json, 'chatId'),
              reason: _string(json, 'reason'),
            ),
          );
        }
      case 'guestHandoffApproved':
        if (!_guestHandoffChanges.isClosed) {
          _guestHandoffChanges.add(
            GuestHandoffApproved(
              grantId: _string(json, 'grantId'),
              chatId: _string(json, 'chatId'),
              scope:
                  GuestHandoffScope.parse(json['scope']) ??
                  GuestHandoffScope.read,
              deviceName: _string(json, 'deviceName'),
              expiresAt: _time(json, 'expiresAt'),
            ),
          );
        }
      case 'guestHandoffClosed':
        if (!_guestHandoffChanges.isClosed) {
          _guestHandoffChanges.add(
            GuestHandoffClosed(
              grantId: _string(json, 'grantId'),
              chatId: _string(json, 'chatId'),
              reason: _string(json, 'reason'),
            ),
          );
        }
    }
  }

  @override
  Future<SpeechCatalog> speechCatalog() async {
    final json = await _send('GET', '/speech');
    final map = _asMap(json);
    final models = [
      for (final raw in map['models'] as List? ?? const [])
        if (raw is Map) _speechModel(Map<String, dynamic>.from(raw)),
    ];
    final supportsManifests = map['supportsModelManifests'];
    return SpeechCatalog(
      supported: map['supported'] != false,
      // Первый формат с манифестами не имел отдельного флага. Пустой ответ
      // без флага ничего не обещает: не предлагаем неизвестный серверу API.
      supportsModelManifests: supportsManifests is bool
          ? supportsManifests
          : models.any((model) => model.hasManifest),
      supportsDictationEditing: map['supportsDictationEditing'] == true,
      selectedId: map['selectedId'] is String
          ? map['selectedId'] as String
          : null,
      error: map['error'] is String ? map['error'] as String : null,
      models: models,
    );
  }

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) async {
    final json = await _send(
      'POST',
      '/speech/hugging-face',
      body: {'repo': repo},
    );
    return SpeechRepository.fromJson(_asMap(json));
  }

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) async {
    await _send('POST', '/speech/models', body: manifest.toJson());
  }

  @override
  Future<void> installSpeechModel(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/install');
  }

  @override
  Future<void> validateSpeechModel(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/validate');
  }

  @override
  Future<void> cancelSpeechModelInstall(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/cancel');
  }

  @override
  Future<void> removeSpeechModel(String id) async {
    await _send('DELETE', '/speech/models/${Uri.encodeComponent(id)}');
  }

  @override
  Future<void> selectSpeechModel(String id) async {
    await _send('PUT', '/speech/model', body: {'id': id});
  }

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async {
    await _ensureSession();
    final request =
        http.Request(
            'POST',
            _url('/speech/transcribe').replace(
              queryParameters: {'model': modelId, 'sampleRate': '$sampleRate'},
            ),
          )
          ..headers.addAll({
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/octet-stream',
            for (final entry in clientHeaders.entries) entry.key: entry.value,
            _clientSessionHeader: ?_sessionId,
          })
          ..bodyBytes = pcm16;
    final streamed = await _client.send(request).timeout(timeout);
    final response = await http.Response.fromStream(streamed).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _error(response);
    }
    final decoded = jsonDecode(response.body);
    return decoded is Map ? '${decoded['text'] ?? ''}' : '';
  }

  @override
  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async {
    final json = await _send('POST', '/speech/edit', body: request.toJson());
    return DictationEditResult.fromJson(_asMap(json));
  }

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    await _ensureSession();
    final firstSession = _sessionId;
    if (firstSession == null || firstSession.isEmpty) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    try {
      return await _connectSpeechStream(modelId, sampleRate: sampleRate);
    } on SpeechException catch (error) {
      // Сервер проверяет сессию до открытия модели, поэтому
      // `session_expired` и `session_unknown` означают устаревший локальный
      // id. Это случается после долгой фоновой вкладки или перезапуска
      // агента: остальные запросы лечатся в `_send`, и поток обязан так же
      // один раз пройти рукопожатие заново, иначе диктовка падает до
      // следующего heartbeat.
      if (error.code != 'session_expired' && error.code != 'session_unknown') {
        rethrow;
      }
      // Параллельный запрос мог уже получить новую сессию: чужой свежий id
      // не сбрасываем.
      if (_sessionId == firstSession) _sessionId = null;
      await _ensureSession();
      final next = _sessionId;
      if (next == null || next.isEmpty) rethrow;
      return _connectSpeechStream(modelId, sampleRate: sampleRate);
    }
  }

  /// Открывает WebSocket и ждёт прикладной `ready` от сервера.
  ///
  /// Одна попытка и один сокет: повтор после отказа по сессии делает
  /// [openSpeechStream], чтобы не держать два соединения на один вызов.
  Future<SpeechStreamHandle> _connectSpeechStream(
    String modelId, {
    required int sampleRate,
  }) async {
    final sessionId = _sessionId;
    if (sessionId == null || sessionId.isEmpty) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    final basePath = baseUri.path.replaceAll(RegExp(r'/+$'), '');
    final uri = baseUri.replace(
      scheme: baseUri.scheme == 'https' ? 'wss' : 'ws',
      path: '$basePath/api/v1/speech/stream',
      queryParameters: {'model': modelId, 'sampleRate': '$sampleRate'},
    );
    final channel = WebSocketChannel.connect(
      uri,
      protocols: ['pw-speech-v1', 'bearer.$token'],
    );
    await channel.ready.timeout(timeout);
    // Пока шло соединение, могло пройти рукопожатие: используем самый
    // свежий id, а не прочитанный до `ready`.
    final currentSessionId = _sessionId;
    if (currentSessionId == null || currentSessionId.isEmpty) {
      await channel.sink.close();
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    final stream = _RemoteSpeechStream(
      channel,
      sessionId: currentSessionId,
      sessionChanges: _sessionIdChanges.stream,
    );
    try {
      await stream.ready.timeout(timeout);
    } on Object {
      await stream.cancel();
      rethrow;
    }
    return stream;
  }

  SpeechModelInfo _speechModel(Map<String, dynamic> map) {
    final manifestJson = map['manifest'];
    final manifest = manifestJson is Map
        ? SpeechModelManifest.fromJson(Map<String, dynamic>.from(manifestJson))
        : SpeechModelManifest(
            id: '${map['id'] ?? ''}',
            title: '${map['title'] ?? ''}',
            family: map['kind'] == 'offline'
                ? SpeechModelFamily.offlineWhisper
                : SpeechModelFamily.onlineTransducer,
            modelType: '${map['modelType'] ?? ''}',
            languages: [
              for (final language in map['languages'] as List? ?? const [])
                if (language is String) language,
            ],
            sourceRepo: '',
            revision: '',
            assets: const [],
          );
    return SpeechModelInfo(
      manifest: manifest,
      legacySizeBytes: manifestJson is Map ? null : _int(map, 'sizeBytes'),
      status:
          SpeechModelStatus.values.asNameMap()['${map['status']}'] ??
          (map['installed'] == true
              ? SpeechModelStatus.ready
              : map['installing'] == true
              ? SpeechModelStatus.downloading
              : SpeechModelStatus.missing),
      receivedBytes: _int(map, 'receivedBytes'),
      filesComplete: map['filesComplete'] == true || map['installed'] == true,
      error: map['error'] is String ? map['error'] as String : null,
      validationError: map['validationError'] is String
          ? map['validationError'] as String
          : null,
      validationLog: map['validationLog'] is String
          ? map['validationLog'] as String
          : null,
    );
  }
}

Project _project(Map<String, dynamic> json) => Project(
  id: _string(json, 'id'),
  hostId: _string(json, 'hostId'),
  name: _string(json, 'name'),
  workspace: _string(json, 'workspace'),
  workspaceKey: _string(json, 'workspaceKey'),
  policyProfileId: json['policyProfileId'] as String?,
  trustAgentsMd: json['trustAgentsMd'] == true,
  skillsInitialized: json['skillsInitialized'] == true,
  archivedAt: _date(json['archivedAt']),
  revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
  createdAt: _date(json['createdAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
  updatedAt: _date(json['updatedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
);

Map<String, Object?> _projectBody(Project project) => {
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

ProjectMemory _memory(Map<String, dynamic> json) => ProjectMemory(
  projectId: _string(json, 'projectId'),
  summary: _string(json, 'summary'),
  updatedAt: _date(json['updatedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
);

ProjectSkill _skill(Map<String, dynamic> json) =>
    ProjectSkill(name: _string(json, 'name'), trusted: json['trusted'] == true);

PolicyProfile _policy(Map<String, dynamic> json) => PolicyProfile(
  id: _string(json, 'id'),
  name: _string(json, 'name'),
  description: json['description'] as String?,
  profile: SecurityProfile.decode('${json['profile'] ?? '{}'}'),
  createdAt: _date(json['createdAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
  updatedAt: _date(json['updatedAt']) ?? DateTime.fromMillisecondsSinceEpoch(0),
);

Map<String, Object?> _policyBody(PolicyProfile profile) => {
  'name': profile.name,
  'description': profile.description,
  'profile': profile.profile.encode(),
  'createdAt': profile.createdAt.toUtc().toIso8601String(),
  'updatedAt': profile.updatedAt.toUtc().toIso8601String(),
};

AgentSettingsSnapshot _snapshotFrom(Map<String, dynamic> json) {
  final rawLimits = json['limits'];
  final rawCatalog = json['catalog'];
  final catalog = rawCatalog is Map
      ? _catalogFrom(Map<String, dynamic>.from(rawCatalog))
      : const ModelCatalogState();
  return AgentSettingsSnapshot(
    defaultModel: '${json['defaultModel'] ?? ''}',
    titleModel: '${json['titleModel'] ?? ''}',
    memoryModel: '${json['memoryModel'] ?? ''}',
    dictationModel: '${json['dictationModel'] ?? ''}',
    subagentModel: '${json['subagentModel'] ?? ''}',
    fallbackModel: '${json['fallbackModel'] ?? ''}',
    defaultReasoning: ReasoningPreference.parse(
      json['defaultReasoning'] as String?,
    ),
    memoryReasoning: ReasoningPreference.parse(
      json['memoryReasoning'] as String?,
    ),
    dictationReasoning: ReasoningPreference.parse(
      json['dictationReasoning'] as String?,
    ),
    subagentReasoning: ReasoningPreference.parse(
      json['subagentReasoning'] as String?,
    ),
    fallbackReasoning: ReasoningPreference.parse(
      json['fallbackReasoning'] as String?,
    ),
    defaultPolicy: '${json['defaultPolicy'] ?? 'ask'}',
    denylist: [
      for (final item in (json['denylist'] as List? ?? const []))
        if (item is String) item,
    ],
    securityProfile: SecurityProfile.decode(
      '${json['securityProfile'] ?? '{}'}',
    ),
    limits: rawLimits is Map
        ? AppLimits.fromJson(jsonEncode(Map<String, dynamic>.from(rawLimits)))
        : const AppLimits(),
    pinnedModels: [
      for (final item in (json['pinnedModels'] as List? ?? const []))
        if (item is String) item,
    ],
    stepsDisplay: json['steps'] is Map
        ? _steps(Map<String, dynamic>.from(json['steps'] as Map))
        : StepsDisplay.defaults,
    catalog: catalog,
  );
}

LlmKeyInfo _keyInfo(Map<String, dynamic> json) => LlmKeyInfo(
  label: '${json['label'] ?? ''}',
  usage: _double(json['usage']) ?? 0,
  limit: _double(json['limit']),
  limitRemaining: _double(json['limitRemaining']),
  limitReset: json['limitReset'] as String?,
  isFreeTier: json['isFreeTier'] == true,
  expiresAt: _date(json['expiresAt']),
);

StepsDisplay _steps(Map<String, dynamic> json) => StepsDisplay(
  group: json['group'] != false,
  expandWhileActive: json['expandWhileActive'] != false,
  thoughts: ThoughtsVisibility.values.byName('${json['thoughts'] ?? 'all'}'),
  tools: ToolsVisibility.values.byName('${json['tools'] ?? 'all'}'),
);

ModelCatalogState _catalogFrom(Map<String, dynamic> json) => ModelCatalogState(
  models: [
    for (final item in (json['models'] as List? ?? const []))
      if (item is Map) _model(Map<String, dynamic>.from(item)),
  ],
  saved: {
    for (final entry in (json['saved'] as Map? ?? const {}).entries)
      '${entry.key}': _savedModel(
        Map<String, dynamic>.from(entry.value as Map),
      ),
  },
  syncedAt: _date(json['syncedAt']),
  loading: json['loading'] == true,
  error: json['error'] as String?,
  providers: [
    for (final item in (json['providers'] as List? ?? const []))
      if (item is Map) _descriptorFrom(Map<String, dynamic>.from(item)),
  ],
  providerStatuses: {
    for (final entry in (json['providerStatuses'] as Map? ?? const {}).entries)
      '${entry.key}': _providerStatusFrom(
        Map<String, dynamic>.from(entry.value as Map),
      ),
  },
);

/// Дескриптор провайдера из JSON-ответа.
LlmProviderDescriptor _descriptorFrom(Map<String, dynamic> json) =>
    LlmProviderDescriptor(
      id: _string(json, 'id'),
      label: _string(json, 'label'),
      modelPrefix: '${json['modelPrefix'] ?? ''}',
      defaultBaseUrl: json['defaultBaseUrl'] as String?,
      requiresApiKey: json['requiresApiKey'] == true,
      supportsApiKey: json['supportsApiKey'] != false,
      supportsBaseUrl: json['supportsBaseUrl'] == true,
      supportsEnabledToggle: json['supportsEnabledToggle'] != false,
      supportsKeyInfo: json['supportsKeyInfo'] == true,
      apiKeyExample: json['apiKeyExample'] as String?,
    );

/// Статус провайдера из JSON-ответа. Секрет сюда не попадает.
LlmProviderStatus _providerStatusFrom(Map<String, dynamic> json) =>
    LlmProviderStatus(
      id: _string(json, 'id'),
      enabled: json['enabled'] != false,
      baseUrl: json['baseUrl'] as String?,
      apiKeySet: json['apiKeySet'] == true,
      apiKeyTail: '${json['apiKeyTail'] ?? ''}',
      available: json['available'] == true,
      modelCount: json['modelCount'] as int?,
      error: json['error'] as String?,
      checkedAt: _date(json['checkedAt']),
      keyInfo: json['keyInfo'] is Map
          ? _keyInfo(Map<String, dynamic>.from(json['keyInfo'] as Map))
          : null,
    );

/// Список статусов из ответа `GET /providers`.
List<LlmProviderStatus> _providerStatusesFrom(Object? json) {
  if (json is! Map) return const [];
  final items = json['providers'];
  if (items is! List) return const [];
  return [
    for (final item in items)
      if (item is Map) _providerStatusFrom(Map<String, dynamic>.from(item)),
  ];
}

LlmModelInfo _model(Map<String, dynamic> json) => LlmModelInfo(
  id: _string(json, 'id'),
  name: _string(json, 'name'),
  contextLength: json['contextLength'] as int?,
  supportsTools: json['supportsTools'] == true,
  promptPrice: json['promptPrice'] as String?,
  completionPrice: json['completionPrice'] as String?,
  created: json['created'] as int?,
  inputModalities: json['inputModalities'] is List
      ? [for (final item in json['inputModalities'] as List) '$item']
      : null,
  reasoning: LlmReasoningCapability.fromJson(json['reasoning']),
);

SavedModel _savedModel(Map<String, dynamic> json) => SavedModel(
  id: _string(json, 'id'),
  name: _string(json, 'name'),
  contextLength: json['contextLength'] as int?,
  supportsTools: json['supportsTools'] == true,
  inputModalities: json['inputModalities'] is List
      ? [for (final item in json['inputModalities'] as List) '$item']
      : null,
  reasoning: LlmReasoningCapability.fromJson(json['reasoning']),
);

Map<String, Object?> _chatBody(Chat chat) => {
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
  'createdAt': chat.createdAt.toUtc().toIso8601String(),
  'updatedAt': chat.updatedAt.toUtc().toIso8601String(),
};

Chat _chat(Map<String, dynamic> json) => Chat(
  id: _string(json, 'id'),
  hostId: _string(json, 'hostId'),
  projectId: json['projectId'] as String?,
  kind: ChatKind.values.byName('${json['kind'] ?? 'main'}'),
  parentChatId: json['parentChatId'] as String?,
  rootChatId: json['rootChatId'] as String?,
  depth: _int(json, 'depth'),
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
  draft: json['draft'] is Map
      ? _draft(Map<String, dynamic>.from(json['draft'] as Map))
      : ChatDraft.empty,
  messageEdits: decodeMessageEdits('${json['messageEdits'] ?? ''}'),
  draftRevision: _int(json, 'draftRevision'),
  draftCrdtRevision: _int(json, 'draftCrdtRevision'),
  draftCrdt: json['draftCrdt'] == null
      ? null
      : DraftCrdtState.fromJson(json['draftCrdt']),
  messageEditsRevision: _int(json, 'messageEditsRevision'),
  revision: _int(json, 'revision'),
  lastReadSeq: _int(json, 'lastReadSeq'),
  readRevision: _int(json, 'readRevision'),
  lastMessageSeq: _int(json, 'lastMessageSeq'),
  unreadCount: _int(json, 'unreadCount'),
  createdAt: _time(json, 'createdAt'),
  updatedAt: _time(json, 'updatedAt'),
);

ChatDraft _draft(Map<String, dynamic> json) => ChatDraft(
  text: '${json['text'] ?? ''}',
  attachments: [
    for (final item in (json['attachments'] as List? ?? const []))
      if (item is Map) AttachmentRef.fromJson(Map<String, dynamic>.from(item)),
  ],
  mentions: [
    for (final item in (json['mentions'] as List? ?? const []))
      if (item is Map) MentionRef.fromJson(Map<String, dynamic>.from(item)),
  ],
);

SearchHit _searchHit(Map<String, dynamic> json) => SearchHit(
  kind: SearchHitKind.values.byName('${json['kind'] ?? 'message'}'),
  title: _string(json, 'title'),
  score: (json['score'] as num?)?.toDouble() ?? 0,
  chatId: json['chatId'] as String?,
  chatTitle: json['chatTitle'] as String?,
  projectId: json['projectId'] as String?,
  messageId: json['messageId'] as String?,
  seq: json['seq'] is num ? (json['seq'] as num).toInt() : null,
  snippet: json['snippet'] as String?,
);

ChatMessage _message(Map<String, dynamic> json) => ChatMessage(
  id: _string(json, 'id'),
  chatId: _string(json, 'chatId'),
  seq: _int(json, 'seq'),
  role: MessageRole.values.byName(_string(json, 'role')),
  text: '${json['text'] ?? ''}',
  reasoning: '${json['reasoning'] ?? ''}',
  toolCalls: [
    for (final call in (json['toolCalls'] as List? ?? const []))
      ToolCallRef.fromJson(Map<String, dynamic>.from(call as Map)),
  ],
  toolCallId: json['toolCallId'] as String?,
  attachments: [
    for (final attachment in (json['attachments'] as List? ?? const []))
      AttachmentRef(
        name: '${(attachment as Map)['name'] ?? ''}',
        mode: AttachmentMode.values.byName('${attachment['mode'] ?? 'file'}'),
        id: attachment['id'] as String?,
        mimeType: attachment['mimeType'] as String?,
        sizeBytes: _int(Map<String, dynamic>.from(attachment), 'sizeBytes'),
      ),
  ],
  mentions: [
    for (final mention in (json['mentions'] as List? ?? const []))
      if (mention is Map)
        MentionRef.fromJson(Map<String, dynamic>.from(mention)),
  ],
  createdAt: _time(json, 'createdAt'),
);

List<ClientSessionView> _clientSessionsFrom(Map<String, dynamic> json) => [
  for (final item in (json['sessions'] as List? ?? const []))
    if (item is Map) _clientSessionView(Map<String, dynamic>.from(item)),
];

/// Разбирает снимок handoff из `GET /client/handoffs`.
ClientHandoffSnapshot _handoffSnapshotFrom(Map<String, dynamic> json) =>
    ClientHandoffSnapshot(
      pending: [
        for (final item in (json['pending'] as List? ?? const []))
          if (item is Map) _handoffRequestFrom(Map<String, dynamic>.from(item)),
      ],
      outgoing: [
        for (final item in (json['outgoing'] as List? ?? const []))
          if (item is Map) _handoffRequestFrom(Map<String, dynamic>.from(item)),
      ],
      active: [
        for (final item in (json['active'] as List? ?? const []))
          if (item is Map) _handoffOwnerFrom(Map<String, dynamic>.from(item)),
      ],
      revision: _int(json, 'revision'),
    );

ClientHandoffRequestView _handoffRequestFrom(Map<String, dynamic> item) {
  final createdAt = _date(item['createdAt']) ?? DateTime.now();
  final handoffId = _string(item, 'handoffId');
  return ClientHandoffRequestView(
    id: handoffId.isEmpty ? _string(item, 'id') : handoffId,
    chatId: _string(item, 'chatId'),
    chatTitle: '${item['chatTitle'] ?? ''}',
    fromSessionId: _string(item, 'fromSessionId'),
    fromDeviceName: '${item['fromDeviceName'] ?? ''}',
    toSessionId: _string(item, 'toSessionId'),
    mode: ClientHandoffMode.parse(item['mode']),
    anchorSeq: item['anchorSeq'] is num
        ? (item['anchorSeq'] as num).toInt()
        : null,
    workspace: ClientWorkspace.fromJson(item['workspace']),
    createdAt: createdAt,
    expiresAt: _date(item['expiresAt']) ?? createdAt,
    revision: _int(item, 'revision'),
  );
}

ClientHandoffOwnerView _handoffOwnerFrom(Map<String, dynamic> item) {
  final acceptedAt = _date(item['acceptedAt']) ?? DateTime.now();
  return ClientHandoffOwnerView(
    handoffId: _string(item, 'handoffId'),
    chatId: _string(item, 'chatId'),
    ownerSessionId: _string(item, 'ownerSessionId'),
    ownerDeviceName: '${item['ownerDeviceName'] ?? ''}',
    mode: ClientHandoffMode.parse(item['mode']),
    generation: _int(item, 'generation'),
    acceptedAt: acceptedAt,
    ownedByCurrent: item['ownedByCurrent'] == true,
    canRelease: item['canRelease'] == true,
    revision: _int(item, 'revision'),
  );
}

ClientSessionView _clientSessionView(Map<String, dynamic> item) {
  final focused = item['focused'] == true;
  return ClientSessionView(
    id: _string(item, 'id'),
    deviceId: '${item['deviceId'] ?? ''}',
    clientId: '${item['clientId'] ?? ''}',
    clientApp: '${item['clientApp'] ?? ''}',
    clientVersion: '${item['clientVersion'] ?? ''}',
    clientBuild: '${item['clientBuild'] ?? ''}',
    clientPlatform: '${item['clientPlatform'] ?? ''}',
    deviceName: '${item['deviceName'] ?? ''}',
    activeChatId: item['activeChatId'] as String?,
    createdAt: _time(item, 'createdAt'),
    lastSeenAt: _time(item, 'lastSeenAt'),
    expiresAt: _time(item, 'expiresAt'),
    focused: focused,
    // Старый сервер не присылает `active`: для совместимости фокус остаётся
    // признаком присутствия, как было до появления idle-детекта.
    active: item['active'] is bool ? item['active'] as bool : focused,
    // Старый сервер не адресует уведомления: все экраны остаются целями,
    // иначе после обновления клиента уведомления пропали бы везде.
    attention: item['attention'] != false,
    // Старый сервер не умеет ручной выбор: поле отсутствует, действие скрыто.
    control: item['control'] == true,
    visibility: ClientVisibility.parse(item['visibility']),
    lastInteractionAt: _date(item['lastInteractionAt']),
    // Старый сервер не присылал поле: открытый чат считался видимым целиком.
    activeChatAtEnd: item['activeChatAtEnd'] != false,
    online: item['online'] != false,
    current: item['current'] == true,
    openChatIds: [
      for (final id in (item['openChatIds'] as List? ?? const []))
        if (id is String && id.isNotEmpty) id,
    ],
    activeArea: ClientWorkspaceArea.parse(item['activeArea']),
    activeProjectId: item['activeProjectId'] as String?,
    followSession:
        item['followSession'] is String &&
            (item['followSession'] as String).isNotEmpty
        ? item['followSession'] as String
        : null,
    lastVisibleSeq: item['lastVisibleSeq'] is num
        ? (item['lastVisibleSeq'] as num).toInt()
        : null,
    capabilities: DeviceCapabilities.fromJson(item['capabilities']),
    capabilitiesRevision: _int(item, 'capabilitiesRevision'),
    // Старый сервер поле не присылает: сессия остаётся обычным экраном.
    mode: ClientSessionMode.parse(item['mode']),
  );
}

ClientDeviceView _clientDeviceView(Map<String, dynamic> item) {
  final firstSeen = _date(item['firstSeenAt']);
  final lastSeen = _date(item['lastSeenAt']);
  final now = DateTime.now();
  return ClientDeviceView(
    id: '${item['id'] ?? ''}',
    name: '${item['name'] ?? ''}',
    platform: '${item['platform'] ?? ''}',
    app: '${item['app'] ?? ''}',
    version: '${item['version'] ?? ''}',
    firstSeenAt: firstSeen ?? lastSeen ?? now,
    lastSeenAt: lastSeen ?? firstSeen ?? now,
    online: item['online'] == true,
    sessionCount: _int(item, 'sessionCount'),
    current: item['current'] == true,
    trusted: item['trusted'] == true,
    trustedAt: _date(item['trustedAt']),
    control: item['control'] == true,
    push: RemoteAgentApi._devicePushRegistration(
      item['push'],
      deviceId: '${item['id'] ?? ''}',
    ),
    capabilities: DeviceCapabilities.fromJson(item['capabilities']),
    capabilitiesRevision: _int(item, 'capabilitiesRevision'),
    approvalPolicy: DeviceApprovalPolicy.parse(item['approvalPolicy']),
    approvalPolicyRevision: _int(item, 'approvalPolicyRevision'),
  );
}

/// Совпадают ли два снимка реестра для целей публикации.
///
/// Сравнение по значимым полям, а не по идентичности: каждый ответ создаёт
/// новые объекты, и без этого поток устройств шумел бы на каждом присутствии.
bool _sameClientDevices(
  List<ClientDeviceView> left,
  List<ClientDeviceView> right,
) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    final a = left[index];
    final b = right[index];
    if (a.id != b.id ||
        a.name != b.name ||
        a.platform != b.platform ||
        a.app != b.app ||
        a.version != b.version ||
        a.firstSeenAt != b.firstSeenAt ||
        a.lastSeenAt != b.lastSeenAt ||
        a.online != b.online ||
        a.sessionCount != b.sessionCount ||
        a.current != b.current ||
        a.trusted != b.trusted ||
        a.trustedAt != b.trustedAt ||
        a.control != b.control ||
        a.capabilities != b.capabilities ||
        a.capabilitiesRevision != b.capabilitiesRevision ||
        a.approvalPolicy != b.approvalPolicy ||
        a.approvalPolicyRevision != b.approvalPolicyRevision ||
        !_sameDevicePush(a.push, b.push)) {
      return false;
    }
  }
  return true;
}

/// Совпадают ли push-настройки устройства для подавления лишних событий.
bool _sameDevicePush(
  DevicePushRegistration? left,
  DevicePushRegistration? right,
) {
  if (identical(left, right)) return true;
  if (left == null || right == null) return false;
  return left.policy == right.policy &&
      left.hasToken == right.hasToken &&
      left.revision == right.revision &&
      left.quietHours.enabled == right.quietHours.enabled &&
      left.quietHours.startMinutes == right.quietHours.startMinutes &&
      left.quietHours.endMinutes == right.quietHours.endMinutes &&
      left.quietHours.utcOffsetMinutes == right.quietHours.utcOffsetMinutes;
}

TurnSnapshot _turnSnapshot(
  Map<String, dynamic> json, {
  bool paused = false,
  bool pauseRequested = false,
  TurnRecovery? recovery,
}) => TurnSnapshot(
  text: '${json['text'] ?? ''}',
  reasoning: '${json['reasoning'] ?? ''}',
  isRunning: json['isRunning'] != false,
  paused: json['paused'] == true || paused,
  pauseRequested: json['pauseRequested'] == true || pauseRequested,
  recovery: recovery ?? TurnRecovery.fromJson(json['recovery']),
);

/// Конец хода из `turnFinished`.
///
/// Демон может знать больше значений, чем эта сборка клиента: неизвестный
/// `end` не должен ронять разбор SSE. Брошенное здесь исключение обрывает
/// поток, теряет событие и оставляет ход «идущим» до переоткрытия чата.
/// Неизвестный конец считаем остановкой: она снимает признак работы и не
/// выдаёт пользователю уведомление о завершении или сбое.
TurnEnd _turnEnd(String name) {
  final end = TurnEnd.values.asNameMap()[name];
  if (end != null) return end;
  AppLog.root.warning('unknown turn end from server: $name');
  return TurnEnd.stopped;
}

ToolRun _run(Map<String, dynamic> json) => ToolRun(
  id: _string(json, 'id'),
  chatId: _string(json, 'chatId'),
  messageId: _string(json, 'messageId'),
  toolName: _string(json, 'toolName'),
  argsJson: '${json['argsJson'] ?? ''}',
  command: json['command'] as String?,
  background: json['background'] == true,
  status: ToolRunStatus.values.byName(_string(json, 'status')),
  resultError: json['resultError'] == true,
  pid: json['pid'] as int?,
  exitCode: json['exitCode'] as int?,
  timedOut: json['timedOut'] == true,
  outputText: json['outputText'] as String?,
  outputTruncated: json['outputTruncated'] == true,
  resultPreview: json['resultPreview'] as String?,
  startedAt: _time(json, 'startedAt'),
  finishedAt: _date(json['finishedAt']),
  toolCallId: json['toolCallId'] as String?,
  pendingCard: json['pendingCard'] == null
      ? null
      : jsonEncode(json['pendingCard']),
  control: RunControlState.fromJson(json['claim']),
);

QueuedPrompt _queuedPrompt(Map<String, dynamic> json) {
  final text = '${json['text'] ?? ''}';
  final id = '${json['id'] ?? ''}';
  final origin = ActionOrigin.fromJson(json['origin']);
  if (json['isEvent'] == true) {
    return QueuedPrompt.event(text, id: id, origin: origin);
  }
  return QueuedPrompt.user(
    text,
    id: id,
    // Старый сервер не присылал `kind`: его мягкий drain был steering.
    kind: json['kind'] == QueuedPromptKind.queue.name
        ? QueuedPromptKind.queue
        : QueuedPromptKind.steer,
    attachments: [
      for (final item in (json['attachments'] as List? ?? const []))
        if (item is Map)
          AttachmentRef.fromJson(Map<String, dynamic>.from(item)),
    ],
    mentions: [
      for (final mention in (json['mentions'] as List? ?? const []))
        if (mention is Map)
          MentionRef.fromJson(Map<String, dynamic>.from(mention)),
    ],
    note: json['note'] as String?,
    origin: origin,
  );
}

/// Разбирает решение по карточке подтверждения из SSE.
///
/// Старый сервер присылал только факт закрытия: неизвестное значение даёт
/// `null`, и интерфейс показывает нейтральное «решено на устройстве», а не
/// выдумывает подтверждение.
ApprovalAction? _approvalActionName(Object? value) => switch (value) {
  final String name => ApprovalAction.values.asNameMap()[name],
  _ => null,
};

/// Разбирает выбор по карточке файлов из SSE. `null` — старый сервер.
EditFileChangesChoice? _editChoiceName(Object? value) => switch (value) {
  final String name => EditFileChangesChoice.values.asNameMap()[name],
  _ => null,
};

Map<String, Object?> _attachmentBody(AttachmentRef attachment) => {
  'name': attachment.name,
  'mode': attachment.mode.name,
  'id': attachment.id,
  'content': attachment.content,
  'mimeType': attachment.mimeType,
  'sizeBytes': attachment.sizeBytes,
  if (attachment.bytes != null) 'bytes': base64Encode(attachment.bytes!),
};

Map<String, Object?> _hostBody(Host host) => {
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

Host _host(Map<String, dynamic> json) => Host(
  id: _string(json, 'id'),
  name: _string(json, 'name'),
  kind: HostKind.values.byName(_string(json, 'kind')),
  address: json['address'] as String?,
  port: _int(json, 'port'),
  username: json['username'] as String?,
  authType: SshAuthType.values.byName('${json['authType'] ?? 'key'}'),
  keyPath: json['keyPath'] as String?,
  hostKeyFingerprint: json['hostKeyFingerprint'] as String?,
  os: HostOs.values.byName('${json['os'] ?? 'posix'}'),
  systemLabel: json['systemLabel'] is String
      ? json['systemLabel'] as String
      : null,
  defaultWorkspace: json['defaultWorkspace'] as String?,
  shellOverride: json['shellOverride'] as String?,
  notes: json['notes'] as String?,
  connectTimeoutSeconds: json['connectTimeoutSeconds'] is num
      ? (json['connectTimeoutSeconds'] as num).toInt()
      : null,
  lastCheckAt: _date(json['lastCheckAt']),
  lastLatencyMs: json['lastLatencyMs'] is num
      ? (json['lastLatencyMs'] as num).toInt()
      : null,
  lastCheckError: json['lastCheckError'] as String?,
  revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
  createdAt:
      _date(json['createdAt']) ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  updatedAt:
      _date(json['updatedAt']) ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
);

AgentOverview _agentOverviewFrom(Map<String, dynamic> json) => AgentOverview(
  revision: _int(json, 'revision'),
  items: [
    for (final item in (json['items'] as List? ?? const []))
      if (item is Map) _agentOverviewItem(Map<String, dynamic>.from(item)),
  ],
);

AgentOverviewItem _agentOverviewItem(Map<String, dynamic> json) {
  final tool = json['activeTool'];
  return AgentOverviewItem(
    chatId: _string(json, 'chatId'),
    hostId: _string(json, 'hostId'),
    projectId: json['projectId'] as String?,
    title: '${json['title'] ?? ''}',
    model: json['model'] as String?,
    running: json['running'] == true,
    paused: json['paused'] == true,
    pauseRequested: json['pauseRequested'] == true,
    queue: [
      for (final prompt in (json['queue'] as List? ?? const []))
        if (prompt is Map)
          _agentOverviewQueueItem(Map<String, dynamic>.from(prompt)),
    ],
    pendingApprovals: _int(json, 'pendingApprovals'),
    pendingQuestions: _int(json, 'pendingQuestions'),
    pendingEditFileChanges: _int(json, 'pendingEditFileChanges'),
    activeTool: tool is Map
        ? _agentOverviewTool(Map<String, dynamic>.from(tool))
        : null,
    promptTokens: _nullableInt(json['promptTokens']),
    completionTokens: _nullableInt(json['completionTokens']),
    contextLength: _nullableInt(json['contextLength']),
    dailyCostUsd: json['dailyCostUsd'] is num
        ? (json['dailyCostUsd'] as num).toDouble()
        : null,
    dailyBudgetUsd: json['dailyBudgetUsd'] is num
        ? (json['dailyBudgetUsd'] as num).toDouble()
        : null,
    updatedAt: _time(json, 'updatedAt'),
  );
}

AgentOverviewQueueItem _agentOverviewQueueItem(Map<String, dynamic> json) {
  final kind = json['kind'];
  return AgentOverviewQueueItem(
    id: _string(json, 'id'),
    text: '${json['text'] ?? ''}',
    kind: kind is String
        ? QueuedPromptKind.values.asNameMap()[kind] ?? QueuedPromptKind.steer
        : QueuedPromptKind.steer,
    isEvent: json['isEvent'] == true,
  );
}

AgentOverviewTool _agentOverviewTool(Map<String, dynamic> json) {
  final status = json['status'];
  return AgentOverviewTool(
    runId: _string(json, 'runId'),
    name: _string(json, 'name'),
    status: status is String
        ? ToolRunStatus.values.asNameMap()[status] ?? ToolRunStatus.running
        : ToolRunStatus.running,
    command: json['command'] as String?,
    argsPreview: json['argsPreview'] as String?,
    startedAt: _time(json, 'startedAt'),
  );
}

int? _nullableInt(Object? value) => value is num ? value.toInt() : null;

AttentionSnapshot _attentionSnapshotFrom(Map<String, dynamic> json) =>
    AttentionSnapshot(
      revision: _int(json, 'revision'),
      items: [
        for (final item in (json['items'] as List? ?? const []))
          if (item is Map) _chatAttention(Map<String, dynamic>.from(item)),
      ],
      snoozed: (json['snoozed'] as List? ?? const [])
          .whereType<Map>()
          .map((item) => _chatSnooze(Map<String, dynamic>.from(item)))
          .whereType<ChatSnooze>()
          .toList(),
      pause: json['pause'] is Map
          ? _notificationPause(Map<String, dynamic>.from(json['pause'] as Map))
          : null,
      // Старый сервер не присылает `unreadTotal`: null означает «считай
      // сумму сам по снимку списка чатов», а не «непрочитанных нет».
      unreadTotal: json['unreadTotal'] is num
          ? (json['unreadTotal'] as num).toInt()
          : null,
    );

/// Пауза уведомлений из снимка входящих. Битое поле читается как отсутствие
/// паузы: лучше показать уведомление, чем молчать из-за неизвестного срока.
NotificationPause? _notificationPause(Map<String, dynamic> json) {
  final until = _date(json['until']);
  if (until == null) return null;
  final reason = json['reason'];
  return NotificationPause(
    until: until,
    reason: NotificationPauseReason.fromStorage(
      reason is String ? reason : null,
    ),
    revision: _int(json, 'revision'),
  );
}

/// Срок из снимка входящих.
///
/// Старый сервер поля не присылает — тогда напоминаний просто нет. Без срока
/// запись пропускается: скрыть чат «навсегда» из-за битого поля хуже, чем
/// показать его в обычном списке.
ChatSnooze? _chatSnooze(Map<String, dynamic> json) {
  final until = _date(json['until']);
  final chatId = _string(json, 'chatId');
  if (until == null || chatId.isEmpty) return null;
  return ChatSnooze(
    chatId: chatId,
    until: until,
    revision: _int(json, 'revision'),
  );
}

ChatAttention _chatAttention(Map<String, dynamic> json) => ChatAttention(
  chatId: _string(json, 'chatId'),
  hostId: _string(json, 'hostId'),
  projectId: json['projectId'] as String?,
  title: '${json['title'] ?? ''}',
  reasons: {
    for (final reason in (json['reasons'] as List? ?? const []))
      if (reason is String &&
          ChatAttentionReason.values.asNameMap().containsKey(reason))
        ChatAttentionReason.values.byName(reason),
  },
  approvals: [
    for (final item in (json['approvals'] as List? ?? const []))
      if (item is Map) _approval(Map<String, dynamic>.from(item)),
  ],
  questions: [
    for (final item in (json['questions'] as List? ?? const []))
      if (item is Map) _question(Map<String, dynamic>.from(item)),
  ],
  editFileChanges: [
    for (final item in (json['editFileChanges'] as List? ?? const []))
      if (item is Map) _editChangesRequest(Map<String, dynamic>.from(item)),
  ],
  unreadCount: _int(json, 'unreadCount'),
  lastReadSeq: _int(json, 'lastReadSeq'),
  lastMessageSeq: _int(json, 'lastMessageSeq'),
  running: json['running'] == true,
  turnAt: _date(json['turnAt']),
  updatedAt: _time(json, 'updatedAt'),
);

AttentionDigest _attentionDigestFrom(Map<String, dynamic> json) =>
    AttentionDigest(
      items: [
        for (final item in (json['items'] as List? ?? const []))
          if (item is Map)
            _attentionDigestItem(Map<String, dynamic>.from(item)),
      ],
    );

AttentionDigestItem _attentionDigestItem(Map<String, dynamic> json) =>
    AttentionDigestItem(
      chatId: _string(json, 'chatId'),
      hostId: _string(json, 'hostId'),
      projectId: json['projectId'] as String?,
      title: '${json['title'] ?? ''}',
      unreadMessages: _int(json, 'unreadMessages'),
      finishedTurns: _int(json, 'finishedTurns'),
      approvals: _int(json, 'approvals'),
      questions: _int(json, 'questions'),
      editFileChanges: _int(json, 'editFileChanges'),
      problems: _int(json, 'problems'),
    );

ApprovalRequest _approval(Map<String, dynamic> json) => ApprovalRequest(
  id: _string(json, 'id'),
  chatId: _string(json, 'chatId'),
  toolName: _string(json, 'toolName'),
  summary: _string(json, 'summary'),
  reason: _string(json, 'reason'),
  diff: json['diff'] as String?,
  turnId: json['turnId'] as String?,
  permissionKey: json['permissionKey'] as String?,
  grantable: json['grantable'] != false,
  risk: ApprovalRisk.parse(json['risk']),
  requiresTrustedDevice: json['requiresTrustedDevice'] == true,
  // Старый сервер присылает только требует ли карточка доверенного
  // представления, а нового поля не знает. Не смешиваем их: интерфейс
  // показывает разные подсказки, и менять политику на старом демоне негде.
  requiresApprovalPolicy: json['requiresApprovalPolicy'] == true,
  answerDraft: _interactionDraft(json['answerDraft']),
);

UserQuestion _question(Map<String, dynamic> json) => UserQuestion(
  id: _string(json, 'id'),
  chatId: _string(json, 'chatId'),
  text: _string(json, 'text'),
  answerDraft: _interactionDraft(json['answerDraft']),
);

/// Черновик из JSON карточки или SSE. Старый сервер поля не присылает:
/// карточка остаётся рабочей, просто без общего текста.
InteractionDraft _interactionDraft(Object? value) {
  if (value is! Map) return InteractionDraft.empty;
  final json = Map<String, dynamic>.from(value);
  return InteractionDraft(
    text: json['text'] is String ? json['text'] as String : '',
    revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    authorDeviceName: json['authorName'] is String
        ? json['authorName'] as String
        : '',
    authorClientId: json['authorClientId'] is String
        ? json['authorClientId'] as String
        : '',
    own: json['own'] == true,
    updatedAt: _date(json['updatedAt']),
  );
}

EditFileChangesRequest _editChangesRequest(Map<String, dynamic> json) =>
    EditFileChangesRequest(
      id: _string(json, 'id'),
      chatId: _string(json, 'chatId'),
      files: [
        for (final file in (json['files'] as List? ?? const []))
          EditFileChangesEntry(
            path: _string(Map<String, dynamic>.from(file as Map), 'path'),
            kind: TurnFileKind.values.byName(
              _string(Map<String, dynamic>.from(file), 'kind'),
            ),
          ),
      ],
      shellMayHaveChangedFiles: json['shellMayHaveChangedFiles'] == true,
      scheduledTasks: (json['scheduledTasks'] as num?)?.toInt() ?? 0,
    );

String _string(Map<String, dynamic> json, String key) => '${json[key] ?? ''}';

/// Разбирает список чатов, разрешённых окну загрузки.
///
/// Старый демон поля не присылает: пустой список означает «только чат окна»,
/// и экран не должен показывать несуществующий выбор.
List<CompanionUploadChat> _companionChats(Object? value) {
  if (value is! List) return const [];
  return [
    for (final item in value)
      if (item is Map)
        CompanionUploadChat.fromJson(Map<String, dynamic>.from(item)),
  ];
}

int _int(Map<String, dynamic> json, String key) {
  final value = json[key];
  return value is num ? value.toInt() : 0;
}

double? _double(Object? value) => value is num ? value.toDouble() : null;

Map<String, Object?> _draftBody(ChatDraft draft) => {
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

int _revision(Object? json) {
  if (json is Map && json['revision'] is num) {
    return (json['revision'] as num).toInt();
  }
  throw const AgentApiException(
    500,
    'bad_response',
    'revision is missing in draft response',
  );
}

Set<String> _ids(Map<String, dynamic> json) => {
  for (final id in (json['ids'] as List? ?? const []))
    if (id is String) id,
};

DateTime? _date(Object? value) => value is String && value.isNotEmpty
    ? DateTime.tryParse(value)?.toUtc()
    : null;

DateTime _time(Map<String, dynamic> json, String key) =>
    DateTime.parse(_string(json, key)).toUtc();

final class _RemotePluginSettings implements plugins.PluginSettings {
  _RemotePluginSettings(this._api, this._pluginId);

  final RemoteAgentApi _api;
  final String _pluginId;

  @override
  Future<Map<String, Object?>> read() async {
    final json = await _api._get('/plugins/$_pluginId/settings');
    return Map<String, Object?>.from(json);
  }

  @override
  Future<void> save(Map<String, Object?> value) async {
    await _api._send(
      'PUT',
      '/plugins/$_pluginId/settings',
      body: {'value': value},
    );
  }

  @override
  Future<bool> hasSecret(String name) async {
    final json = await _api._get(
      '/plugins/$_pluginId/secrets/${Uri.encodeComponent(name)}',
    );
    return json['exists'] == true;
  }

  @override
  Future<void> writeSecret(String name, String? value) async {
    await _api._send(
      'PUT',
      '/plugins/$_pluginId/secrets/${Uri.encodeComponent(name)}',
      body: {'value': value},
    );
  }
}

final class _RemoteChatStore
    implements
        ChatStore,
        DraftRefreshSource,
        DraftCrdtPersistence,
        DraftCollaborationPersistence {
  _RemoteChatStore(this._api);

  final RemoteAgentApi _api;

  @override
  Future<Chat?> chat(String id) => _api.chat(id);

  @override
  Future<Chat?> chatForDraft(String id) async {
    try {
      final json = await _api._get('/chats/$id');
      final map = Map<String, dynamic>.from(json['chat'] as Map);
      if (json['draftCrdt'] != null) {
        map['draftCrdt'] = json['draftCrdt'];
      }
      return _chat(map);
    } on AgentApiException catch (error) {
      if (error.status == 404) return null;
      rethrow;
    }
  }

  @override
  Future<List<ChatMessage>> messages(String id) => _api.messages(id);

  @override
  Future<List<ToolRun>> toolRunsForChat(String id) => _api.runs(id);

  @override
  Future<void> createChat(Chat chat) => _api.saveChat(chat);

  @override
  Future<void> saveChat(Chat chat) async {
    await _api.sendJson(
      'PATCH',
      '/chats/${chat.id}',
      body: {
        'title': chat.title,
        'model': chat.model,
        'reasoning': chat.reasoning.name,
        'policyMode': chat.policyMode.name,
        'workspace': chat.workspace,
      },
    );
  }

  @override
  Future<Chat> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
    int? expectedRevision,
  }) async {
    await _api.sendJson(
      'PATCH',
      '/chats/$chatId',
      body: {
        'title': ?title,
        'model': ?model,
        'reasoning': ?reasoning?.name,
        'policyMode': ?policyMode?.name,
        if (workspaceSpecified) 'workspace': workspace,
        if (workspaceSpecified) 'workspaceSpecified': true,
        'expectedRevision': ?expectedRevision,
      },
    );
    final chat = await _api.chat(chatId);
    if (chat == null) {
      throw const AgentApiException(
        404,
        'chat_not_found',
        'chat not found after update',
      );
    }
    return chat;
  }

  @override
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
    final json = await _api.sendJson(
      'PUT',
      '/chats/$chatId/read',
      body: {'seq': seq, 'expectedRevision': ?expectedRevision},
    );
    final map = Map<String, dynamic>.from(json as Map);
    final chat = _chat(map);
    // Список чатов перечитывается сразу: не полагаемся только на SSE, чтобы
    // счётчик не отставал при коротком обрыве соединения.
    _api
      .._trackChatState(chat.id, map)
      .._publishState('chats');
    return chat;
  }

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async {
    final json = await _api.sendJson(
      'PUT',
      '/chats/$chatId/draft',
      body: {..._draftBody(draft), 'revision': ?expectedRevision},
    );
    return _revision(json);
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async {
    final json = await _api.sendJson(
      'PUT',
      '/chats/$chatId/message-edits',
      body: {
        'edits': {
          for (final entry in edits.entries) entry.key: _draftBody(entry.value),
        },
        'revision': ?expectedRevision,
      },
    );
    return _revision(json);
  }

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async {
    final json = await _api._get('/chats/$chatId/draft/crdt');
    final state = DraftCrdtState.fromJson(json['state']);
    final draft = json['draft'];
    return DraftCrdtSnapshot(
      revision: _int(json, 'revision'),
      draftRevision: _int(json, 'draftRevision'),
      state: state,
      draft: draft is Map
          ? _draft(Map<String, dynamic>.from(draft))
          : ChatDraft(text: state.text),
    );
  }

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final raw = await _api.sendJson(
      'PUT',
      '/chats/$chatId/draft/crdt',
      body: {'state': state.toJson()},
    );
    final json = Map<String, dynamic>.from(raw as Map);
    return DraftCrdtMergeResult(
      revision: _int(json, 'revision'),
      draftRevision: _int(json, 'draftRevision'),
      state: DraftCrdtState.fromJson(json['state']),
      text: '${json['text'] ?? ''}',
      stateChanged: json['stateChanged'] == true,
      textChanged: json['textChanged'] == true,
      // Старый сервер поля не присылает. Тогда считаем состояние отклонённым:
      // клиент перенесёт на него правку целиком, а не потеряет её.
      accepted: json['accepted'] == true,
    );
  }

  @override
  String? get currentSessionId => _api._sessionId;

  @override
  Stream<DraftCrdtUpdate> get draftCrdtChanges => _api._draftCrdtChanges.stream;

  @override
  Stream<DraftPresenceUpdate> get draftPresenceChanges =>
      _api._draftPresenceChanges.stream;

  @override
  Stream<DraftPresenceLeft> get draftPresenceLeft =>
      _api._draftPresenceLeft.stream;

  @override
  Future<void> saveDraftPresence(
    String chatId, {
    required int offset,
    int? selectionEnd,
  }) async {
    await _api.sendJson(
      'PUT',
      '/chats/$chatId/draft/presence',
      body: {'offset': offset, 'selectionEnd': ?selectionEnd},
    );
  }

  @override
  Future<void> clearDraftPresence(String chatId) async {
    await _api.sendJson('DELETE', '/chats/$chatId/draft/presence');
  }

  @override
  Stream<String> watchDraftChanges() => _api._draftChanges.stream;
}

final class _RemoteSettings implements SettingsStore {
  _RemoteSettings(this._api);

  final RemoteAgentApi _api;

  @override
  Stream<String?> watch(String key) async* {
    try {
      yield await read(key);
    } on Object {
      // Сервер offline: отдаём null; следующее изменение настроек попробует снова.
      yield null;
    }
    yield* _api._settingsChanges.stream.map((_) => _value(key));
  }

  @override
  Future<String?> read(String key) async {
    await _api._loadGlobalSettings();
    return _value(key);
  }

  @override
  Future<ReasoningPreference> readReasoning(String key) async =>
      ReasoningPreference.parse(await read(key));

  /// Значение ключа из кэша. Журналу шагов и закреплениям важно только
  /// изменение, но ключи возвращаются в том же виде, что и локальное хранилище.
  String? _value(String key) {
    final settings = _api._globalSettings;
    if (settings == null) return null;
    return switch (key) {
      SettingsRepository.keyDefaultModel => settings['defaultModel'] as String?,
      SettingsRepository.keyDefaultReasoning =>
        settings['defaultReasoning'] as String?,
      SettingsRepository.keyMemoryReasoning =>
        settings['memoryReasoning'] as String?,
      SettingsRepository.keySubagentReasoning =>
        settings['subagentReasoning'] as String?,
      SettingsRepository.keyFallbackReasoning =>
        settings['fallbackReasoning'] as String?,
      SettingsRepository.keyDefaultPolicy =>
        settings['defaultPolicy'] as String?,
      SettingsRepository.keyPinnedModels =>
        settings['pinnedModels'] == null
            ? null
            : jsonEncode(settings['pinnedModels']),
      SettingsRepository.keyStepsGroup ||
      SettingsRepository.keyStepsExpandWhileActive ||
      SettingsRepository.keyStepsThoughts ||
      SettingsRepository.keyStepsTools => jsonEncode(settings['steps']),
      _ => null,
    };
  }

  @override
  Future<List<String>> readPinnedModels() async {
    await _api._loadGlobalSettings();
    return [
      for (final id
          in (_api._globalSettings?['pinnedModels'] as List? ?? const []))
        if (id is String) id,
    ];
  }

  @override
  Future<void> savePinnedModels(List<String> ids) async {
    await _api.sendJson('PUT', '/settings/pinned', body: {'pinnedModels': ids});
    _api._publishSettings({'pinnedModels': ids});
  }

  @override
  Future<StepsDisplay> readStepsDisplay() async {
    await _api._loadGlobalSettings();
    final raw = _api._globalSettings?['steps'];
    if (raw is! Map) return StepsDisplay.defaults;
    return _steps(Map<String, dynamic>.from(raw));
  }

  @override
  Future<ChatDailyUsage> readDailyUsage(String chatId) async {
    await _api._loadChatState(chatId);
    final raw = _api._usageByChat[chatId]?['usage'];
    if (raw is! Map) return const ChatDailyUsage();
    final map = Map<String, dynamic>.from(raw);
    return ChatDailyUsage(
      promptTokens: _int(map, 'promptTokens'),
      completionTokens: _int(map, 'completionTokens'),
      costUsd: _double(map['costUsd']) ?? 0,
      requests: _int(map, 'requests'),
    );
  }

  @override
  Future<double?> readDailyBudget(String chatId) async {
    await _api._loadChatState(chatId);
    return _double(_api._usageByChat[chatId]?['budget']);
  }

  @override
  Future<void> saveDailyBudget(String chatId, double? value) async {
    await _api.sendJson(
      'PUT',
      '/chats/$chatId/budget',
      body: {'budget': value},
    );
    _api._usageByChat[chatId] = {
      ...?_api._usageByChat[chatId],
      'budget': value,
    };
  }

  @override
  Future<ChatCompactionInfo?> readCompactionInfo(String chatId) async {
    await _api._loadChatState(chatId);
    final raw = _api._usageByChat[chatId]?['compaction'];
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    return ChatCompactionInfo(
      at: DateTime.parse('${map['at']}').toUtc(),
      reason: '${map['reason'] ?? 'threshold'}',
      cutoffSeq: _int(map, 'cutoffSeq'),
      summaryChars: _int(map, 'summaryChars'),
    );
  }

  @override
  Future<void> setTrusted(
    String hostId,
    String workspace, {
    required bool trusted,
  }) async {
    await _api.sendJson(
      'PUT',
      '/hosts/$hostId/trust',
      body: {'workspace': workspace, 'trusted': trusted},
    );
  }

  @override
  AppLimits cachedLimits() {
    final raw = _api._globalSettings?['limits'];
    if (raw is! Map) return const AppLimits();
    try {
      return AppLimits.fromJson(jsonEncode(Map<String, dynamic>.from(raw)));
    } on FormatException {
      return const AppLimits();
    }
  }

  @override
  List<String> cachedPinnedModels() => [
    for (final id
        in (_api._globalSettings?['pinnedModels'] as List? ?? const []))
      if (id is String) id,
  ];

  @override
  StepsDisplay cachedStepsDisplay() {
    final raw = _api._globalSettings?['steps'];
    return raw is Map
        ? _steps(Map<String, dynamic>.from(raw))
        : StepsDisplay.defaults;
  }

  @override
  @override
  ReasoningPreference cachedReasoning(String key) =>
      ReasoningPreference.parse(cached(key));

  @override
  String? cached(String key) => switch (key) {
    SettingsRepository.keyDefaultModel =>
      _api._globalSettings?['defaultModel'] as String?,
    SettingsRepository.keyDefaultReasoning =>
      _api._globalSettings?['defaultReasoning'] as String?,
    SettingsRepository.keyMemoryReasoning =>
      _api._globalSettings?['memoryReasoning'] as String?,
    SettingsRepository.keySubagentReasoning =>
      _api._globalSettings?['subagentReasoning'] as String?,
    SettingsRepository.keyFallbackReasoning =>
      _api._globalSettings?['fallbackReasoning'] as String?,
    SettingsRepository.keyDefaultPolicy =>
      _api._globalSettings?['defaultPolicy'] as String?,
    _ => null,
  };
}

/// WebSocket-поток диктовки для удалённого агента.
final class _RemoteSpeechStream implements SpeechStreamHandle {
  _RemoteSpeechStream(
    this._channel, {
    required String sessionId,
    Stream<String>? sessionChanges,
  }) {
    _subscription = _channel.stream.listen(
      _onMessage,
      onError: _onError,
      onDone: _onDone,
    );
    _sessionSub = sessionChanges?.listen(_onSessionChanged);
    _channel.sink.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': sessionId}),
    );
  }

  final WebSocketChannel _channel;
  final _events = StreamController<SpeechStreamEvent>.broadcast();
  final _ready = Completer<void>();
  late final StreamSubscription<Object?> _subscription;
  StreamSubscription<String>? _sessionSub;
  Completer<String>? _result;
  String? _wsSessionId;
  var _closed = false;

  /// Завершается после `ready` от сервера или ошибкой при отказе.
  Future<void> get ready => _ready.future;

  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  @override
  void addPcm16(Uint8List bytes) {
    if (!_closed && _ready.isCompleted) _channel.sink.add(bytes);
  }

  @override
  Future<String> finish() async {
    if (_closed) return '';
    final result = _result ??= Completer<String>();
    _channel.sink.add(jsonEncode({'type': 'stop'}));
    return result.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () => throw StateError('speech stream timed out'),
    );
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('speech stream cancelled'));
    }
    // finish() мог уже ждать результат: без завершения будущего он провисит
    // до двухминутного таймаута, хотя запись уже отменена.
    final result = _result;
    if (result != null && !result.isCompleted) {
      result.completeError(StateError('speech stream cancelled'));
    }
    await _sessionSub?.cancel();
    _sessionSub = null;
    await _subscription.cancel();
    await _channel.sink.close();
    await _events.close();
  }

  /// Сообщает серверу новый id сессии, не разрывая текущий поток.
  void _onSessionChanged(String sessionId) {
    if (_closed || sessionId.isEmpty) return;
    _channel.sink.add(jsonEncode({'type': 'session', 'sessionId': sessionId}));
  }

  void _onMessage(Object? message) {
    if (message is! String) return;
    final Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(message);
      if (raw is! Map) return;
      decoded = Map<String, dynamic>.from(raw);
    } on FormatException {
      return;
    }
    switch (decoded['type']) {
      case 'ready':
        final wsSessionId = decoded['wsSessionId'];
        if (wsSessionId is String) _wsSessionId = wsSessionId;
        if (!_ready.isCompleted) _ready.complete();
      case 'session-ok':
        final wsSessionId = decoded['wsSessionId'];
        if (wsSessionId is String) _wsSessionId = wsSessionId;
      case 'partial':
        if (!_events.isClosed) {
          _events.add(SpeechStreamEvent.partial('${decoded['text'] ?? ''}'));
        }
      case 'segment':
        if (!_events.isClosed) {
          _events.add(
            SpeechStreamEvent.segmentFinal('${decoded['text'] ?? ''}'),
          );
        }
      case 'final':
        final text = '${decoded['text'] ?? ''}';
        final result = _result;
        if (result != null && !result.isCompleted) result.complete(text);
        _close();
      case 'error':
        final code = '${decoded['code'] ?? 'recognition_failed'}';
        final message = '${decoded['message'] ?? 'recognition failed'}';
        final error = SpeechException(code, message);
        if (!_ready.isCompleted) _ready.completeError(error);
        final result = _result;
        if (result != null && !result.isCompleted) {
          result.completeError(error);
        }
        if (!_events.isClosed) {
          _events.add(SpeechStreamEvent.error(message));
        }
        _close();
    }
  }

  void _onError(Object error, StackTrace stack) {
    if (!_ready.isCompleted) _ready.completeError(error);
    final result = _result;
    if (result != null && !result.isCompleted) result.completeError(error);
    if (!_events.isClosed) {
      _events.add(SpeechStreamEvent.error('$error'));
    }
    _close();
  }

  void _onDone() {
    if (_closed) return;
    final code = _channel.closeCode;
    final reason = _channel.closeReason;
    final message = reason == null || reason.isEmpty
        ? 'speech stream closed'
        : reason;
    final streamId = _wsSessionId;
    final error = SpeechException(
      'stream_closed',
      [if (code == null) message else '$message ($code)', ?streamId].join(', '),
    );
    if (!_ready.isCompleted) _ready.completeError(error);
    final result = _result;
    if (result != null && !result.isCompleted) result.completeError(error);
    if (!_events.isClosed) {
      _events.add(SpeechStreamEvent.error(error.message));
    }
    _close();
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    unawaited(_sessionSub?.cancel());
    _sessionSub = null;
    unawaited(_events.close());
  }
}

final class _RemoteProjectStore implements ProjectStore {
  _RemoteProjectStore(this._api);

  final RemoteAgentApi _api;

  @override
  Future<Project?> forChat(String chatId) async {
    await _api._loadChatState(chatId);
    return _api._projectsByChat[chatId];
  }

  @override
  Future<Project?> byId(String id) => Future<Project?>.value();
}

final class _RemoteProjects implements ProjectsStore {
  _RemoteProjects(this._api);

  final RemoteAgentApi _api;

  @override
  Future<Chat> attach(Chat chat) => Future.value(chat);

  @override
  String? configuredWorkspace(Host host) => host.defaultWorkspace;

  @override
  Future<Chat> relocate(
    Chat chat, {
    String? hostId,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    if (hostId != null && hostId != chat.hostId) {
      // Смена хоста для удалённого профиля — это не PATCH метаданных, а
      // перенос рабочей папки. Старый демон такого маршрута не знает:
      // оставляем прежнее поведение, чтобы не показывать ложную ошибку.
      if (!_api.supportsHostHandoff) return chat;
      Future<Chat> send(int? revision) async {
        final result = await _api.handoffHost(
          chat.id,
          targetHostId: hostId,
          targetWorkspace: workspaceSpecified ? workspace : null,
          expectedRevision: revision,
        );
        return result.chat;
      }

      try {
        return await send(chat.revision);
      } on AgentApiException catch (error) {
        if (error.code != 'chat_conflict') rethrow;
        final fresh = await _api.chat(chat.id);
        if (fresh == null) rethrow;
        return send(fresh.revision);
      }
    }
    if (!workspaceSpecified) return chat;
    Future<Chat> send(int? revision) => _api.chatStore.updateChat(
      chat.id,
      workspace: workspace,
      workspaceSpecified: true,
      expectedRevision: revision,
    );
    try {
      return await send(chat.revision);
    } on AgentApiException catch (error) {
      if (error.code != 'chat_conflict') rethrow;
      final fresh = await _api.chat(chat.id);
      if (fresh == null) rethrow;
      return send(fresh.revision);
    }
  }

  @override
  Future<void> trustWorkspace(String projectId) => Future<void>.value();

  @override
  Future<Project?> find({
    required String hostId,
    required String workspace,
  }) async {
    final query = Uri(
      queryParameters: {'hostId': hostId, 'workspace': workspace},
    ).query;
    final json = await _api._get('/projects/lookup?$query');
    final project = json['project'];
    return project is Map ? _project(Map<String, dynamic>.from(project)) : null;
  }

  @override
  Future<List<WorkspaceEntry>> searchMentions(
    String projectId,
    String query,
  ) async {
    final suffix = Uri(queryParameters: {'q': query}).query;
    final json = await _api._get('/projects/$projectId/mentions?$suffix');
    return [
      for (final item in (json['entries'] as List? ?? const []))
        if (item is Map)
          WorkspaceEntry.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}

final class _RemoteModels implements ModelStore {
  _RemoteModels(this._api);

  final RemoteAgentApi _api;

  @override
  ModelCatalogState get state => _api._catalog ?? const ModelCatalogState();

  @override
  Stream<ModelCatalogState> watch() async* {
    try {
      if (_api._catalog == null) await _api._loadModels();
    } on Object {
      // Сервер offline: отдаём пустой каталог, обновление придёт после reconnect.
    }
    yield state;
    yield* _api._catalogChanges.stream;
  }

  @override
  Future<void> refresh() => _api.refreshModels();

  @override
  Future<void> remember(List<String> ids) async {
    await _api.sendJson('POST', '/models/remember', body: {'ids': ids});
  }

  @override
  ModelRuntimeState get runtime => _api._runtime ?? const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() async* {
    if (_api._runtime == null) await _api._loadRuntime();
    yield runtime;
    yield* _api._runtimeChanges.stream;
  }

  @override
  Future<void> refreshRuntime() async {
    await _api._loadRuntime();
  }

  @override
  Future<void> loadModel(String modelId) async {
    await _api.sendJson(
      'POST',
      '/models/runtime/load',
      body: {'model': modelId},
    );
  }

  @override
  Future<void> unloadModel(String modelId) async {
    await _api.sendJson(
      'POST',
      '/models/runtime/unload',
      body: {'model': modelId},
    );
  }
}

final class _RemoteHosts implements HostStore {
  _RemoteHosts(this._api);

  final RemoteAgentApi _api;

  @override
  Future<List<Host>> all() async {
    try {
      return await _api.hosts();
    } on Object {
      return const [];
    }
  }

  @override
  Stream<List<Host>> watchAll() => _api.watchHosts();
}

final class _RemoteExec implements ExecStore {
  _RemoteExec(this._api);

  final RemoteAgentApi _api;

  /// По одному терминалу на запуск: `CommandOutput` сравнивает объекты по
  /// идентичности и при новом экземпляре переподключался бы на каждой
  /// перерисовке.
  final _terminals = <String, _RemoteRunTerminal>{};

  @override
  bool get supportsRunControl => _api.supportsRunControl;

  @override
  ActiveExec? find(String runId) => null;

  @override
  Future<void> stop(ActiveExec exec, {required bool force}) =>
      Future<void>.value();

  @override
  HostTerminal? terminal(
    String chatId,
    String runId, {
    RunControlState? control,
  }) {
    if (!supportsRunControl || control == null || !control.terminal) {
      return null;
    }
    return _terminals.putIfAbsent(
        runId,
        () => _RemoteRunTerminal(_api, chatId: chatId, runId: runId),
      )
      ..chatId = chatId
      ..generation = control.generation;
  }

  @override
  Future<RunControlState> claimControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool request = false,
  }) => _api.claimRunControl(
    chatId,
    runId,
    expectedGeneration: expectedGeneration,
    request: request,
  );

  @override
  Future<RunControlState> releaseControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool handoffToRequester = false,
  }) => _api.releaseRunControl(
    chatId,
    runId,
    expectedGeneration: expectedGeneration,
    handoffToRequester: handoffToRequester,
  );

  /// Забывает терминал завершившегося запуска: поток уже закрыт сервером,
  /// а карта не должна расти вместе с историей чата.
  void forget(String runId) => _terminals.remove(runId);
}

/// Терминал запуска поверх HTTP-потока сервера.
///
/// Вывод приходит отдельным SSE-потоком, ввод и размер уходят обычными
/// запросами. Lease проверяет сервер: если этот экран не владелец, ввод
/// отклоняется с `409`, поэтому интерфейс заранее делает терминал read-only.
final class _RemoteRunTerminal implements HostTerminal {
  _RemoteRunTerminal(this._api, {required this.chatId, required this.runId});

  final RemoteAgentApi _api;
  String chatId;
  final String runId;

  /// Поколение lease из последнего снимка. `null` — управление ещё не
  /// загружено; сервер тогда принимает ввод без проверки поколения.
  int? generation;

  final _exit = Completer<int?>();

  /// Хвост очереди запросов в PTY: следующий встаёт за предыдущим.
  ///
  /// xterm отдаёт по чанку на каждое нажатие, а каждый запрос — отдельный
  /// HTTP-вызов, который `http` отправляет по своему соединению. Без очереди
  /// сервер применял бы их к PTY в произвольном порядке, и на сети с задержкой
  /// символы перемешивались бы.
  Future<void> _tail = Future<void>.value();

  /// Ввод, который ещё не ушёл в PTY. Соседние нажатия сливаются в один
  /// запрос: иначе каждая буква ждала бы полный round-trip предыдущей.
  final _input = BytesBuilder();

  /// Ввод уже стоит в очереди на отправку; новые байты ждут её.
  var _inputQueued = false;

  @override
  Stream<Uint8List> attach() => _open();

  @override
  Future<int?> get pid => Future<int?>.value();

  @override
  Future<int?> get exitCode => _exit.future;

  @override
  void write(Uint8List data) {
    if (data.isEmpty) return;
    _input.add(data);
    if (_inputQueued) return;
    _inputQueued = true;
    _enqueue(_flushInput);
  }

  @override
  void resize(int columns, int rows) {
    _enqueue(
      () => _send('resize', {
        'columns': columns,
        'rows': rows,
        if (generation != null) 'expectedGeneration': generation,
      }),
    );
  }

  /// Отправляет накопленный ввод одним запросом.
  ///
  /// Флаг снимается в начале, а не в конце: то, что пришло во время отправки,
  /// должно попасть в следующий запрос, а не потеряться.
  Future<void> _flushInput() async {
    _inputQueued = false;
    final bytes = _input.takeBytes();
    if (bytes.isEmpty) return;
    await _send('input', {
      'data': base64Encode(bytes),
      if (generation != null) 'expectedGeneration': generation,
    });
  }

  /// Ставит запрос в очередь за предыдущим. [_send] не бросает исключений,
  /// поэтому цепочка не обрывается на отказе владельца.
  void _enqueue(Future<void> Function() task) {
    _tail = _runAfter(_tail, task);
  }

  /// Ждёт [previous] и выполняет [task]: запросы уходят строго по очереди.
  static Future<void> _runAfter(
    Future<void> previous,
    Future<void> Function() task,
  ) async {
    await previous;
    await task();
  }

  Future<void> _send(String action, Map<String, Object?> body) async {
    try {
      await _api.sendJson(
        'POST',
        '/chats/$chatId/runs/$runId/terminal/$action',
        body: body,
      );
    } on Object catch (error) {
      // Гонка с передачей управления не должна ронять поток UI. Следующий
      // снимок lease покажет, почему ввод больше не принимается.
      AppLog.root.fine('terminal $action rejected for $runId', error);
    }
  }

  Stream<Uint8List> _open() async* {
    http.StreamedResponse response;
    try {
      response = await _api.openTerminalStream(chatId, runId);
    } on Object catch (error) {
      if (!_exit.isCompleted) _exit.complete(null);
      AppLog.root.fine('cannot open terminal stream for $runId', error);
      return;
    }
    String? event;
    final data = StringBuffer();
    try {
      final lines = response.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final line in lines) {
        if (line.isEmpty) {
          if (event == 'terminalOutput') {
            final bytes = _decodeOutput(data.toString());
            if (bytes != null) yield bytes;
          } else if (event == 'terminalClosed') {
            final json = _decodeJson(data.toString());
            final code = json?['exitCode'];
            if (!_exit.isCompleted) {
              _exit.complete(
                code is num && code.isFinite ? code.toInt() : null,
              );
            }
            return;
          }
          event = null;
          data.clear();
          continue;
        }
        if (line.startsWith(':')) continue;
        if (line.startsWith('event:')) {
          event = line.replaceFirst('event:', '').trim();
        } else if (line.startsWith('data:')) {
          data.writeln(line.replaceFirst('data:', '').trimLeft());
        }
      }
    } finally {
      if (!_exit.isCompleted) _exit.complete(null);
    }
  }

  Uint8List? _decodeOutput(String raw) {
    final json = _decodeJson(raw);
    final encoded = json?['data'];
    if (encoded is! String) return null;
    try {
      return base64Decode(encoded);
    } on FormatException {
      return null;
    }
  }

  Map<String, dynamic>? _decodeJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }
}

final class _RemoteInteractions implements InteractionsStore {
  _RemoteInteractions(this._api);

  final RemoteAgentApi _api;

  @override
  Stream<ApprovalRequest> get approvalRequests => _api.approvals;

  @override
  Stream<UserQuestion> get questions => _api.questions;

  @override
  Stream<EditFileChangesRequest> get editFileChangesRequests =>
      _api.editChanges;

  @override
  Stream<InteractionResolution> get resolutions => _api.resolutions;

  @override
  Stream<InteractionDraftChange> get interactionDrafts =>
      _api.interactionDrafts;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) => _api.saveQuestionDraft(
    questionId,
    text,
    expectedRevision: expectedRevision,
  );

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) => _api.saveApprovalDraft(
    requestId,
    text,
    expectedRevision: expectedRevision,
  );

  @override
  List<ApprovalRequest> pendingApprovals(String chatId) =>
      _api.pendingApprovalsSync(chatId);

  @override
  List<UserQuestion> pendingQuestions(String chatId) =>
      _api.pendingQuestionsSync(chatId);

  @override
  List<EditFileChangesRequest> pendingEditFileChanges(String chatId) =>
      _api.pendingEditFileChangesSync(chatId);

  @override
  Future<void> refresh(String chatId) => _api._syncCardsFromServer(chatId);

  @override
  Future<void> resolveApproval(String requestId, ApprovalDecision decision) =>
      _api.resolveApproval(requestId, decision.action);

  @override
  void answer(String questionId, String? text) {
    unawaited(_api.answerQuestion(questionId, text));
  }

  @override
  void resolveEditFileChanges(String requestId, EditFileChangesChoice choice) {
    unawaited(_api.resolveEditFileChanges(requestId, choice));
  }
}

final class _RemoteChatSession implements ChatSessionApi {
  _RemoteChatSession(this._api, this._chatId);

  final RemoteAgentApi _api;
  final String _chatId;

  @override
  bool get isRunning => _api.runningChatIds.contains(_chatId);

  @override
  List<QueuedPrompt> get queue => _api._queues[_chatId] ?? const [];

  @override
  int get queueRevision => _api._queueRevisions[_chatId] ?? 0;

  @override
  TurnSnapshot get turnSnapshot =>
      _api._turnSnapshots[_chatId] ?? const TurnSnapshot();

  @override
  Stream<AgentEvent> get events => _api._chatEvents(_chatId);

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) => _api.send(
    _chatId,
    text,
    sendNow: sendNow,
    kind: kind,
    attachments: attachments,
    mentions: mentions,
    clientMessageId: clientMessageId,
  );

  @override
  Future<void> stop({String? reason}) => _api.stop(_chatId, reason: reason);

  @override
  Future<void> pause({ActionOrigin? origin}) => _api.pause(_chatId);

  @override
  Future<void> continueAfterStepLimit() async {
    await _api.sendJson('PUT', '/chats/$_chatId/turn');
    await _api._trySyncSession(_chatId);
  }

  @override
  Future<void> dismissRecovery() async {
    await _api.sendJson('DELETE', '/chats/$_chatId/turn/recovery');
    await _api._trySyncSession(_chatId);
  }

  @override
  Future<bool> regenerateLast() async {
    final json = await _api.sendJson('POST', '/chats/$_chatId/regenerations');
    return json is Map && json['accepted'] == true;
  }

  @override
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    var revision = expectedRevision;
    // Две попытки: конфликт означает лишь, что очередь изменилась в другом
    // окне. Действие адресует элемент по id, поэтому повтор на свежей ревизии
    // применяется к тому же промпту, а не к соседнему по позиции.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        await _api.sendJson(
          'PATCH',
          '/chats/$_chatId/queue/${Uri.encodeComponent(itemId)}',
          body: {'position': 0, 'expectedRevision': revision},
        );
        // Без SSE экран не узнает о перестановке: обновляем снимок сразу,
        // чтобы следующее действие не отправилось со старой ревизией.
        await _api._trySyncSession(_chatId);
        return true;
      } on AgentApiException catch (error) {
        if (error.code != 'queue_conflict') rethrow;
        await _api._trySyncSession(_chatId);
        final fresh = _api._queueRevisions[_chatId] ?? revision;
        // Ревизия не сдвинулась — элемента уже нет, повтор не поможет.
        if (fresh == revision) return false;
        revision = fresh;
      }
    }
    return false;
  }

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) async {
    var revision = expectedRevision;
    // Как и promote: одна повторная попытка по тому же id после конфликта.
    for (var attempt = 0; attempt < 2; attempt++) {
      final items = _api._queues[_chatId];
      final index = items?.indexWhere((item) => item.id == itemId) ?? -1;
      if (items == null || index < 0) return null;
      final item = items[index];
      try {
        // Правка возвращает текст в поле ввода: сервер не должен записывать
        // её в журнал undo как удаление.
        final undoParam = undoable ? '' : '&undoable=false';
        await _api.sendJson(
          'DELETE',
          '/chats/$_chatId/queue/${Uri.encodeComponent(itemId)}'
              '?expectedRevision=$revision$undoParam',
        );
        await _api._trySyncSession(_chatId);
        if (undoable) unawaited(_api._refreshUndoQuietly());
        return item;
      } on AgentApiException catch (error) {
        if (error.code != 'queue_conflict') rethrow;
        await _api._trySyncSession(_chatId);
        final fresh = _api._queueRevisions[_chatId] ?? revision;
        if (fresh == revision) return null;
        revision = fresh;
      }
    }
    return null;
  }

  @override
  Future<bool> editUserMessage(
    String messageId,
    String newText, {
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
  }) async {
    final json = await _api.sendJson(
      'PATCH',
      '/chats/$_chatId/messages/$messageId',
      body: {
        'text': newText,
        if (attachments != null)
          'attachments': [
            for (final attachment in attachments) _attachmentBody(attachment),
          ],
        if (mentions != null)
          'mentions': [for (final mention in mentions) mention.toJson()],
      },
    );
    return json is Map && json['accepted'] == true;
  }

  @override
  Future<void> deleteAfter(String messageId) async {
    await _api.sendJson(
      'DELETE',
      '/chats/$_chatId/messages/$messageId/following',
    );
  }

  @override
  Future<void> restoreUnanswered() => _api.openChat(_chatId);

  @override
  Future<void> compactNow({bool force = false}) async {
    await _api.sendJson(
      'POST',
      '/chats/$_chatId/compactions',
      body: {'force': force},
    );
  }
}

/// Файлы локальных моделей через HTTP API демона.
final class _RemoteLocalModels implements LocalModelsSource {
  _RemoteLocalModels(this._api);

  final RemoteAgentApi _api;

  @override
  LocalModelsState get state => _api._localModels ?? const LocalModelsState();

  @override
  Stream<LocalModelsState> watch() => Stream.multi((controller) {
    // Подписка на изменения ставится сразу, до сетевого снимка: иначе
    // прогресс скачивания, пришедший между GET и подпиской, теряется.
    controller.add(state);
    final sub = _api._localModelsChanges.stream.listen(
      controller.add,
      onError: controller.addError,
      onDone: controller.close,
    );
    controller.onCancel = sub.cancel;
    unawaited(_api._loadLocalModels());
  });

  @override
  Future<void> refresh() => _api._loadLocalModels();

  /// Совместимый алиас: на клиенте завершение приходит через SSE.
  Future<String> install(String source, {String? name, String? sha256}) =>
      startInstall(source, name: name, sha256: sha256);

  @override
  Future<String> startInstall(
    String source, {
    String? name,
    String? sha256,
  }) async {
    final json = await _api._send(
      'POST',
      '/models/files/install',
      body: {'source': source, 'name': name, 'sha256': sha256},
    );
    await _api._loadLocalModels();
    return json is Map ? '${json['id'] ?? ''}' : '';
  }

  @override
  Future<void> cancelInstall(String id) async {
    await _api._send('POST', '/models/files/cancel', body: {'id': id});
  }

  @override
  Future<String> importPath(String path, {String? name}) async {
    final json = await _api._send(
      'POST',
      '/models/files/import',
      body: {'path': path, 'name': name},
    );
    await _api._loadLocalModels();
    return json is Map ? '${json['id'] ?? ''}' : '';
  }

  @override
  Future<void> delete(String id) async {
    await _api._send('DELETE', '/models/files/$id');
    await _api._loadLocalModels();
  }

  @override
  Future<void> updateSettings(String id, LocalModelSettings settings) async {
    await _api._send(
      'PATCH',
      '/models/files/$id',
      body: {'settings': settings.toJson()},
    );
    await _api._loadLocalModels();
  }

  @override
  Future<void> clearCache() async {
    await _api._send('POST', '/models/files/clear');
    await _api._loadLocalModels();
  }

  @override
  Future<void> saveAutoUnload(int minutes) async {
    await _api._send(
      'PUT',
      '/models/files/auto-unload',
      body: {'minutes': minutes},
    );
    await _api._loadLocalModels();
  }
}
