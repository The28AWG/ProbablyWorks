part of '../remote_agent_api.dart';

/// Чаты, очередь, карточки и поиск.
///
/// Примесь не импортирует другие домены и ходит только в ядро транспорта.
mixin RemoteChatMethods on RemoteAgentCore {
  /// Может ли этот профиль выдать полное право локальным bootstrap.
  bool get canBootstrapApprovals => localBootstrapToken.isNotEmpty;

  /// Сессия текущего клиента. null — рукопожатие ещё не выполнено.
  String? get sessionId => _sessionId;

  /// Идентификатор запущенного сервера из последнего `/health` или handshake.
  String? get instanceId => _instanceId;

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
        now.difference(published) <
            RemoteAgentCore._interactionPublishInterval) {
      return;
    }
    if (previous != null &&
        now.difference(previous) <
            RemoteAgentCore._interactionPublishInterval) {
      return;
    }
    _lastInteractionPublishedAt = now;
    unawaited(_sendHeartbeat());
  }

  void setVisibleSeq(int? seq) {
    if (_disposed) return;
    if (_visibleSeqPresence && _lastVisibleSeq == seq) return;
    _visibleSeqPresence = true;
    _lastVisibleSeq = seq;
    // Перечитывать список экранов не нужно: позиция нужна только следящему
    // экрану, а он получит её в следующем снимке присутствия.
    unawaited(_sendHeartbeat());
  }

  /// Умеет ли подключённый сервер режим монитора.
  bool get supportsMonitor => _supportsMonitor;

  AgentStatus get status => _status;

  Stream<AgentStatus> get statusChanges => _statusChanges.stream;

  bool get supportsPause => _supportsPause;

  Stream<AttentionDigest> get pauseDigestDue => _pauseDigestDue.stream;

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

  Stream<ApprovalRequest> get approvals => _approvals.stream;

  Stream<UserQuestion> get questions => _questions.stream;

  Stream<InteractionDraftChange> get interactionDrafts =>
      _interactionDraftChanges.stream;

  Stream<EditFileChangesRequest> get editChanges => _editChanges.stream;

  Stream<InteractionResolution> get resolutions => _resolutions.stream;

  Stream<List<ClientSessionView>> get clientSessions =>
      _clientSessionChanges.stream;

  bool get supportsApprovalPolicy => _supportsApprovalPolicy;

  bool get supportsControl => _supportsControl;

  /// Умеет ли сервер продолжать SSE с пропущенных событий.
  ///
  /// Не часть публичного интерфейса `AgentApi`: это транспортная деталь
  /// клиента, но тесты и диагностика могут её прочитать.
  bool get supportsSseReplay => _supportsSseReplay;

  bool get canResumeStream => _canReplayAfterBreak;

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
  Stream<void> get reconnects => _reconnects.stream;

  /// Поток догнал журнал без полной сверки.
  Stream<void> get resumes => _resumes.stream;

  /// Закрывает другое подключение по fingerprint из списка экранов.
  ///
  /// Сырой `sessionId` клиенту неизвестен, поэтому маршрут принимает тот же
  /// короткий fingerprint, который отдаёт `GET /client/sessions`. Сервер
  /// отвечает `204` и для уже исчезнувшей сессии: устаревший список не должен
  /// превращать уборку в ошибку. Список перечитывается сразу, чтобы диалог
  /// обновился даже без живого SSE.
  Future<void> closeClientSession(String id) async {
    await _send('DELETE', '/client/sessions/${Uri.encodeComponent(id)}');
    await _refreshClientSessionsQuietly();
  }

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Маршрут идемпотентен. После успеха список перечитывается сразу: если SSE
  /// задержался, шапка и список экранов всё равно покажут новый выбор.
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
  Future<void> releaseControl(String deviceKey) async {
    await _send(
      'DELETE',
      '/client/devices/${Uri.encodeComponent(deviceKey)}/control',
    );
    _supportsControl = true;
    await _refreshClientSessionsQuietly();
  }

  bool get supportsWorkspace => _supportsWorkspace;

  bool get supportsSideChats => _supportsSideChats;

  /// Сервер отдаёт живой PTY и lease терминала.
  bool get supportsRunControl => _supportsRunControl;

  Stream<CompanionGrantClosed> get closedGrants => _closedGrants.stream;

  Stream<CompanionUploadReceived> get receivedUploads =>
      _receivedUploads.stream;

  /// Завершается после установки первого SSE-соединения.
  Future<void> get eventsReady => _eventsReady.future;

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

  Future<void> deleteHost(String id) async {
    await _send('DELETE', '/hosts/$id');
  }

  Future<void> testHost(Host host) async {
    await _send('POST', '/hosts/${host.id}/test', body: _hostBody(host));
  }

  Future<List<Host>> hosts() async {
    final json = await _get('/hosts');
    return [
      for (final item in (json['hosts'] as List? ?? const []))
        _host(Map<String, dynamic>.from(item as Map)),
    ];
  }

  Future<HostDirectory> browseDirectory(String hostId, {String? path}) async {
    final query = Uri(
      queryParameters: {if (path != null && path.isNotEmpty) 'path': path},
    ).query;
    final json = await _get(
      '/hosts/$hostId/files${query.isEmpty ? '' : '?$query'}',
    );
    final directory = json['directory'];
    if (directory is! Map) {
      throw const AgentApiException(
        502,
        'browse_failed',
        'host returned an invalid directory',
      );
    }
    return HostDirectory.fromJson(Map<String, dynamic>.from(directory));
  }

  Stream<List<Chat>> watchChats() =>
      _watchStateList(load: chats, relevant: (area) => area == 'chats');

  Stream<List<Host>> watchHosts() =>
      _watchStateList(load: hosts, relevant: (area) => area == 'hosts');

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

  Future<Chat> createChat(String hostId) async {
    final json = await _send('POST', '/chats', body: {'hostId': hostId});
    final map = Map<String, dynamic>.from(json as Map);
    final chat = _chat(map);
    _trackChatState(chat.id, map);
    return chat;
  }

  Future<void> saveChat(Chat chat) async {
    await _send('PUT', '/chats/${chat.id}', body: _chatBody(chat));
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

  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) =>
      chatStore.markRead(chatId, seq: seq, expectedRevision: expectedRevision);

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

  // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  Future<List<ChatMessage>> messages(String chatId) async {
    final json = await _get('/chats/$chatId/messages');
    return [
      for (final item in (json['messages'] as List? ?? const []))
        _message(Map<String, dynamic>.from(item as Map)),
    ];
  }

  Future<List<ToolRun>> runs(String chatId) async {
    final json = await _get('/chats/$chatId/runs');
    return [
      for (final item in (json['runs'] as List? ?? const []))
        _run(Map<String, dynamic>.from(item as Map)),
    ];
  }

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

  Future<void> openChat(String chatId) async {
    await _send('PUT', '/chats/$chatId/presence');
    await _trySyncSession(chatId);
    await _loadGlobalSettings();
    await _loadChatState(chatId);
    await _loadModels();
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

  Future<void> stop(
    String chatId, {
    String? reason,
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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
  Future<void> pause(String chatId, {ActionOrigin? origin}) async {
    await _send('POST', '/chats/$chatId/turn/pause');
  }

  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async {
    await _syncCardsFromServer(chatId);
    return pendingApprovalsSync(chatId);
  }

  Future<List<UserQuestion>> pendingQuestions(String chatId) async {
    await _syncCardsFromServer(chatId);
    return pendingQuestionsSync(chatId);
  }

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

  Future<void> resumeAfterRestart() => Future<void>.value();

  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  Future<void> saveDenylist(
    List<String> patterns, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/denylist', body: {'denylist': patterns});
    _publishSettings({'denylist': patterns});
  }

  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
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

  // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
  Future<void> saveLimits(AppLimits limits, {ActionOrigin? origin}) async {
    final json = limits.toMap();
    await _send('PUT', '/settings/limits', body: {'limits': json});
    _publishSettings({'limits': json});
  }

  Stream<McpServerState> watchStates() async* {
    final snapshot = _mcpSnapshot;
    if (snapshot != null) yield* Stream.fromIterable(snapshot.states.values);
    yield* _mcpStateChanges.stream;
  }

  Future<void> ensureReady() async {
    await _send('POST', '/mcp/ready');
  }

  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
    await _send(
      'PUT',
      '/mcp/servers/${server.id}',
      body: {...mcpServerToJson(server), 'expectedRevision': ?expectedRevision},
    );
  }

  Future<void> restart(McpServerConfig server) async {
    await _send('POST', '/mcp/servers/${server.id}/restart');
  }

  Future<void> refreshTools(McpServerConfig server) async {
    await _send('POST', '/mcp/servers/${server.id}/tools/refresh');
  }

  Future<McpImportResult> importConfig() async {
    final json = await _send('POST', '/mcp/import', body: const {});
    return mcpImportFromJson(Map<String, dynamic>.from(json as Map));
  }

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

  Future<String> exportConfig() async {
    final json = await _get('/mcp/export');
    return '${json['text'] ?? ''}';
  }

  Future<Set<String>> missingDependencies(String id) async {
    final json = await _get('/plugins/$id/missing-dependencies');
    return _ids(json);
  }

  Future<Set<String>> dependents(String id) async {
    final json = await _get('/plugins/$id/dependents');
    return _ids(json);
  }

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

  Future<void> refresh() async {
    await _send('POST', '/plugins/refresh');
  }

  Future<SecurityReport> run({
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
    SecurityRunMode mode = SecurityRunMode.gui,
  }) async => securityReportFromJson(await _get('/security/audit'));

  Future<Project?> find({required String hostId, required String workspace}) =>
      projects.find(hostId: hostId, workspace: workspace);

  Future<List<WorkspaceEntry>> searchMentions(String projectId, String query) =>
      projects.searchMentions(projectId, query);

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

  Stream<ProjectMemory?> watchMemory(String projectId) => _watchStateList(
    load: () async {
      final json = await _get('/projects/$projectId/memory');
      final item = json['memory'];
      return item is Map ? _memory(Map<String, dynamic>.from(item)) : null;
    },
    relevant: _projectListChanged,
  );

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

  Future<void> deleteProject(String id) async {
    await _send('DELETE', '/projects/$id');
  }

  Future<void> reviseMemory(String projectId, String instruction) async {
    await _send(
      'POST',
      '/projects/$projectId/memory',
      body: {'instruction': instruction},
    );
  }

  Future<void> savePolicyProfile(PolicyProfile profile) async {
    await _send(
      'PUT',
      '/policy-profiles/${profile.id}',
      body: _policyBody(profile),
    );
  }

  Future<void> deletePolicyProfile(String id) async {
    await _send('DELETE', '/policy-profiles/$id');
  }

  Future<List<String>> readDenylist() async {
    await _loadGlobalSettings();
    return [
      for (final item in (_globalSettings?['denylist'] as List? ?? const []))
        if (item is String) item,
    ];
  }

  Future<SecurityProfile> readSecurityProfile() async {
    await _loadGlobalSettings();
    final raw = _globalSettings?['securityProfile'];
    return raw is String
        ? SecurityProfile.decode(raw)
        : const SecurityProfile();
  }

  bool _projectListChanged(String area) => area == 'projects';

  Future<DataUsage> usage() async =>
      DataUsage.fromJson(await _get('/data/usage'));

  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    final json = await _send(
      'POST',
      '/data/history/clear',
      body: {'olderThanDays': ?olderThanDays},
    );
    return HistoryClearResult.fromJson(_asMap(json));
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
    request.headers[RemoteAgentCore._clientSessionHeader] = session;
    request.headers['x-request-id'] = RemoteAgentCore._uuid.v4();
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
