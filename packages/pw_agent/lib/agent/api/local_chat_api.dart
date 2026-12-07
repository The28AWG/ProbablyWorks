import 'dart:async';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/api/run_terminal_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/cleanup/chat_deletion_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/exec/active_exec_registry.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/chat_session.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/agent/undo/action_undo_service.dart';
import 'package:pw_agent/agent/workspace/host_handoff_service.dart';
import 'package:pw_agent/agent/workspace/mention_search_service.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/project_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/model_runtime_service.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';
import 'package:pw_agent/src/agent/loop/agent_hub.dart';

/// Локальный [AgentApi]: прямые вызовы [AgentHub], брокера и планировщика.
///
/// Никакого транспорта, сериализации и токенов. Используется встроенным
/// агентом клиента и HTTP-сервером демона.
@lazySingleton
class LocalChatApi
    implements
        ChatApi,
        ClientSessionApi,
        AgentOverviewApi,
        AttentionApi,
        AttentionDigestApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        ApprovalLookupApi,
        InteractionLookupApi,
        SideChatsApi,
        HostHandoffApi,
        RunTerminalApi,
        UndoApi {
  LocalChatApi(
    AgentHub hub, [
    this.runtime,
    this.changes,
    HostHandoffService? hostHandoffs,
    ActionUndoService? undoService,
    ChatDeletionService? deletion,
  ]) : _hub = hub,
       _hostHandoffs = hostHandoffs,
       _undo = undoService,
       _deletion =
           deletion ??
           ChatDeletionService(
             hub.chats,
             hub.settings,
             hub.broker,
             hub.logs,
             hub.turnChangesets,
             hub.projects,
             hub,
           ) {
    _mentions = MentionSearchService(hub.projectStore, hub.hosts, hub.runtimes);
  }

  final AgentHub _hub;

  /// Перенос между хостами. Null в узких тестах без DI: тогда экран не
  /// показывает действие, а сервер отвечает `not_supported` вместо того,
  /// чтобы внезапно копировать файлы без проверки.
  final HostHandoffService? _hostHandoffs;

  /// Встроенный агент ветки умеет: это тот же процесс и та же база, что и у
  /// остальных маршрутов чата.
  @override
  bool get supportsSideChats => true;

  @override
  bool get supportsHostHandoff => _hostHandoffs != null;

  /// Терминал запуска в этом же процессе: окно встроенного агента видит его
  /// напрямую, а демон отдаёт через HTTP-поток.
  @override
  HostTerminal? terminalForRun(String chatId, String runId) {
    final exec = _hub.registry.find(runId);
    if (exec == null || exec.chatId != chatId) return null;
    return exec.terminal;
  }

  late final MentionSearchService _mentions;
  late final ChatDeletionService _deletion;

  /// Журнал undo. Null в узких тестах без DI: удаление тогда остаётся
  /// прежним физическим, а экран не показывает «Отменить».
  final ActionUndoService? _undo;

  /// Runtime-сервис есть у приложения и демона. В узких тестах его можно
  /// не передавать: модели работают, но прогресс и управление недоступны.
  final ModelRuntimeService? runtime;

  /// Публикация изменений для окон. В локальном GUI подписчиков нет.
  final DomainChangeBus? changes;

  @override
  late final ChatStore chatStore = _LocalChatStore(_hub.chats, changes);

  @override
  late final SettingsStore settings = _LocalSettings(_hub.settings);

  @override
  late final ProjectStore projectStore = _LocalProjectStore(_hub.projectStore);

  @override
  late final ProjectsStore projects = _LocalProjects(_hub.projects, _mentions);

  @override
  late final ModelStore models = _LocalModels(
    _hub.models,
    runtime ?? const _EmptyModelRuntime(),
  );

  @override
  late final HostStore hostStore = _LocalHosts(_hub.hosts);

  @override
  late final ExecStore registry = _LocalExec(_hub.registry);

  @override
  late final InteractionsStore broker = _LocalInteractions(_hub.broker);

  @override
  ChatSessionApi session(String chatId) =>
      _LocalChatSession(_hub.session(chatId), chatId, _undo);

  @override
  Future<AppLimits> limits() => _hub.limits();

  @override
  Chat draftChat({required String hostId, Host? host}) =>
      _hub.draftChat(hostId: hostId, host: host);

  Stream<AgentEvent> get events => _hub.allEvents;

  Stream<ApprovalRequest> get approvals => _hub.broker.approvalRequests;

  /// Черновики ответов на карточки: локальные экраны синхронизируются через
  /// тот же поток, что и удалённые.
  Stream<InteractionDraftChange> get interactionDrafts =>
      _hub.broker.draftChanges;

  Stream<UserQuestion> get questions => _hub.broker.questions;

  Stream<EditFileChangesRequest> get editChanges =>
      _hub.broker.editFileChangesRequests;

  Stream<InteractionResolution> get resolutions => _hub.broker.resolutions;

  @override
  Stream<List<ClientSessionView>> get clientSessions =>
      const Stream<List<ClientSessionView>>.empty();

  @override
  Future<List<ClientSessionView>> refreshClientSessions() async => const [];

  @override
  bool get supportsCapabilitiesUpdate => false;

  @override
  // ignore: no-empty-block, у встроенного агента нет соседних устройств
  Future<void> updateCapabilities(DeviceCapabilities capabilities) async {
    // Манифест меняется только для внешних сессий демона.
  }

  @override
  // ignore: no-empty-block, у встроенного агента нет внешних клиентских сессий
  Future<void> closeClientSession(String id) async {
    // Встроенный агент не имеет внешних клиентских сессий.
  }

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
    // Встроенный агент не имеет внешних клиентских сессий.
    return;
  }

  @override
  void noteInteraction([DateTime? at]) {
    // Встроенному агенту не нужен idle-детект: у него нет других устройств.
    return;
  }

  @override
  void setVisibleSeq(int? seq) {
    // Следить не за кем: у встроенного агента одно представление.
    return;
  }

  @override
  // ignore: no-empty-block, у встроенного агента нет режима слежения
  Future<void> stopFollowing() async {
    // Слежение существует только между клиентскими сессиями демона.
  }

  @override
  bool get supportsControl => false;

  @override
  // ignore: no-empty-block, у встроенного агента нет соседних устройств
  Future<void> takeControl(String deviceKey) async {
    // Выбирать основное устройство не из чего.
  }

  @override
  // ignore: no-empty-block, у встроенного агента нет соседних устройств
  Future<void> releaseControl(String deviceKey) async {
    // Снимать ручной выбор не с чего.
  }

  Set<String> get runningChatIds => _hub.runningChatIds;

  Set<String> get waitingChatIds => _hub.waitingChatIds;

  @override
  Future<AgentOverview> agentOverview() => _hub.agentOverview();

  @override
  Stream<AgentOverview> get agentOverviewChanges => _hub.agentOverviewChanges;

  @override
  Future<AttentionSnapshot> attention() async => _hub.attentionSnapshot;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _hub.attentionChanges;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    final record = await _hub.chats.attentionRecord(chatId);
    // Проблема прерванного хода неотделима от чекпоинта: скрыть её в
    // «Входящих» и оставить продолжение в чате значило бы показать два разных
    // состояния одного хода. Отказ закрывает вызовы и снимает чекпоинт.
    if (record?.turn == ChatAttentionTurn.interrupted) {
      await _hub.session(chatId).dismissRecovery();
      return;
    }
    final title = (await _hub.chats.chat(chatId))?.title ?? '';
    await _hub.dismissAttention(chatId);
    if (record != null) {
      await _undo?.recordAttentionDismiss(
        chatId: chatId,
        title: title,
        record: record,
        origin: origin,
      );
    }
  }

  @override
  Future<AttentionDigest> attentionDigest() => _hub.attentionDigest();

  @override
  bool get supportsSnooze => true;

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) =>
      _hub.snoozeAttention(chatId, until);

  @override
  Future<void> unsnoozeAttention(String chatId) =>
      _hub.unsnoozeAttention(chatId);

  @override
  Stream<String> get attentionDue => _hub.attentionDue;

  @override
  bool get supportsPause => true;

  /// Выключены ли уведомления общей паузой прямо сейчас. Синхронная проверка
  /// нужна push-notifier до того, как он решит отправлять событие.
  bool get isNotificationsPaused => _hub.isNotificationsPaused;

  /// Действующая пауза уведомлений. Null — уведомления включены.
  NotificationPause? get notificationPause => _hub.notificationPause;

  @override
  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) => _hub.pauseNotifications(until, reason: reason);

  @override
  Future<void> resumeNotifications() => _hub.resumeNotifications();

  @override
  Stream<AttentionDigest> get pauseDigestDue => _hub.notificationPauseDigest;

  Future<List<Host>> hosts() => _hub.hosts.all();

  Stream<List<Chat>> watchChats() => _hub.chats.watchChats();

  Stream<List<Host>> watchHosts() => _hub.hosts.watchAll();

  /// Список отдаёт read state вместе с чатами: сервер API отвечает этим
  /// снимком, и без join клиент получал бы нулевой unread.
  Future<List<Chat>> chats() => _hub.chats.watchChats().first;

  Future<Chat?> chat(String id) => _hub.chats.chat(id);

  Future<Chat> createChat(String hostId) async {
    if (await _hub.hosts.byId(hostId) == null) {
      throw AgentApiException(404, 'host_not_found', 'host $hostId not found');
    }
    final chat = _hub.newChat(hostId: hostId);
    _publishChats(projects: true);
    return chat;
  }

  Future<void> saveChat(Chat chat) async {
    await _hub.chats.saveChat(chat);
    _publishChats();
  }

  Future<void> renameChat(String chatId, String title) =>
      updateChat(chatId, title: title);

  Future<void> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    await _hub.chats.updateChat(
      chatId,
      title: title,
      model: model,
      reasoning: reasoning,
      policyMode: policyMode,
      workspace: workspace,
      workspaceSpecified: workspaceSpecified,
    );
    _publishChats(projects: workspaceSpecified);
  }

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
    final service = _requireHostHandoffs();
    final chat = await _hub.chats.chat(chatId);
    if (chat == null) {
      throw AgentApiException(404, 'chat_not_found', 'chat $chatId not found');
    }
    return service.preview(
      chat: chat,
      targetHostId: targetHostId,
      targetWorkspace: targetWorkspace,
    );
  }

  @override
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    final service = _requireHostHandoffs();
    if (_hub.runningChatIds.contains(chatId)) {
      throw const AgentApiException(
        409,
        'chat_running',
        'the chat is still running',
      );
    }
    // Блокировка держится на всё копирование: иначе ход, начатый после
    // проверки выше, писал бы в исходное дерево параллельно с tar.
    return _hub.runWithHandoff(chatId, () async {
      if (_hub.runningChatIds.contains(chatId)) {
        throw const AgentApiException(
          409,
          'chat_running',
          'the chat is still running',
        );
      }
      final chat = await _hub.chats.chat(chatId);
      if (chat == null) {
        throw AgentApiException(
          404,
          'chat_not_found',
          'chat $chatId not found',
        );
      }
      final result = await service.handoff(
        chat: chat,
        targetHostId: targetHostId,
        targetWorkspace: targetWorkspace,
        expectedRevision: expectedRevision,
      );
      // Перенос меняет и чат, и проект: список должен перечитать оба, а не
      // оставить старую пару «хост + папка» до следующего открытия.
      _publishChats(projects: true);
      return result;
    });
  }

  HostHandoffService _requireHostHandoffs() {
    final service = _hostHandoffs;
    if (service == null) {
      throw const AgentApiException(
        501,
        'not_supported',
        'host handoff is not available',
      );
    }
    return service;
  }

  @override
  Future<int> pendingScheduledTasks(String chatId, {String? untilMessageId}) =>
      _hub.pendingScheduledTasks(chatId, untilMessageId: untilMessageId);

  @override
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  }) async {
    try {
      final chat = await _hub.forkChat(
        chatId,
        title: title,
        untilMessageId: untilMessageId,
        copyPendingTasks: copyPendingTasks,
      );
      _publishChats(projects: true);
      return chat;
    } on Object {
      return null;
    }
  }

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async {
    try {
      return await _hub.createSideChat(
        chatId,
        messageId: messageId,
        title: title,
      );
    } on Object {
      return null;
    }
  }

  @override
  Future<List<Chat>> sideChats(String chatId) => _hub.chats.sideChats(chatId);

  Future<List<String>> deleteChat(String chatId, {ActionOrigin? origin}) async {
    final undo = _undo;
    final List<String> ids;
    if (undo == null) {
      // Тестовая сборка без журнала: сохраняем прежнее физическое удаление,
      // чтобы не оставлять скрытые строки, которые некому восстановить.
      ids = await _deletion.delete(chatId);
    } else {
      final chat = await _hub.chats.chat(chatId);
      // Метка и снимок фиксируются одной транзакцией: иначе падение между
      // ними оставило бы скрытый чат без записи журнала.
      final marked = await undo.softDeleteChat(
        chatId,
        title: chat?.title ?? '',
        origin: origin,
      );
      // Открытый экран закрываем даже если чат уже был скрыт другим окном.
      ids = marked.isEmpty ? [chatId] : marked;
    }
    _publishChats(projects: true);
    // Удаление меняет счётчики и объём истории: раздел «Данные» перечитывает
    // сводку только по этому событию.
    changes?.publish(SharedResource.data);
    return ids;
  }

  @override
  bool get supportsUndo => _undo != null;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async =>
      await _undo?.pending() ?? const [];

  @override
  Stream<List<ActionUndo>> get undoChanges =>
      _undo?.changes ?? const Stream.empty();

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    final undo = _undo;
    if (undo == null) {
      throw const AgentApiException(
        501,
        'not_supported',
        'undo is not available',
      );
    }
    final kind = await undo.undo(id, origin: origin);
    // Публикуем только затронутый снимок: очередь и входящие приходят своими
    // событиями, а восстановление чата меняет список и объём данных.
    if (kind == ActionUndoKind.chatDelete) {
      _publishChats(projects: true);
      changes?.publish(SharedResource.data);
    } else if (kind == ActionUndoKind.settingChange) {
      changes?.publish(SharedResource.settings);
    }
  }

  Future<List<ChatMessage>> messages(String chatId) async {
    await requireChat(chatId);
    return _hub.chats.messages(chatId);
  }

  Future<List<ToolRun>> runs(String chatId) async {
    await requireChat(chatId);
    return _hub.chats.toolRunsForChat(chatId);
  }

  /// Поиск по чатам и сообщениям для палитры. Заголовки ищутся в памяти
  /// сервера, сообщения — через FTS.
  Future<List<SearchHit>> search(SearchQuery query) async {
    final text = query.text.trim();
    if (text.isEmpty) return const [];
    final limit = query.limit.clamp(1, 50);
    final scope = query.scope;
    final projectId = scope == SearchScope.project ? query.projectId : null;
    final chatId = query.chatId;
    if ((scope == SearchScope.chat && chatId == null) ||
        (scope == SearchScope.project && projectId == null)) {
      return const [];
    }
    final allChats = await _hub.chats.allChats();
    final mainChats = [
      for (final chat in allChats)
        if (!chat.isSubagent) chat,
    ];
    final byId = {for (final chat in mainChats) chat.id: chat};
    final normalized = text.toLowerCase();
    final hits = <SearchHit>[];

    if (scope != SearchScope.chat) {
      for (final chat in mainChats) {
        if (projectId != null && chat.projectId != projectId) continue;
        final score = _titleScore(chat.title, normalized);
        if (score > 0) hits.add(_chatHit(chat, score));
      }
    } else if (chatId != null && byId[chatId] != null) {
      final chat = byId[chatId]!;
      final score = _titleScore(chat.title, normalized);
      if (score > 0) hits.add(_chatHit(chat, score));
    }

    if (scope == SearchScope.chat && chatId != null) {
      final found = await _hub.chats.searchMessages(chatId, text, limit: limit);
      for (var i = 0; i < found.length; i++) {
        if (!_visibleSearchMessage(found[i])) continue;
        hits.add(_messageHit(found[i], byId[chatId], 0.75 - i * 0.01));
      }
    } else {
      final found = await _hub.chats.searchMessagesAll(
        text,
        projectId: projectId,
        limit: limit,
      );
      for (var i = 0; i < found.length; i++) {
        if (!_visibleSearchMessage(found[i].message)) continue;
        hits.add(
          _messageHit(found[i].message, byId[found[i].chatId], 0.75 - i * 0.01),
        );
      }
    }

    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.take(limit).toList();
  }

  /// В ленте есть строки только у сообщений пользователя и ассистента.
  /// Служебные tool/event-сообщения не могут быть целью перехода.
  static bool _visibleSearchMessage(ChatMessage message) =>
      (message.role == MessageRole.user ||
          message.role == MessageRole.assistant) &&
      message.text.trim().isNotEmpty;

  static double _titleScore(String title, String needle) {
    final value = title.toLowerCase();
    if (value == needle) return 1;
    if (value.startsWith(needle)) return 0.95;
    if (value.split(RegExp(r'\s+')).any((part) => part.startsWith(needle))) {
      return 0.9;
    }
    return value.contains(needle) ? 0.8 : 0;
  }

  static SearchHit _chatHit(Chat chat, double score) => SearchHit(
    kind: SearchHitKind.chat,
    title: chat.title,
    chatId: chat.id,
    chatTitle: chat.title,
    projectId: chat.projectId,
    score: score,
  );

  static SearchHit _messageHit(ChatMessage message, Chat? chat, double score) {
    final text = TextClip.headTail(message.text, maxChars: 180);
    return SearchHit(
      kind: SearchHitKind.message,
      title: text,
      chatId: message.chatId,
      chatTitle: chat?.title,
      projectId: chat?.projectId,
      messageId: message.id,
      seq: message.seq,
      snippet: text,
      score: score,
    );
  }

  Future<void> openChat(String chatId) async {
    await requireChat(chatId);
    await _hub.session(chatId).restoreUnanswered();
  }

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
    await requireChat(chatId);
    if (text.trim().isEmpty && attachments.isEmpty) {
      throw const AgentApiException(400, 'empty_message', 'message is empty');
    }
    await _hub
        .session(chatId)
        .submit(
          text,
          attachments: attachments,
          mentions: mentions,
          sendNow: sendNow,
          kind: kind,
          clientMessageId: clientMessageId,
          origin: origin,
        );
    _publishChats();
  }

  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    await requireChat(chatId);
    await _hub.session(chatId).stop(reason: reason, origin: origin);
    _publishChats();
  }

  /// Просит остановить ход на границе шага.
  ///
  /// Пауза без хода и повторный запрос ничего не меняют: сессия сама решает,
  /// что останавливать. [origin] — устройство, с которого нажали паузу; он
  /// попадает в `turnFinished`.
  Future<void> pause(String chatId, {ActionOrigin? origin}) async {
    await requireChat(chatId);
    await _hub.session(chatId).pause(origin: origin);
  }

  /// Сообщает окнам, что список чатов или счётчики проектов изменились.
  void _publishChats({bool projects = false}) {
    changes?.publish(SharedResource.chats);
    if (projects) changes?.publish(SharedResource.projects);
  }

  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) {
    final decision = switch (action) {
      ApprovalAction.deny => ApprovalDecision.deny(reason: reason),
      ApprovalAction.allowOnce => const ApprovalDecision.allowOnce(),
      ApprovalAction.allowTurn => const ApprovalDecision.allowTurn(),
      ApprovalAction.allowChat => const ApprovalDecision.allowChat(),
    };
    _hub.broker.resolveApproval(id, decision, origin: origin);
    return Future<void>.value();
  }

  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) {
    _hub.broker.answer(id, text, answerId: answerId, origin: origin);
    return Future<void>.value();
  }

  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) {
    _hub.broker.resolveEditFileChanges(id, choice, origin: origin);
    return Future<void>.value();
  }

  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async =>
      _hub.broker.pendingApprovals(chatId);

  @override
  ApprovalRequest? pendingApproval(String id) =>
      _hub.broker.pendingApproval(id);

  Future<List<UserQuestion>> pendingQuestions(String chatId) async =>
      _hub.broker.pendingQuestions(chatId);

  @override
  UserQuestion? pendingQuestion(String id) => _hub.broker.pendingQuestion(id);

  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async => _hub.broker.pendingEditFileChanges(chatId);

  @override
  EditFileChangesRequest? pendingEditFileChangesRequest(String id) =>
      _hub.broker.pendingEditFileChangesRequest(id);

  Future<void> resumeAfterRestart() => _hub.resumeAfterRestart();

  Future<void> requireChat(String id) async {
    if (await _hub.chats.chat(id) == null) {
      throw AgentApiException(404, 'chat_not_found', 'chat $id not found');
    }
  }
}

