// Контракт и harness живут в отдельной библиотеке: их используют несколько
// тестов, поэтому публичные типы здесь намеренны.
// ignore_for_file: avoid-top-level-members-in-tests

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:plugin_api/plugin_api.dart' as plugins;
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/mcp/mcp_types.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/domain/mcp_server.dart';
import 'package:pw_agent/providers/ai/llm_provider_meta.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';
import 'package:pw_server/pw_server.dart';

/// Одно окно в двухклиентном тесте.
final class SyncSession {
  const SyncSession({
    required this.id,
    required this.secret,
    required this.clientId,
    required this.instanceId,
  });

  final String id;
  final String secret;
  final String clientId;
  final String instanceId;

  String get fingerprint => ApiAccessLog.fingerprint(id);
}

/// Сообщение SSE с разобранным конвертом.
final class SseMessage {
  const SseMessage({required this.event, required this.data, required this.id});

  final String event;
  final Map<String, dynamic> data;
  final String? id;
}

/// Читатель SSE-потока с ожиданием конкретного события.
final class SseReader {
  SseReader(this.response, this._lines, {this.instanceId});

  final HttpClientResponse response;
  final StreamIterator<String> _lines;
  final String? instanceId;

  /// События, уже прочитанные из потока, но ещё не запрошенные тестом.
  final _pending = <SseMessage>[];

  /// Ждёт событие [name] и возвращает его. Служебные комментарии и чужие
  /// события пропускаются.
  Future<SseMessage> next(String name) async {
    for (var i = 0; i < _pending.length; i++) {
      if (_pending[i].event == name) return _pending.removeAt(i);
    }
    String? current;
    String? id;
    while (await _lines.moveNext()) {
      final line = _lines.current;
      if (line.startsWith('event:')) {
        current = line.replaceFirst('event:', '').trim();
      } else if (line.startsWith('id:')) {
        id = line.replaceFirst('id:', '').trim();
      } else if (line.startsWith('data:') && current != null) {
        final data = Map<String, dynamic>.from(
          jsonDecode(line.replaceFirst('data:', '').trim()) as Map,
        );
        final message = SseMessage(event: current, data: data, id: id);
        if (current == name) return message;
        _pending.add(message);
        current = null;
        id = null;
      }
    }
    throw StateError('SSE closed before event $name');
  }

  /// Следующее событие любого имени.
  Future<SseMessage> nextAny() async {
    if (_pending.isNotEmpty) return _pending.removeAt(0);
    String? current;
    String? id;
    while (await _lines.moveNext()) {
      final line = _lines.current;
      if (line.startsWith('event:')) {
        current = line.replaceFirst('event:', '').trim();
      } else if (line.startsWith('id:')) {
        id = line.replaceFirst('id:', '').trim();
      } else if (line.startsWith('data:') && current != null) {
        final data = Map<String, dynamic>.from(
          jsonDecode(line.replaceFirst('data:', '').trim()) as Map,
        );
        return SseMessage(event: current, data: data, id: id);
      }
    }
    throw StateError('SSE closed before the next event');
  }

  Future<void> close() async {
    await _lines.cancel();
  }
}

/// Двухклиентный harness с фейковым SSE, часами и доменным bus.
///
/// Он открывает настоящий `ApiServer` на loopback, но агент и все необязательные
/// сервисы — фейки. Поэтому тест проверяет именно контракт сервера: маршрут
/// вызвал сервис, сервис опубликовал ресурс, второе окно получило событие.
final class SyncHarness {
  SyncHarness({DateTime? now, this.requireSession = true})
    : now = now ?? DateTime.utc(2026, 11, 30, 12) {
    _backend = _ContractBackend(this);
    _chatApi = _ContractChatApi(this);
    _hosts = _ContractHostsApi(this);
    _projects = _ContractProjectsApi(this);
    _data = _ContractDataApi(this);
    _mcp = _ContractMcpApi(this);
    _plugins = _ContractPluginsApi(this);
    _push = _ContractPushApi(this);
    _settings = _ContractSettingsApi(this);
    sessions = ClientSessionRegistry(
      ttl: const Duration(seconds: 60),
      sweepInterval: const Duration(hours: 1),
      now: () => this.now,
    );
    server = ApiServer(
      _backend,
      token,
      port: 0,
      requireSession: requireSession,
      chat: _chatApi,
      hosts: _hosts,
      projects: _projects,
      dataApi: _data,
      mcpApi: _mcp,
      pluginApi: _plugins,
      pushApi: _push,
      settingsApi: _settings,
      clientSessions: sessions,
      domainChanges: changes,
    );
  }

