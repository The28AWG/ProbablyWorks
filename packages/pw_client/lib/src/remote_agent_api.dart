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
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/chat_snooze.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';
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

part 'remote/remote_speech.dart';
part 'remote/remote_projects.dart';
part 'remote/remote_models.dart';
part 'remote/remote_hosts.dart';
part 'remote/remote_exec.dart';
part 'remote/remote_client.dart';
part 'remote/remote_attention.dart';
part 'remote/remote_settings.dart';
part 'remote/remote_chat.dart';

/// [AgentApi] поверх HTTP/SSE.
///
/// Используется для удалённых профилей. Локальный профиль работает через
/// `LocalAgentApi` без транспорта.
class RemoteAgentCore {
  RemoteAgentCore({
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

  /// Заголовки с информацией о клиенте: приложение, версия, сборка, платформа.
  final Map<String, String> clientHeaders;

  /// Текущий манифест возможностей устройства.
  ///
  /// `null` — старый клиент без манифеста: сервер сохраняет для него полный
  /// diff и все действия. Новый клиент объявляет поверхности, которые реально
  /// показывает, чтобы не получать лишнее. Манифест меняется вызовом
  /// [updateCapabilities], а не только новым рукопожатием.
  DeviceCapabilities? _capabilities;

  /// Режим представления, который уходит в рукопожатии.
  ///
  /// `monitor` — доска состояния: сервер не считает её присутствием, не
  /// направляет на неё push и отклоняет изменения общих данных. Обычный
  /// профиль и рабочие окна остаются `interactive`.
  final ClientSessionMode mode;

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

  Set<String> get runningChatIds => Set.unmodifiable(_running);

  Set<String> get waitingChatIds => Set.unmodifiable(_waiting);

  /// Ответ `GET /agent/overview` мог прийти после SSE-события: без проверки
  /// ревизии старый HTTP-ответ вернул бы уже снятый ход.
  void _applyAgentOverview(AgentOverview snapshot) {
    if (snapshot.revision < _agentOverview.revision) return;
    _agentOverview = snapshot;
    if (!_agentOverviewChanges.isClosed) {
      _agentOverviewChanges.add(snapshot);
    }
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

  late final ChatStore chatStore;

  late final SettingsStore settings;

  late final ProjectStore projectStore;

  late final ProjectsStore projects;

  late final ModelStore models;

  late final LocalModelsSource localModels;

  late final HostStore hostStore;

  late final _RemoteExec _remoteExec;

  late final ExecStore registry = _remoteExec;

  late final InteractionsStore broker;

  Future<AppLimits> limits() async => const AppLimits();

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
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  AgentSettingsSnapshot? _snapshot;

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

  Future<void> delete(McpServerConfig server) async {
    await _send('DELETE', '/mcp/servers/${server.id}');
  }

  Future<void> saveProject(Project project, {int? expectedRevision}) async {
    await _send(
      'PUT',
      '/projects/${project.id}',
      body: {..._projectBody(project), 'expectedRevision': ?expectedRevision},
    );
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

  /// Это доска состояния.
  bool get isMonitor => mode == ClientSessionMode.monitor;

  /// Секрет продолжения сессии лежит рядом с id, но под отдельным ключом.
  String get _resumeSecretKey => '$sessionKey.resume';

  /// Ключ секрета сопряжённого устройства.
  String get _deviceCredentialKey =>
      '${deviceCredentialSessionKey ?? sessionKey}.deviceCredential';

  /// Ключ ревизии манифеста. Общий для монитора и рабочей области профиля.
  String get _capabilitiesRevisionKey =>
      '${deviceCredentialSessionKey ?? sessionKey}.capabilitiesRevision';

  /// Есть ли чем продолжить поток после обрыва.
  bool get _canReplayAfterBreak =>
      _supportsSseReplay && _instanceId != null && _lastEventSeq != null;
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

/// Порог сложности из ответа сервера.
///
/// Старый сервер ключ не присылает: значение по умолчанию сохраняет прежнее
/// поведение. Число вне диапазона ограничивается, как и в локальных настройках.
int _autoModelThreshold(Object? raw) {
  final value = raw is num ? raw.toInt() : int.tryParse('${raw ?? ''}');
  return (value ?? SettingsRepository.autoModelDefaultThreshold)
      .clamp(
        SettingsRepository.autoModelMinThreshold,
        SettingsRepository.autoModelMaxThreshold,
      )
      .toInt();
}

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
    autoModelSelection: json['autoModelSelection'] == true,
    autoModelCheap: '${json['autoModelCheap'] ?? ''}',
    autoModelStrong: '${json['autoModelStrong'] ?? ''}',
    autoModelThreshold: _autoModelThreshold(json['autoModelThreshold']),
    autoModelDecide: '${json['autoModelDecide'] ?? ''}',
    autoModelDecideMode: AutoModelDecideMode.parse(
      json['autoModelDecideMode'] as String?,
    ),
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
  supportsChat: json['supportsChat'] != false,
  supportsDecisions: json['supportsDecisions'] == true,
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
    push: RemoteClientMethods._devicePushRegistration(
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

class RemoteAgentApi extends RemoteAgentCore
    with
        RemoteSpeechMethods,
        RemoteClientMethods,
        RemoteAttentionMethods,
        RemoteSettingsMethods,
        RemoteChatMethods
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
  /// Фасад удалённого API. Доменные операции живут в примесях, состояние — в ядре.
  RemoteAgentApi({
    required super.baseUri,
    required super.token,
    super.client,
    super.clientHeaders,
    super.capabilities,
    super.mode,
    super.timeout,
    super.reconnectBaseDelay,
    super.reconnectMaxDelay,
    super.reconnectJitter,
    super.sessionStore,
    super.sessionChannel,
    super.deviceCredentials,
    super.localBootstrapToken,
    super.sessionKey,
    super.deviceCredentialSessionKey,
  }) {
    chatStore = _RemoteChatStore(this);
    settings = _RemoteSettings(this);
    projectStore = _RemoteProjectStore(this);
    projects = _RemoteProjects(this);
    models = _RemoteModels(this);
    localModels = _RemoteLocalModels(this);
    hostStore = _RemoteHosts(this);
    _remoteExec = _RemoteExec(this);
    broker = _RemoteInteractions(this);
  }

  @override
  ChatSessionApi session(String chatId) => _RemoteChatSession(this, chatId);
}