final class _LocalChatStore implements ChatStore, DraftCrdtPersistence {
  _LocalChatStore(this._chats, this._changes);

  final ChatRepository _chats;
  final DomainChangeBus? _changes;

  @override
  Future<Chat?> chat(String id) => _chats.chat(id);

  @override
  Future<List<ChatMessage>> messages(String id) => _chats.messages(id);

  @override
  Future<List<ToolRun>> toolRunsForChat(String id) =>
      _chats.toolRunsForChat(id);

  @override
  Future<void> createChat(Chat chat) async {
    await _chats.saveChat(chat);
    _changes?.publish(SharedResource.chats);
  }

  @override
  Future<void> saveChat(Chat chat) async {
    await _chats.saveChat(chat);
    _changes?.publish(SharedResource.chats);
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
    final chat = await _chats.updateChat(
      chatId,
      title: title,
      model: model,
      reasoning: reasoning,
      policyMode: policyMode,
      workspace: workspace,
      workspaceSpecified: workspaceSpecified,
      expectedRevision: expectedRevision,
    );
    _changes?.publish(SharedResource.chats);
    if (workspaceSpecified) _changes?.publish(SharedResource.projects);
    return chat;
  }

  @override
  Stream<String> watchDraftChanges() => const Stream.empty();

  @override
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
    final chat = await _chats.markRead(
      chatId,
      seq: seq,
      expectedRevision: expectedRevision,
    );
    _changes?.publish(SharedResource.chats);
    return chat;
  }

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) => _chats.saveDraft(chatId, draft, expectedRevision: expectedRevision);

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) => _chats.saveMessageEdits(
    chatId,
    edits,
    expectedRevision: expectedRevision,
  );

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) =>
      _chats.loadDraftCrdt(chatId);

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final result = await _chats.mergeDraftCrdt(chatId, state);
    if (result.stateChanged) _changes?.publish(SharedResource.chats);
    return result;
  }
}