  static const token = 'sync-contract-token';

  DateTime now;
  final bool requireSession;
  final changes = DomainChangeBus();
  late final _ContractBackend _backend;
  late final _ContractChatApi _chatApi;
  late final _ContractHostsApi _hosts;
  late final _ContractProjectsApi _projects;
  late final _ContractDataApi _data;
  late final _ContractMcpApi _mcp;
  late final _ContractPluginsApi _plugins;
  late final _ContractPushApi _push;
  late final _ContractSettingsApi _settings;
  late final ClientSessionRegistry sessions;
  late final ApiServer server;
  HttpClient? _client;
  var _started = false;
  late String base;

  /// Клиент текущего запуска. Отдельный геттер нужен, чтобы `dispose` после
  /// неудачного `start` не падал на поздней инициализации и не скрывал
  /// исходную ошибку.
  HttpClient get _http =>
      _client ?? (throw StateError('SyncHarness is not started'));

  /// Что именно отправило окно: чат, текст и `clientMessageId`.
  List<(String, String, String?)> get sent => _backend.sent;

  /// Чаты, которые окно отложило.
  List<(String, DateTime)> get snoozed => _backend.snoozed;

  /// Последний принятый курсор прочтения.
  int get lastReadSeq => _backend.lastReadSeq;

  /// Публикует доменное событие агента так, как это сделал бы живой сервис.
  void emit(Object event) => _backend.emit(event);

  Future<void> start() async {
    final port = await server.start();
    _started = true;
    base = 'http://127.0.0.1:$port';
    _client = HttpClient();
  }

  Future<void> dispose() async {
    _client?.close(force: true);
    if (_started) await server.stop();
    await changes.close();
    await _backend.dispose();
  }

  /// Открывает окно и возвращает его сессию.
  Future<SyncSession> handshake({
    required String clientId,
    String platform = 'linux',
    String? mode,
    Map<String, Object?> capabilities = const {
      'diffView': true,
      'terminal': true,
      'approvalActions': true,
      'handoff': true,
      'workspace': true,
      'follow': true,
    },
  }) async {
    final (status, body) = await request(
      null,
      'POST',
      '/api/v1/client/handshake',
      headers: {
        'x-client-id': clientId,
        'x-client-app': 'ProbablyWorks',
        'x-client-package': 'probably_works',
        'x-client-version': '1.0.0',
        'x-client-build': '1',
        'x-client-platform': platform,
      },
      body: {
        'protocol': ApiServer.clientProtocol,
        'mode': ?mode,
        'capabilities': capabilities,
      },
    );
    if (status != HttpStatus.ok) {
      throw StateError('handshake failed: $status $body');
    }
    final json = jsonDecode(body) as Map;
    return SyncSession(
      id: json['sessionId'] as String,
      secret: json['resumeSecret'] as String,
      clientId: clientId,
      instanceId: json['instanceId'] as String,
    );
  }

  /// Выполняет HTTP-запрос от имени окна.
  Future<(int, String)> request(
    SyncSession? session,
    String method,
    String path, {
    Map<String, String> headers = const {},
    Object? body,
  }) async {
    final request = await _http.openUrl(method, Uri.parse('$base$path'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (session != null) {
      request.headers.set('x-client-session', session.id);
    }
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    return (response.statusCode, await utf8.decoder.bind(response).join());
  }

  /// Открывает SSE для окна. Первый служебный комментарий уже прочитан.
  Future<SseReader> openSse(
    SyncSession session, {
    String? chatId,
    String? lastEventId,
  }) async {
    final uri = Uri.parse(
      '$base/api/v1/events${chatId == null ? '' : '?chatId=$chatId'}',
    );
    final request = await _http.getUrl(uri);
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    request.headers.set('x-client-session', session.id);
    if (lastEventId != null) {
      request.headers.set('last-event-id', lastEventId);
    }
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    if (!await lines.moveNext()) {
      throw StateError('SSE closed before the first event');
    }
    return SseReader(response, lines, instanceId: session.instanceId);
  }

  /// Ждёт `stateAreaChanged` нужной области.
  Future<SseMessage> expectArea(
    SseReader reader,
    SharedResource resource,
  ) async {
    while (true) {
      final message = await reader.nextAny();
      if (message.event == 'stateAreaChanged' &&
          message.data['area'] == resource.area) {
        return message;
      }
    }
  }

  /// Публикует ресурс так, как это сделал бы доменный сервис.
  void publish(SharedResource resource) => changes.publish(resource);
}

/// Фейковый агент: только то, что нужно контрактным сценариям.
final class _ContractBackend
    implements
        AgentApi,
        InteractionEventsApi,
        ApprovalLookupApi,
        InteractionLookupApi,
        AttentionApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        UndoApi {
  _ContractBackend(this.harness);

  final SyncHarness harness;
  final _events = StreamController<AgentEvent>.broadcast();
  final _approvals = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editChanges = StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _drafts = StreamController<InteractionDraftChange>.broadcast();
  final _attention = StreamController<AttentionSnapshot>.broadcast();
  final _attentionDue = StreamController<String>.broadcast();
  final _pauseDigest = StreamController<AttentionDigest>.broadcast();
  final _undoChanges = StreamController<List<ActionUndo>>.broadcast();

  final _chat = Chat(
    id: 'c1',
    hostId: 'local',
    title: 'Contract chat',
    createdAt: DateTime.utc(2026, 11, 30),
    updatedAt: DateTime.utc(2026, 11, 30),
    lastMessageSeq: 3,
  );

  final approval = const ApprovalRequest(
    id: 'a1',
    chatId: 'c1',
    toolName: 'write_file',
    summary: 'write file',
    reason: 'ask',
  );
  final question = const UserQuestion(
    id: 'q1',
    chatId: 'c1',
    text: 'Continue?',
  );
  final editRequest = const EditFileChangesRequest(
    id: 'e1',
    chatId: 'c1',
    files: [],
    shellMayHaveChangedFiles: false,
  );

  final sent = <(String, String, String?)>[];
  final decisions = <(String, ApprovalAction)>[];
  final answers = <(String, String?)>[];
  final editChoices = <(String, EditFileChangesChoice)>[];
  final dismissed = <String>[];
  final snoozed = <(String, DateTime)>[];
  final unsnoozed = <String>[];
  final pauses = <(DateTime, NotificationPauseReason)>[];
  var resumed = 0;
  var lastReadSeq = 0;
  var readRevision = 0;

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream.empty();

  @override
  Future<bool> checkConnection() async => true;

  @override
  Stream<AgentEvent> get events => _events.stream;

  @override
  Stream<ApprovalRequest> get approvals => _approvals.stream;

  @override
  Stream<UserQuestion> get questions => _questions.stream;

  @override
  Stream<EditFileChangesRequest> get editChanges => _editChanges.stream;

  @override
  Stream<InteractionResolution> get resolutions => _resolutions.stream;

  @override
  Stream<InteractionDraftChange> get interactionDrafts => _drafts.stream;

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {'c1'};

  /// Отправляет событие в поток так, как это сделал бы живой агент.
  void emit(Object event) {
    switch (event) {
      case AgentEvent value:
        _events.add(value);
      case ApprovalRequest value:
        _approvals.add(value);
      case UserQuestion value:
        _questions.add(value);
      case EditFileChangesRequest value:
        _editChanges.add(value);
      case InteractionResolution value:
        _resolutions.add(value);
      case InteractionDraftChange value:
        _drafts.add(value);
      default:
        throw ArgumentError.value(event, 'event', 'unsupported event');
    }
  }

  @override
  Future<List<Host>> hosts() async => const [];

  @override
  Future<List<Chat>> chats() async => [_chat];

  @override
  Stream<List<Chat>> watchChats() => Stream.value([_chat]);

  @override
  Stream<List<Host>> watchHosts() => const Stream.empty();

  @override
  Future<Chat?> chat(String id) async => id == 'c1' ? _chat : null;

  @override
  Future<Chat> createChat(String hostId) async {
    harness.changes.publish(SharedResource.chats);
    return _chat;
  }

  @override
  Future<void> saveChat(Chat chat) async {
    harness.changes.publish(SharedResource.chats);
  }

  @override
  Future<void> renameChat(String chatId, String title) async {
    harness.changes.publish(SharedResource.chats);
  }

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
    harness.changes.publish(SharedResource.chats);
  }

  @override
  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != readRevision) {
      throw const AgentApiException(409, 'read_conflict', 'read changed');
    }
    lastReadSeq = seq;
    readRevision++;
    return _chat.copyWith(
      lastReadSeq: lastReadSeq,
      lastMessageSeq: 3,
      unreadCount: 0,
      readRevision: readRevision,
    );
  }

  @override
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  }) async {
    harness.changes.publish(SharedResource.chats);
    return _chat;
  }

  @override
  Future<int> pendingScheduledTasks(
    String chatId, {
    String? untilMessageId,
  }) async => 0;

  @override
  Future<List<String>> deleteChat(String chatId, {ActionOrigin? origin}) async {
    harness.changes.publish(SharedResource.chats);
    return [chatId];
  }

  @override
  Future<List<ChatMessage>> messages(String chatId) async => const [];

  @override
  Future<List<ToolRun>> runs(String chatId) async => const [];

  @override
  Future<List<SearchHit>> search(SearchQuery query) async => const [];

  @override
  Future<void> openChat(String chatId) => Future<void>.value();

  @override
  Future<void> send(
    String chatId,
    String text, {
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    String? clientMessageId,
    ActionOrigin? origin,
  }) async {
    sent.add((chatId, text, clientMessageId));
    _events.add(
      AgentMessageAdded(
        chatId,
        ChatMessage(
          id: 'm-${sent.length}',
          chatId: chatId,
          seq: sent.length + 3,
          role: MessageRole.user,
          createdAt: DateTime.utc(2026, 11, 30, 12, sent.length),
          text: text,
        ),
      ),
    );
    harness.changes.publish(SharedResource.chats);
  }

  @override
  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    _events.add(AgentTurnFinished(chatId, TurnEnd.stopped, origin: origin));
  }

  @override
  Future<void> pause(String chatId, {ActionOrigin? origin}) async {
    _events.add(AgentPauseChanged(chatId, requested: true));
  }

  @override
  Future<void> resumeAfterRestart() => Future<void>.value();

  @override
  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    decisions.add((id, action));
    _resolutions.add(
      ApprovalResolved(
        chatId: 'c1',
        requestId: id,
        action: action,
        origin: origin,
      ),
    );
  }

  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) async {
    answers.add((id, text));
    _resolutions.add(
      QuestionResolved(chatId: 'c1', questionId: id, origin: origin),
    );
  }

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) async {
    editChoices.add((id, choice));
    _resolutions.add(
      EditFileChangesResolved(
        chatId: 'c1',
        requestId: id,
        choice: choice,
        origin: origin,
      ),
    );
  }

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async => [
    approval,
  ];

  @override
  Future<List<UserQuestion>> pendingQuestions(String chatId) async => [
    question,
  ];

  @override
  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async => [editRequest];

  @override
  ApprovalRequest? pendingApproval(String id) => id == 'a1' ? approval : null;

  @override
  UserQuestion? pendingQuestion(String id) => id == 'q1' ? question : null;

  @override
  EditFileChangesRequest? pendingEditFileChangesRequest(String id) =>
      id == 'e1' ? editRequest : null;

  @override
  Future<AttentionSnapshot> attention() async => AttentionSnapshot.empty;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _attention.stream;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    dismissed.add(chatId);
    _attention.add(AttentionSnapshot.empty);
  }

  @override
  bool get supportsSnooze => true;

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) async {
    snoozed.add((chatId, until));
    _attention.add(AttentionSnapshot.empty);
  }

  @override
  Future<void> unsnoozeAttention(String chatId) async {
    unsnoozed.add(chatId);
    _attention.add(AttentionSnapshot.empty);
  }

  @override
  Stream<String> get attentionDue => _attentionDue.stream;

  @override
  bool get supportsPause => true;

  @override
  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async {
    pauses.add((until, reason));
    _attention.add(AttentionSnapshot.empty);
  }

  @override
  Future<void> resumeNotifications() async {
    resumed++;
    _attention.add(AttentionSnapshot.empty);
  }

  @override
  Stream<AttentionDigest> get pauseDigestDue => _pauseDigest.stream;

  @override
  bool get supportsUndo => true;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async => const [];

  @override
  Stream<List<ActionUndo>> get undoChanges => _undoChanges.stream;

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    _undoChanges.add(const []);
  }

  Future<void> dispose() async {
    await _events.close();
    await _approvals.close();
    await _questions.close();
    await _editChanges.close();
    await _resolutions.close();
    await _drafts.close();
    await _attention.close();
    await _attentionDue.close();
    await _pauseDigest.close();
    await _undoChanges.close();
  }
}