final class _LocalSettings implements SettingsStore {
  _LocalSettings(this._settings);

  final SettingsRepository _settings;

  @override
  Stream<String?> watch(String key) => _settings.watch(key);

  @override
  Future<String?> read(String key) => _settings.read(key);

  @override
  Future<ReasoningPreference> readReasoning(String key) =>
      _settings.readReasoning(key);

  @override
  Future<List<String>> readPinnedModels() => _settings.readPinnedModels();

  @override
  Future<void> savePinnedModels(List<String> ids) =>
      _settings.savePinnedModels(ids);

  @override
  Future<StepsDisplay> readStepsDisplay() => _settings.readStepsDisplay();

  @override
  Future<ChatDailyUsage> readDailyUsage(String chatId) =>
      _settings.readDailyUsage(chatId);

  @override
  Future<double?> readDailyBudget(String chatId) =>
      _settings.readDailyBudget(chatId);

  @override
  Future<void> saveDailyBudget(String chatId, double? value) =>
      _settings.saveDailyBudget(chatId, value);

  @override
  Future<ChatCompactionInfo?> readCompactionInfo(String chatId) =>
      _settings.readCompactionInfo(chatId);

  @override
  Future<void> setTrusted(
    String hostId,
    String workspace, {
    required bool trusted,
  }) => _settings.setTrusted(hostId, workspace, trusted: trusted);