/// Минимальный ChatApi для маршрутов черновика, очереди и бюджета.
final class _ContractChatApi implements ChatApi {
  _ContractChatApi(this.harness);

  final SyncHarness harness;
  late final _ContractChatStore store = _ContractChatStore(harness);
  late final _ContractChatSession sessionApi = _ContractChatSession(harness);
  late final _ContractChatSettings chatSettings = _ContractChatSettings(
    harness,
  );

  @override
  ChatStore get chatStore => store;

  @override
  SettingsStore get settings => chatSettings;

  @override
  ChatSessionApi session(String chatId) => sessionApi;

  @override
  Future<AppLimits> limits() async => AppLimits.defaults;

  @override
  InteractionsStore get broker => _ContractBroker(harness);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi method is not used in the contract');
}

final class _ContractChatStore implements ChatStore, DraftCrdtPersistence {
  _ContractChatStore(this.harness);

  final SyncHarness harness;
  var revision = 0;
  var crdtRevision = 0;
  var crdt = DraftCrdtState.empty();
  ChatDraft draft = ChatDraft.empty;
  Map<String, ChatDraft> edits = const {};

  @override
  Future<Chat?> chat(String id) async => id == 'c1'
      ? Chat(
          id: 'c1',
          hostId: 'local',
          title: 'Contract chat',
          createdAt: DateTime.utc(2026, 11, 30),
          updatedAt: DateTime.utc(2026, 11, 30),
          draft: draft,
          messageEdits: edits,
          draftRevision: revision,
          draftCrdtRevision: crdtRevision,
          draftCrdt: crdt,
          lastReadSeq: harness._backend.lastReadSeq,
          lastMessageSeq: 3,
          unreadCount: 0,
          readRevision: harness._backend.readRevision,
        )
      : null;

  @override
  Future<List<ChatMessage>> messages(String id) async => const [];

  @override
  Future<List<ToolRun>> toolRunsForChat(String id) async => const [];

  @override
  Future<void> createChat(Chat chat) async {
    harness.changes.publish(SharedResource.chats);
  }

  @override
  Future<void> saveChat(Chat chat) async {
    harness.changes.publish(SharedResource.chats);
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
    harness.changes.publish(SharedResource.chats);
    return (await chat(chatId))!;
  }

  @override
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) => harness._backend.markChatRead(
    chatId,
    seq: seq,
    expectedRevision: expectedRevision,
  );

  @override
  Stream<String> watchDraftChanges() => const Stream.empty();

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft value, {
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != revision) {
      throw const AgentApiException(409, 'draft_conflict', 'draft changed');
    }
    revision++;
    final document = DraftCrdtDocument(siteId: 'legacy', state: crdt)
      ..applyText(value.text);
    final next = document.state.needsCompaction(1024)
        ? document.state.compacted()
        : document.state;
    if (next != crdt) {
      crdt = next;
      crdtRevision++;
    }
    draft = value;
    return revision;
  }

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: crdtRevision,
        draftRevision: revision,
        state: crdt,
        draft: draft,
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final before = crdt;
    crdt = _mergeServerCrdt(crdt, state);
    final stateChanged = crdt != before;
    final current = draft;
    final text = crdt.text;
    final textChanged = current.text != text;
    if (stateChanged) crdtRevision++;
    if (textChanged) {
      draft = ChatDraft(
        text: text,
        attachments: current.attachments,
        mentions: current.mentions,
      );
      revision++;
    }
    return DraftCrdtMergeResult(
      revision: crdtRevision,
      draftRevision: revision,
      state: crdt,
      text: text,
      stateChanged: stateChanged,
      textChanged: textChanged,
      accepted: state.epoch >= before.epoch,
    );
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> value, {
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != revision) {
      throw const AgentApiException(409, 'draft_conflict', 'draft changed');
    }
    revision++;
    edits = value;
    return revision;
  }
}

final class _ContractChatSession implements ChatSessionApi {
  _ContractChatSession(this.harness);

  final SyncHarness harness;
  final items = <QueuedPrompt>[
    const QueuedPrompt.user('one', id: 'q1'),
    const QueuedPrompt.user('two', id: 'q2'),
  ];
  var revision = 3;
  var running = true;
  var pauseRequested = false;

  @override
  bool get isRunning => running;

  @override
  List<QueuedPrompt> get queue => List.unmodifiable(items);

  @override
  int get queueRevision => revision;