  @override
  AppLimits cachedLimits() => _settings.cachedLimits();

  @override
  List<String> cachedPinnedModels() => _settings.cachedPinnedModels();

  @override
  StepsDisplay cachedStepsDisplay() => _settings.cachedStepsDisplay();

  @override
  ReasoningPreference cachedReasoning(String key) =>
      _settings.cachedReasoning(key);

  @override
  String? cached(String key) => _settings.cached(key);
}

final class _LocalProjectStore implements ProjectStore {
  _LocalProjectStore(this._projects);

  final ProjectRepository _projects;

  @override
  Future<Project?> forChat(String chatId) => _projects.forChat(chatId);

  @override
  Future<Project?> byId(String id) => _projects.byId(id);
}

final class _LocalProjects implements ProjectsStore {
  _LocalProjects(this._projects, this._mentions);

  final ProjectLifecycleService _projects;
  final MentionSearchService _mentions;

  @override
  Future<Chat> attach(Chat chat) => _projects.attach(chat);

  @override
  String? configuredWorkspace(Host host) => _projects.configuredWorkspace(host);

  @override
  Future<Chat> relocate(
    Chat chat, {
    String? hostId,
    String? workspace,
    bool workspaceSpecified = false,
  }) => _projects.relocate(
    chat,
    hostId: hostId,
    workspace: workspace,
    workspaceSpecified: workspaceSpecified,
  );