  @override
  TurnSnapshot get turnSnapshot =>
      TurnSnapshot(isRunning: running, pauseRequested: pauseRequested);

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) => Future<void>.value();

  @override
  Future<void> stop({String? reason}) async {
    running = false;
    harness._backend._events.add(
      const AgentTurnFinished('c1', TurnEnd.stopped),
    );
  }

  @override
  Future<void> pause({ActionOrigin? origin}) async {
    if (!running) return;
    pauseRequested = true;
    harness._backend._events.add(AgentPauseChanged('c1', requested: true));
  }

  @override
  Future<void> continueAfterStepLimit() async {
    running = true;
    pauseRequested = false;
    harness._backend._events.add(const AgentTurnStarted('c1'));
  }

  @override
  Future<bool> regenerateLast() async => true;

  @override
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision != revision) return false;
    final index = items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    items.insert(0, items.removeAt(index));
    revision++;
    harness._backend._events.add(
      AgentQueueChanged('c1', List.of(items), revision: revision),
    );
    return true;
  }

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) async {
    if (expectedRevision != revision) return null;
    final index = items.indexWhere((item) => item.id == itemId);
    if (index < 0) return null;
    revision++;
    final removed = items.removeAt(index);
    harness._backend._events.add(
      AgentQueueChanged('c1', List.of(items), revision: revision),
    );
    return removed;
  }

  @override
  Future<bool> editUserMessage(
    String messageId,
    String newText, {
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
  }) async => true;

  @override
  Future<void> deleteAfter(String messageId) => Future<void>.value();

  @override
  Future<void> restoreUnanswered() => Future<void>.value();

  @override
  Future<void> compactNow({bool force = false}) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'ChatSessionApi method is not used in the contract',
  );
}

final class _ContractChatSettings implements SettingsStore {
  _ContractChatSettings(this.harness);

  final SyncHarness harness;

  @override
  Future<void> saveDailyBudget(String chatId, double? value) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'SettingsStore method is not used in the contract',
  );
}

final class _ContractBroker implements InteractionsStore {
  _ContractBroker(this.harness);

  final SyncHarness harness;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => InteractionDraft(
    text: text,
    revision: 1,
    authorDeviceName: author.deviceName,
    authorClientId: author.clientId,
    authorSessionId: author.sessionId,
    updatedAt: DateTime.utc(2026, 11, 30, 12),
  );

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => InteractionDraft(
    text: text,
    revision: 1,
    authorDeviceName: author.deviceName,
    authorClientId: author.clientId,
    authorSessionId: author.sessionId,
    updatedAt: DateTime.utc(2026, 11, 30, 12),
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'InteractionsStore method is not used in the contract',
  );
}

final class _ContractHostsApi implements HostsApi {
  _ContractHostsApi(this.harness);

  final SyncHarness harness;
  final items = <Host>[];

  @override
  Future<List<Host>> hosts() async => List.unmodifiable(items);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(List.unmodifiable(items));

  @override
  Future<void> saveHost(
    Host host, {
    String? secret,
    String? privateKeyPem,
    Map<String, String>? environment,
    int? expectedRevision,
  }) async {
    items
      ..removeWhere((item) => item.id == host.id)
      ..add(host);
    harness.changes.publish(SharedResource.hosts);
  }

  @override
  Future<void> deleteHost(String id) async {
    items.removeWhere((item) => item.id == id);
    harness.changes.publish(SharedResource.hosts);
  }

  @override
  Future<void> testHost(Host host) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HostsApi method is not used in the contract');
}

final class _ContractProjectsApi implements ProjectsApi {
  _ContractProjectsApi(this.harness);

  final SyncHarness harness;
  final projects = <Project>[];
  final profiles = <PolicyProfile>[];

  @override
  Stream<List<Project>> watchProjects() =>
      Stream.value(List.unmodifiable(projects));

  @override
  Stream<Map<String, int>> watchChatCounts() => Stream.value(const {});

  @override
  Stream<List<Host>> watchHosts() => const Stream.empty();

  @override
  Stream<List<PolicyProfile>> watchPolicyProfiles() =>
      Stream.value(List.unmodifiable(profiles));

  @override
  Stream<ProjectMemory?> watchMemory(String projectId) => Stream.value(null);

  @override
  Stream<List<ProjectSkill>> watchSkills(String projectId) =>
      Stream.value(const []);

  @override
  Stream<List<Chat>> watchProjectChats(String projectId) =>
      Stream.value(const []);

  @override
  Future<Project?> find({
    required String hostId,
    required String workspace,
  }) async => null;

  @override
  Future<List<WorkspaceEntry>> searchMentions(
    String projectId,
    String query,
  ) async => const [];

  @override
  Future<void> saveProject(Project project, {int? expectedRevision}) async {
    projects
      ..removeWhere((item) => item.id == project.id)
      ..add(project);
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> deleteProject(String id) async {
    projects.removeWhere((item) => item.id == id);
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> setTrustAgentsMd(String projectId, bool trusted) async {
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> setSkillTrusted(
    String projectId,
    String name, {
    required bool trusted,
  }) async {
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> trustWorkspace(String projectId) async {
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> reviseMemory(String projectId, String instruction) async {
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> savePolicyProfile(PolicyProfile profile) async {
    profiles
      ..removeWhere((item) => item.id == profile.id)
      ..add(profile);
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<void> deletePolicyProfile(String id) async {
    profiles.removeWhere((item) => item.id == id);
    harness.changes.publish(SharedResource.projects);
  }

  @override
  Future<List<String>> readDenylist() async => const [];

  @override
  Future<SecurityProfile> readSecurityProfile() async =>
      const SecurityProfile();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsApi method is not used in the contract');
}

final class _ContractDataApi implements DataApi {
  _ContractDataApi(this.harness);

  final SyncHarness harness;

  @override
  Future<DataUsage> usage() async => const DataUsage(
    chats: 1,
    subagentChats: 0,
    messages: 3,
    toolRuns: 0,
    scheduledTasks: 0,
    completedTasks: 0,
    failedTasks: 0,
    cancelledTasks: 0,
    chatFilesBytes: 0,
    databaseBytes: 0,
  );

  @override
  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    harness.changes.publish(SharedResource.data);
    return const HistoryClearResult(
      deletedChats: 1,
      freedBytes: 0,
      deletedChatIds: ['c1'],
    );
  }

  @override
  Future<void> resetSettings() async {
    harness.changes
      ..publish(SharedResource.data)
      ..publish(SharedResource.settings)
      ..publish(SharedResource.models);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('DataApi method is not used in the contract');
}

final class _ContractMcpApi implements McpApi {
  _ContractMcpApi(this.harness);

  final SyncHarness harness;
  final servers = <McpServerConfig>[];

  @override
  Future<McpSnapshot> mcpSnapshot() async =>
      McpSnapshot(servers: List.unmodifiable(servers), states: const {});

  @override
  Stream<McpServerState> watchStates() => const Stream.empty();

  @override
  Future<void> ensureReady() => Future<void>.value();

  @override
  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
    servers
      ..removeWhere((item) => item.id == server.id)
      ..add(server);
    harness.changes.publish(SharedResource.mcp);
  }

  @override
  Future<void> delete(McpServerConfig server) async {
    servers.removeWhere((item) => item.id == server.id);
    harness.changes.publish(SharedResource.mcp);
  }

  @override
  Future<void> restart(McpServerConfig server) async {
    harness.changes.publish(SharedResource.mcp);
  }

  @override
  Future<void> refreshTools(McpServerConfig server) async {
    harness.changes.publish(SharedResource.mcp);
  }

  @override
  Future<McpImportResult> importConfig() async {
    harness.changes.publish(SharedResource.mcp);
    return const McpImportResult.imported(null);
  }

  @override
  Future<McpImportResult> importConfigText(
    String raw, {
    String? sourcePath,
  }) async {
    harness.changes.publish(SharedResource.mcp);
    return const McpImportResult.imported(null);
  }

  @override
  Future<String> exportConfig() async => '{}';

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('McpApi method is not used in the contract');
}

final class _ContractPluginsApi implements PluginApi {
  _ContractPluginsApi(this.harness);

  final SyncHarness harness;

  @override
  Future<PluginSnapshot> pluginSnapshot() async =>
      const PluginSnapshot(plugins: [], enabled: {});

  @override
  Future<Set<String>> missingDependencies(String id) async => const {};

  @override
  Future<Set<String>> dependents(String id) async => const {};

  @override
  Future<void> setEnabled(
    Set<String> ids, {
    required bool enabled,
    int? expectedRevision,
  }) async {
    harness.changes.publish(SharedResource.plugins);
  }

  @override
  Future<void> refresh() async {
    harness.changes.publish(SharedResource.plugins);
  }

  @override
  plugins.PluginSettings settingsFor(String id) =>
      _ContractPluginSettings(harness);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('PluginApi method is not used in the contract');
}

final class _ContractPluginSettings implements plugins.PluginSettings {
  _ContractPluginSettings(this.harness);

  final SyncHarness harness;

  @override
  Future<void> save(Map<String, Object?> value) async {
    harness.changes.publish(SharedResource.plugins);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'PluginSettings method is not used in the contract',
  );
}

final class _ContractPushApi implements PushApi {
  _ContractPushApi(this.harness);

  final SyncHarness harness;
  var settings = const PushSettings();

  @override
  Future<PushSettings> pushSettings() async => settings;

  @override
  Future<void> savePush(
    PushSettings value, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    settings = value.copyWith(revision: settings.revision + 1);
    harness.changes.publish(SharedResource.push);
  }

  @override
  Future<void> testPush() => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('PushApi method is not used in the contract');
}

final class _ContractSettingsApi implements AgentSettingsApi {
  _ContractSettingsApi(this.harness);

  final SyncHarness harness;
  late final _ContractLocalModels local = _ContractLocalModels(harness);
  late final _ContractModelRuntime runtime = _ContractModelRuntime(harness);

  @override
  Future<AgentSettingsSnapshot> load() async => AgentSettingsSnapshot(
    defaultModel: '',
    titleModel: '',
    memoryModel: '',
    dictationModel: '',
    subagentModel: '',
    fallbackModel: '',
    defaultReasoning: ReasoningPreference.auto,
    memoryReasoning: ReasoningPreference.auto,
    dictationReasoning: ReasoningPreference.auto,
    subagentReasoning: ReasoningPreference.auto,
    fallbackReasoning: ReasoningPreference.auto,
    defaultPolicy: 'default',
    denylist: const [],
    securityProfile: const SecurityProfile(),
    limits: AppLimits.defaults,
    pinnedModels: const [],
    stepsDisplay: const StepsDisplay(),
    catalog: const ModelCatalogState(),
  );

  @override
  Stream<ModelCatalogState> watchCatalog() => const Stream.empty();

  @override
  ModelRuntimeSource get modelRuntime => runtime;

  @override
  LocalModelsSource get localModels => local;

  @override
  Stream<List<String>> watchPinnedModels() => const Stream.empty();

  @override
  Future<void> writeSetting(
    String key,
    String? value, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> savePinnedModels(
    List<String> ids, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> saveDenylist(
    List<String> patterns, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  }) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> saveLimits(AppLimits limits, {ActionOrigin? origin}) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> refreshModels() async {
    harness.changes.publish(SharedResource.models);
  }

  @override
  Future<void> rememberModels(List<String> ids) async {
    harness.changes.publish(SharedResource.models);
  }

  @override
  Future<List<LlmProviderStatus>> providerStatuses() async => const [];

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async =>
      const LlmProviderStatus(id: 'openrouter', enabled: true);

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    harness.changes.publish(SharedResource.settings);
    return const LlmProviderStatus(id: 'openrouter', enabled: true);
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    harness.changes.publish(SharedResource.settings);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'AgentSettingsApi method is not used in the contract',
  );
}

final class _ContractLocalModels implements LocalModelsSource {
  _ContractLocalModels(this.harness);

  final SyncHarness harness;
  final _states = StreamController<LocalModelsState>.broadcast();
  var _state = const LocalModelsState();

  @override
  LocalModelsState get state => _state;

  @override
  Stream<LocalModelsState> watch() => _states.stream;

  void _publish() {
    _state = LocalModelsState(updatedAt: DateTime.utc(2026, 11, 30, 12));
    if (!_states.isClosed) _states.add(_state);
  }

  @override
  Future<void> refresh() async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  Future<String> startInstall(
    String source, {
    String? name,
    String? sha256,
  }) async {
    harness.changes.publish(SharedResource.models);
    _publish();
    return 'local-model';
  }

  @override
  Future<void> cancelInstall(String id) async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  Future<String> importPath(String path, {String? name}) async {
    harness.changes.publish(SharedResource.models);
    _publish();
    return 'local-model';
  }

  @override
  Future<void> delete(String id) async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  Future<void> updateSettings(String id, LocalModelSettings settings) async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  Future<void> clearCache() async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  Future<void> saveAutoUnload(int minutes) async {
    harness.changes.publish(SharedResource.models);
    _publish();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'LocalModelsSource method is not used in the contract',
  );
}

final class _ContractModelRuntime implements ModelRuntimeSource {
  _ContractModelRuntime(this.harness);

  final SyncHarness harness;
  final _states = StreamController<ModelRuntimeState>.broadcast();
  var _state = const ModelRuntimeState();

  @override
  ModelRuntimeState get runtime => _state;

  @override
  Stream<ModelRuntimeState> watchRuntime() => _states.stream;

  void _publish(ModelRuntimeState value) {
    _state = value;
    if (!_states.isClosed) _states.add(value);
  }

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) async {
    _publish(ModelRuntimeState());
  }

  @override
  Future<void> unloadModel(String modelId) async {
    _publish(ModelRuntimeState());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError(
    'ModelRuntimeSource method is not used in the contract',
  );
}

DraftCrdtState _mergeServerCrdt(
  DraftCrdtState current,
  DraftCrdtState incoming,
) {
  final DraftCrdtState merged;
  if (incoming.epoch < current.epoch) {
    merged = current;
  } else if (incoming.epoch > current.epoch) {
    merged = incoming;
  } else {
    merged = current.merge(incoming);
  }
  return merged.needsCompaction(1024) ? merged.compacted() : merged;
}