  @override
  Future<void> trustWorkspace(String projectId) =>
      _projects.trustWorkspace(projectId);

  @override
  Future<Project?> find({required String hostId, required String workspace}) =>
      _projects.find(hostId: hostId, workspace: workspace);

  @override
  Future<List<WorkspaceEntry>> searchMentions(String projectId, String query) =>
      _mentions.search(projectId, query);
}

final class _LocalModels implements ModelStore {
  _LocalModels(this._models, this._runtime);

  final ModelCatalogService _models;
  final ModelRuntimeSource _runtime;

  @override
  ModelCatalogState get state => _models.state;

  @override
  Stream<ModelCatalogState> watch() => _models.watch();

  @override
  Future<void> refresh() => _models.refresh();

  @override
  Future<void> remember(List<String> ids) => _models.remember(ids);

  @override
  ModelRuntimeState get runtime => _runtime.runtime;

  @override
  Stream<ModelRuntimeState> watchRuntime() => _runtime.watchRuntime();

  @override
  Future<void> refreshRuntime() => _runtime.refreshRuntime();

  @override
  Future<void> loadModel(String modelId) => _runtime.loadModel(modelId);

  @override
  Future<void> unloadModel(String modelId) => _runtime.unloadModel(modelId);
}

final class _LocalHosts implements HostStore {
  _LocalHosts(this._hosts);

  final HostRepository _hosts;

  @override
  Future<List<Host>> all() => _hosts.all();

  @override
  Stream<List<Host>> watchAll() => _hosts.watchAll();
}

final class _LocalExec implements ExecStore {
  _LocalExec(this._registry);

  final ActiveExecRegistry _registry;

  @override
  ActiveExec? find(String runId) => _registry.find(runId);

  @override
  Future<void> stop(ActiveExec exec, {required bool force}) =>
      _registry.stop(exec, force: force);

  /// Встроенному агенту отдельный lease не нужен: окно одно.
  @override
  bool get supportsRunControl => false;

  @override
  HostTerminal? terminal(
    String chatId,
    String runId, {
    RunControlState? control,
  }) {
    final exec = _registry.find(runId);
    if (exec == null || exec.chatId != chatId) return null;
    return exec.terminal;
  }

  /// Встроенный агент — одно окно: lease ему не нужен, управление всегда
  /// у текущего экрана. Удалённый сервер отдаёт реальный снимок.
  @override
  Future<RunControlState> claimControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool request = false,
  }) async => _localControl(chatId, runId);

  @override
  Future<RunControlState> releaseControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool handoffToRequester = false,
  }) async => _localControl(chatId, runId);

  RunControlState _localControl(String chatId, String runId) => RunControlState(
    runId: runId,
    chatId: chatId,
    kind: RunControlKind.terminal,
    generation: 0,
    ownedByCurrent: true,
  );
}

final class _LocalInteractions implements InteractionsStore {
  _LocalInteractions(this._broker);

  final InteractionBroker _broker;

  @override
  Stream<ApprovalRequest> get approvalRequests => _broker.approvalRequests;

  @override
  Stream<UserQuestion> get questions => _broker.questions;

  @override
  Stream<EditFileChangesRequest> get editFileChangesRequests =>
      _broker.editFileChangesRequests;

  @override
  Stream<InteractionResolution> get resolutions => _broker.resolutions;

  @override
  Stream<InteractionDraftChange> get interactionDrafts => _broker.draftChanges;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _savedDraft(
    _broker.saveQuestionDraft(
      questionId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'question_not_found',
    missingMessage: 'question $questionId is already answered',
  );

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _savedDraft(
    _broker.saveApprovalDraft(
      requestId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'approval_not_found',
    missingMessage: 'approval $requestId is already resolved',
  );

  /// Переводит доменный результат в тот же тип ошибки, что и удалённый
  /// клиент, чтобы экран не разбирал два разных протокола.
  InteractionDraft _savedDraft(
    InteractionDraftSaveResult result, {
    required String missingCode,
    required String missingMessage,
  }) => switch (result) {
    InteractionDraftSaved(:final draft) => draft,
    InteractionDraftStale() => throw const AgentApiException(
      409,
      'draft_conflict',
      'draft revision changed',
    ),
    InteractionDraftMissing() => throw AgentApiException(
      404,
      missingCode,
      missingMessage,
    ),
  };

  @override
  List<ApprovalRequest> pendingApprovals(String chatId) =>
      _broker.pendingApprovals(chatId);

  @override
  List<UserQuestion> pendingQuestions(String chatId) =>
      _broker.pendingQuestions(chatId);

  @override
  List<EditFileChangesRequest> pendingEditFileChanges(String chatId) =>
      _broker.pendingEditFileChanges(chatId);

  @override
  // Брокер — источник истины в этом процессе: перечитывать нечего.
  Future<void> refresh(String chatId) => Future<void>.value();

  @override
  Future<void> resolveApproval(String requestId, ApprovalDecision decision) {
    _broker.resolveApproval(requestId, decision);
    return Future<void>.value();
  }

  @override
  void answer(String questionId, String? text) =>
      _broker.answer(questionId, text);

  @override
  void resolveEditFileChanges(String requestId, EditFileChangesChoice choice) =>
      _broker.resolveEditFileChanges(requestId, choice);
}

final class _LocalChatSession implements ChatSessionApi {
  _LocalChatSession(this._session, this._chatId, this._undo);

  final ChatSession _session;
  final String _chatId;
  final ActionUndoService? _undo;

  @override
  bool get isRunning => _session.isRunning;

  @override
  List<QueuedPrompt> get queue => _session.queue;

  @override
  int get queueRevision => _session.queueRevision;

  @override
  TurnSnapshot get turnSnapshot => _session.turnSnapshot;

  @override
  Stream<AgentEvent> get events => _session.events;

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) => _session.submit(
    text,
    attachments: attachments,
    mentions: mentions,
    sendNow: sendNow,
    kind: kind,
    clientMessageId: clientMessageId,
  );

  @override
  Future<void> stop({String? reason}) => _session.stop(reason: reason);

  @override
  Future<void> pause({ActionOrigin? origin}) => _session.pause(origin: origin);

  @override
  Future<void> continueAfterStepLimit() => _session.continueAfterStepLimit();

  @override
  Future<void> dismissRecovery() => _session.dismissRecovery();

  @override
  Future<bool> regenerateLast() => _session.regenerateLast();

  @override
  Future<bool> promoteQueued(String itemId, {required int expectedRevision}) =>
      _session.promoteQueued(itemId, expectedRevision: expectedRevision);

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) async {
    final position = _session.queue.toList().indexWhere(
      (item) => item.id == itemId,
    );
    final item = await _session.takeQueued(
      itemId,
      expectedRevision: expectedRevision,
    );
    if (item != null && undoable) {
      await _undo?.recordQueueRemove(
        chatId: _chatId,
        item: item,
        position: position < 0 ? 0 : position,
        origin: origin,
      );
    }
    return item;
  }

  @override
  Future<bool> editUserMessage(
    String messageId,
    String newText, {
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
  }) => _session.editUserMessage(
    messageId,
    newText,
    attachments: attachments,
    mentions: mentions,
  );

  @override
  Future<void> deleteAfter(String messageId) => _session.deleteAfter(messageId);

  @override
  Future<void> restoreUnanswered() => _session.restoreUnanswered();

  @override
  Future<void> compactNow({bool force = false}) =>
      _session.compactNow(force: force);
}

/// Заглушка для тестов без runtime-сервиса.
final class _EmptyModelRuntime implements ModelRuntimeSource {
  const _EmptyModelRuntime();

  @override
  ModelRuntimeState get runtime => const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() =>
      Stream.value(const ModelRuntimeState());

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) => Future<void>.value();

  @override
  Future<void> unloadModel(String modelId) => Future<void>.value();
}
