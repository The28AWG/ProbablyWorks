part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд и фейки общие.

final class _FakeDevicePushStore implements DevicePushStore {
  final registrations = <String, DevicePushRegistration>{};
  final tokens = <String, String>{};

  @override
  Future<List<DevicePushRegistration>> list() async =>
      registrations.values.toList();

  @override
  Future<DevicePushRegistration?> get(String deviceId) async =>
      registrations[deviceId];

  @override
  Future<DevicePushRegistration> registerToken({
    required String deviceId,
    required String token,
    required String platform,
    int? utcOffsetMinutes,
    required DateTime at,
  }) async {
    final existing = registrations[deviceId];
    final registration = DevicePushRegistration(
      deviceId: deviceId,
      policy: existing?.policy ?? DevicePushPolicy.all,
      quietHours: DeviceQuietHours(
        enabled: existing?.quietHours.enabled ?? false,
        startMinutes: existing?.quietHours.startMinutes ?? 22 * 60,
        endMinutes: existing?.quietHours.endMinutes ?? 8 * 60,
        utcOffsetMinutes:
            utcOffsetMinutes ?? existing?.quietHours.utcOffsetMinutes ?? 0,
      ),
      hasToken: true,
      revision: (existing?.revision ?? 0) + 1,
      platform: platform.isEmpty ? (existing?.platform ?? '') : platform,
      tokenUpdatedAt: at,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    tokens[deviceId] = token;
    return registration;
  }

  @override
  Future<DevicePushRegistration> savePreferences({
    required String deviceId,
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    required DateTime at,
    int? expectedRevision,
  }) async {
    final existing = registrations[deviceId];
    if (expectedRevision != null &&
        expectedRevision != (existing?.revision ?? 0)) {
      throw const AgentApiException(
        409,
        'device_push_conflict',
        'device push settings were changed by another client',
      );
    }
    final registration = DevicePushRegistration(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      hasToken: existing?.hasToken ?? false,
      revision: (existing?.revision ?? 0) + 1,
      platform: existing?.platform ?? '',
      tokenUpdatedAt: existing?.tokenUpdatedAt,
      revokedAt: existing?.revokedAt,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    return registration;
  }

  @override
  Future<DevicePushRegistration?> revokeToken({
    required String deviceId,
    required DateTime at,
  }) async {
    final existing = registrations[deviceId];
    if (existing == null) return null;
    final registration = existing.copyWith(
      hasToken: false,
      revision: existing.revision + 1,
      revokedAt: at,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    tokens.remove(deviceId);
    return registration;
  }

  @override
  Future<List<DevicePushTarget>> targets() async => [
    for (final entry in registrations.entries)
      if (entry.value.hasToken && tokens[entry.key] != null)
        DevicePushTarget(registration: entry.value, token: tokens[entry.key]!),
  ];

  @override
  Future<String?> tokenFor(String deviceId) async => tokens[deviceId];
}

/// API адресного push в памяти: сервер проверяет маршруты и конфликты.
final class _FakeDevicePushApi implements DevicePushApi {
  _FakeDevicePushApi(this.store);

  final _FakeDevicePushStore store;
  final testedDevices = <String>[];

  @override
  bool get supportsDevicePush => true;

  @override
  Future<DevicePushRegistration?> devicePush(String deviceId) =>
      store.get(deviceId);

  @override
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    await store.registerToken(
      deviceId: deviceId,
      token: token,
      platform: platform,
      utcOffsetMinutes: utcOffsetMinutes,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    await store.savePreferences(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      expectedRevision: expectedRevision,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> revokeDevicePushToken(String deviceId) async {
    await store.revokeToken(
      deviceId: deviceId,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> testDevicePush(String deviceId) async {
    if (await store.tokenFor(deviceId) == null) {
      throw const AgentApiException(
        409,
        'device_push_not_configured',
        'device push token is not registered',
      );
    }
    testedDevices.add(deviceId);
  }
}

/// Реестр устройств в памяти: тесты сервера не поднимают SQLite.
final class _FakeClientDeviceStore implements ClientDeviceStore {
  final devices = <String, ClientDevice>{};
  final credentials = <String, String>{};
  DeviceTrustConfig config = const DeviceTrustConfig();
  var recoveryHash = '';

  /// Имитирует сбой хранилища при проверке ключа.
  var failVerify = false;

  @override
  Future<List<ClientDevice>> list() async => devices.values.toList();

  @override
  Future<ClientDevice> recordSeen({
    required String id,
    required String name,
    required String platform,
    required String app,
    required String appVersion,
    required DateTime lastSeenAt,
    DeviceCapabilities? capabilities,
    int? capabilitiesRevision,
  }) async {
    final existing = devices[id];
    final fallback = ClientDevice.fallbackName(app: app, platform: platform);
    final headerName = ClientDevice.sanitizeName(name);
    final String nextName;
    if (existing != null && existing.nameCustom) {
      nextName = existing.name;
    } else if (headerName.isNotEmpty) {
      nextName = headerName;
    } else if (existing != null && existing.name.isNotEmpty) {
      nextName = existing.name;
    } else {
      nextName = fallback;
    }
    final device = ClientDevice(
      id: id,
      name: nextName,
      nameCustom: existing?.nameCustom ?? false,
      platform: platform,
      app: app,
      appVersion: appVersion,
      firstSeenAt: existing?.firstSeenAt ?? lastSeenAt,
      lastSeenAt: existing != null && existing.lastSeenAt.isAfter(lastSeenAt)
          ? existing.lastSeenAt
          : lastSeenAt,
      capabilities:
          capabilities != null &&
              capabilitiesRevision != null &&
              capabilitiesRevision < (existing?.capabilitiesRevision ?? 0)
          ? existing?.capabilities
          : capabilities ?? existing?.capabilities,
      capabilitiesRevision:
          capabilities != null &&
              capabilitiesRevision != null &&
              capabilitiesRevision > (existing?.capabilitiesRevision ?? 0)
          ? capabilitiesRevision
          : existing?.capabilitiesRevision ?? 0,
      approvalPolicy: existing?.approvalPolicy ?? DeviceApprovalPolicy.none,
      approvalPolicyRevision: existing?.approvalPolicyRevision ?? 0,
      trusted: existing?.trusted ?? false,
      trustedAt: existing?.trustedAt,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> updateCapabilities({
    required String id,
    required DeviceCapabilities capabilities,
    required int revision,
    required DateTime at,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    if (revision <= existing.capabilitiesRevision) return existing;
    final updated = existing.copyWith(
      capabilities: capabilities,
      capabilitiesRevision: revision,
      lastSeenAt: at.isAfter(existing.lastSeenAt) ? at : existing.lastSeenAt,
    );
    devices[id] = updated;
    return updated;
  }

  @override
  Future<ClientDevice?> rename(String id, String name) async {
    final existing = devices[id];
    if (existing == null) return null;
    final renamed = ClientDevice(
      id: existing.id,
      name: ClientDevice.sanitizeName(name),
      nameCustom: true,
      platform: existing.platform,
      app: existing.app,
      appVersion: existing.appVersion,
      firstSeenAt: existing.firstSeenAt,
      lastSeenAt: existing.lastSeenAt,
      capabilities: existing.capabilities,
      capabilitiesRevision: existing.capabilitiesRevision,
      approvalPolicy: existing.approvalPolicy,
      approvalPolicyRevision: existing.approvalPolicyRevision,
      trusted: existing.trusted,
      trustedAt: existing.trustedAt,
    );
    devices[id] = renamed;
    return renamed;
  }

  @override
  Future<void> touch(String id, DateTime lastSeenAt) async {
    final existing = devices[id];
    if (existing == null || existing.lastSeenAt.isAfter(lastSeenAt)) return;
    devices[id] = ClientDevice(
      id: existing.id,
      name: existing.name,
      nameCustom: existing.nameCustom,
      platform: existing.platform,
      app: existing.app,
      appVersion: existing.appVersion,
      firstSeenAt: existing.firstSeenAt,
      lastSeenAt: lastSeenAt,
      capabilities: existing.capabilities,
      capabilitiesRevision: existing.capabilitiesRevision,
      approvalPolicy: existing.approvalPolicy,
      approvalPolicyRevision: existing.approvalPolicyRevision,
      trusted: existing.trusted,
      trustedAt: existing.trustedAt,
    );
  }

  @override
  Future<ClientDevice?> setTrust({
    required String id,
    required String credentialHash,
    required DateTime at,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    credentials[id] = credentialHash;
    final device = existing.copyWith(
      trusted: true,
      trustedAt: at,
      approvalPolicy: DeviceApprovalPolicy.safe,
      approvalPolicyRevision: existing.approvalPolicyRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> setApprovalPolicy({
    required String id,
    required DeviceApprovalPolicy policy,
    required int expectedRevision,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    if (existing.approvalPolicyRevision != expectedRevision) {
      throw DeviceApprovalPolicyRevisionConflict(
        existing.approvalPolicyRevision,
      );
    }
    final device = existing.copyWith(
      approvalPolicy: policy,
      approvalPolicyRevision: expectedRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> revokeTrust(String id) async {
    final existing = devices[id];
    if (existing == null) return null;
    credentials.remove(id);
    final device = existing.copyWith(
      trusted: false,
      approvalPolicy: DeviceApprovalPolicy.none,
      approvalPolicyRevision: existing.approvalPolicyRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<bool> verifyTrust(String id, String credentialHash) async {
    if (failVerify) throw StateError('device store is busy');
    return credentials[id] == credentialHash;
  }

  @override
  Future<bool> isTrusted(String id) async => devices[id]?.trusted ?? false;

  @override
  Future<bool> hasTrustedDevices({String? exceptId}) async =>
      devices.values.any((device) => device.trusted && device.id != exceptId);

  @override
  Future<DeviceTrustConfig> trustConfig() async => config;

  @override
  Future<DeviceTrustConfig> setTrustRequired({
    required bool required,
    int? expectedRevision,
    String? recoveryHash,
    bool clearRecovery = false,
  }) async {
    if (expectedRevision != null && expectedRevision != config.revision) {
      throw DeviceTrustRevisionConflict(config.revision);
    }
    if (clearRecovery) {
      this.recoveryHash = '';
    } else if (recoveryHash != null) {
      this.recoveryHash = recoveryHash;
    }
    config = DeviceTrustConfig(
      required: required,
      revision: config.revision + 1,
      recoveryKeySet: this.recoveryHash.isNotEmpty,
    );
    return config;
  }

  @override
  Future<bool> hasRecoveryKey() async => recoveryHash.isNotEmpty;

  @override
  Future<bool> verifyRecoveryKey(String hash) async =>
      recoveryHash.isNotEmpty && recoveryHash == hash;
}

/// Сопрягает устройство с сервером и возвращает выданный секрет.
///
/// Код открывается из уже действующей сессии, а гасится заголовками нового
/// устройства: так же поступает настоящий клиент.
Future<String> _pairDevice(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required Map<String, String> deviceHeaders,
}) async {
  final (startStatus, startBody) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/pairing/start',
    token: token,
    session: session,
  );
  expect(startStatus, HttpStatus.ok);
  final code = (jsonDecode(startBody) as Map)['code'] as String;
  final (claimStatus, claimBody) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/pairing/claim',
    token: token,
    headers: deviceHeaders,
    body: {'code': code},
  );
  expect(claimStatus, HttpStatus.ok);
  return (jsonDecode(claimBody) as Map)['deviceToken'] as String;
}

/// Сопрягает текущее устройство без кода и возвращает выданный секрет.
Future<String> _pairSelf(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required Map<String, String> deviceHeaders,
}) async {
  final (status, body) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/devices/self/pair',
    token: token,
    session: session,
    headers: deviceHeaders,
  );
  expect(status, HttpStatus.ok);
  return (jsonDecode(body) as Map)['deviceToken'] as String;
}

/// Меняет политику подтверждений устройства через отдельный маршрут.
Future<(int, String)> _setApprovalPolicy(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required String deviceId,
  required DeviceApprovalPolicy policy,
  required int expectedRevision,
  bool bootstrap = false,
  String? localToken = _localBootstrapToken,
}) => _request(
  client,
  base,
  'PUT',
  '/api/v1/client/devices/$deviceId/approval-policy',
  token: token,
  session: session,
  body: {
    'approvalPolicy': policy.wireName,
    'expectedRevision': expectedRevision,
    if (bootstrap) 'bootstrap': true,
    if (bootstrap && localToken != null) 'localToken': localToken,
  },
);

/// Ждёт в SSE-потоке событие [name] и возвращает его `data`.
///
/// Поток живой: между событиями приходят ping-комментарии и чужие события,
/// поэтому пропускать нужно всё, что не совпало с именем.
Future<Map<String, dynamic>> _waitSseEvent(
  StreamIterator<String> lines,
  String name,
) async {
  String? current;
  while (await lines.moveNext()) {
    final line = lines.current;
    if (line.startsWith('event:')) {
      current = line.replaceFirst('event:', '').trim();
    } else if (line.startsWith('data:') && current != null) {
      final data = Map<String, dynamic>.from(
        jsonDecode(line.replaceFirst('data:', '').trim()) as Map,
      );
      if (current == name) return data;
    }
  }
  fail('SSE закрылся до события $name');
}

Future<(int, String)> _request(
  HttpClient client,
  String base,
  String method,
  String path, {
  String? token,
  String? session,
  Map<String, String>? headers,
  Object? body,
  String? rawBody,
}) async {
  final request = await client.openUrl(method, Uri.parse('$base$path'));
  if (token != null) {
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (session != null) {
    request.headers.set('x-client-session', session);
  }
  for (final entry in headers?.entries ?? const <MapEntry<String, String>>[]) {
    request.headers.set(entry.key, entry.value);
  }
  if (body != null) {
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
  }
  if (rawBody != null) {
    // Нужно для тел, которые jsonEncode не воспроизводит, например 1e400:
    // бесконечность нельзя закодировать, но её понимает разбор на сервере.
    request.headers.contentType = ContentType.json;
    request.write(rawBody);
  }
  final response = await request.close();
  return (response.statusCode, await utf8.decoder.bind(response).join());
}

final class _FakeBackend
    implements
        AgentApi,
        InteractionEventsApi,
        ApprovalLookupApi,
        InteractionLookupApi,
        AttentionApi,
        AttentionDigestApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        SideChatsApi,
        UndoApi {
  final _events = StreamController<AgentEvent>.broadcast();
  final _approvals = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editChanges = StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _interactionDrafts =
      StreamController<InteractionDraftChange>.broadcast();
  final _attention = StreamController<AttentionSnapshot>.broadcast();
  final _attentionDue = StreamController<String>.broadcast();
  final _pauseDigest = StreamController<AttentionDigest>.broadcast();
  final _undo = StreamController<List<ActionUndo>>.broadcast();
  final undoActions = <ActionUndo>[];
  AttentionSnapshot attentionValue = AttentionSnapshot.empty;
  AttentionDigest digestValue = AttentionDigest.empty;
  final dismissedAttention = <String>[];
  final snoozed = <(String, DateTime)>[];
  final unsnoozed = <String>[];
  final paused = <(DateTime, NotificationPauseReason)>[];
  var resumed = 0;
  final sent = <(String, String, bool)>[];
  final sentKinds = <QueuedPromptKind>[];
  final sentAttachments = <List<AttachmentRef>>[];
  final clientMessageIds = <String?>[];
  final decisions = <ApprovalAction>[];
  final approvalsById = <String, ApprovalRequest>{};
  final questionsById = <String, UserQuestion>{};
  final editChangesById = <String, EditFileChangesRequest>{};
  final answers = <String?>[];
  int pendingTasks = 0;
  bool? copiedPendingTasks;
  String? forkedUntilMessageId;
  String? sideChatMessageId;
  String? sideChatTitle;
  String? updatedTitle;
  String? updatedModel;
  PolicyMode? updatedPolicy;
  String? updatedWorkspace;
  String? savedChatId;
  String? savedChatTitle;
  final choices = <EditFileChangesChoice>[];
  final sentOrigins = <ActionOrigin?>[];
  final stopOrigins = <ActionOrigin?>[];
  final decisionOrigins = <ActionOrigin?>[];
  final answerOrigins = <ActionOrigin?>[];
  final choiceOrigins = <ActionOrigin?>[];
  var opened = 0;
  var stopped = 0;
  List<String> deletedChatIds = const [];
  final searchQueries = <SearchQuery>[];
  var lastReadSeq = 0;
  var readRevision = 0;
  var lastMessageSeq = 3;
  var unreadCount = 2;

  /// Хук для проверки порядка событий: вызывается внутри `updateChat`.
  void Function()? onUpdateChat;
  Completer<void>? chatsGate;
  Completer<void>? chatsStarted;
  Object? chatsError;

  final _chat = Chat(
    id: 'c1',
    hostId: 'local',
    title: 'Test chat',
    createdAt: DateTime(2026, 11, 11),
    updatedAt: DateTime(2026, 11, 11),
  );

  Chat get _chatWithRead => _chat.copyWith(
    lastReadSeq: lastReadSeq,
    readRevision: readRevision,
    lastMessageSeq: lastMessageSeq,
    unreadCount: unreadCount,
  );

  void emit(Object event) {
    switch (event) {
      case AgentEvent value:
        _events.add(value);
      case ApprovalRequest value:
        approvalsById[value.id] = value;
        _approvals.add(value);
      case UserQuestion value:
        questionsById[value.id] = value;
        _questions.add(value);
      case EditFileChangesRequest value:
        editChangesById[value.id] = value;
        _editChanges.add(value);
      case InteractionResolution value:
        _resolutions.add(value);
    }
  }

  Future<void> dispose() async {
    await _events.close();
    await _approvals.close();
    await _questions.close();
    await _editChanges.close();
    await _resolutions.close();
    await _interactionDrafts.close();
    await _attention.close();
    await _attentionDue.close();
    await _pauseDigest.close();
    await _undo.close();
  }

  @override
  Future<AttentionSnapshot> attention() async => attentionValue;

  @override
  Future<AttentionDigest> attentionDigest() async => digestValue;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _attention.stream;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    dismissedAttention.add(chatId);
  }

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) async {
    snoozed.add((chatId, until));
  }

  @override
  Future<void> unsnoozeAttention(String chatId) async {
    unsnoozed.add(chatId);
  }

  @override
  bool get supportsSnooze => true;

  @override
  Stream<String> get attentionDue => _attentionDue.stream;

  void emitDue(String chatId) => _attentionDue.add(chatId);

  @override
  bool get supportsPause => true;

  @override
  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async => paused.add((until, reason));

  @override
  Future<void> resumeNotifications() async => resumed++;

  @override
  Stream<AttentionDigest> get pauseDigestDue => _pauseDigest.stream;

  void emitPauseDigest(AttentionDigest digest) => _pauseDigest.add(digest);

  void emitInteractionDraft(InteractionDraftChange change) =>
      _interactionDrafts.add(change);

  /// Публикует снимок входящих так же, как это делает живой сервис.
  void emitAttention(AttentionSnapshot snapshot) {
    attentionValue = snapshot;
    _attention.add(snapshot);
  }

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream<AgentStatus>.empty();

  @override
  Future<bool> checkConnection() async => true;

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  Stream<List<Chat>> watchChats() => Stream.value([_chat]);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(const []);

  @override
  Future<List<Host>> hosts() async => [
    Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      systemLabel: 'Ubuntu 24.04.1 LTS',
      createdAt: DateTime(2026, 11, 11),
      updatedAt: DateTime(2026, 11, 11),
      lastCheckAt: DateTime(2026, 11, 11, 12, 30),
      lastLatencyMs: 12,
    ),
  ];

  @override
  Future<List<Chat>> chats() async {
    if (chatsStarted != null && !chatsStarted!.isCompleted) {
      chatsStarted!.complete();
    }
    final gate = chatsGate;
    if (gate != null) await gate.future;
    final error = chatsError;
    if (error != null) throw error;
    return [_chatWithRead];
  }

  @override
  Future<List<SearchHit>> search(SearchQuery query) async {
    searchQueries.add(query);
    return const [
      SearchHit(
        kind: SearchHitKind.message,
        title: 'alpha result',
        chatId: 'c1',
        chatTitle: 'Test chat',
        projectId: 'p1',
        messageId: 'm1',
        seq: 3,
        snippet: 'alpha result',
        score: 0.9,
      ),
    ];
  }

  @override
  Future<void> saveChat(Chat chat) async {
    savedChatId = chat.id;
    savedChatTitle = chat.title;
  }

  @override
  Future<void> renameChat(String chatId, String title) => Future<void>.value();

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
    onUpdateChat?.call();
    updatedTitle = title;
    updatedModel = model;
    updatedPolicy = policyMode;
    updatedWorkspace = workspace;
  }

  @override
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  }) async {
    copiedPendingTasks = copyPendingTasks;
    forkedUntilMessageId = untilMessageId;
    return _chat;
  }

  String? countsUntilMessageId;

  @override
  Future<int> pendingScheduledTasks(
    String chatId, {
    String? untilMessageId,
  }) async {
    countsUntilMessageId = untilMessageId;
    return pendingTasks;
  }

  @override
  bool get supportsSideChats => true;

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async {
    sideChatMessageId = messageId;
    sideChatTitle = title;
    return _chat.copyWith(
      id: 'side1',
      kind: ChatKind.side,
      parentChatId: chatId,
      rootChatId: chatId,
      depth: 1,
      originMessageId: messageId,
      title: title ?? _chat.title,
    );
  }

  @override
  Future<List<Chat>> sideChats(String chatId) async => [
    _chat.copyWith(
      id: 'side1',
      kind: ChatKind.side,
      parentChatId: chatId,
      rootChatId: chatId,
      depth: 1,
      originMessageId: 'a1',
      title: 'Side',
    ),
  ];

  @override
  bool get supportsUndo => true;

  @override
  Stream<List<ActionUndo>> get undoChanges => _undo.stream;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async =>
      List<ActionUndo>.unmodifiable(undoActions);

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    undoActions.removeWhere((action) => action.id == id);
    _undo.add(List<ActionUndo>.of(undoActions));
  }

  @override
  Future<List<String>> deleteChat(
    String chatId, {
    ActionOrigin? origin,
  }) async => deletedChatIds.isEmpty ? [chatId] : deletedChatIds;

  @override
  Future<Chat> createChat(String hostId) async {
    if (hostId != 'local') {
      throw AgentApiException(404, 'host_not_found', 'host $hostId not found');
    }
    return Chat(
      id: 'c2',
      hostId: hostId,
      title: '',
      createdAt: DateTime(2026, 11, 11),
      updatedAt: DateTime(2026, 11, 11),
    );
  }

  @override
  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
    if (chatId != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $chatId not found');
    }
    if (expectedRevision != null && expectedRevision != readRevision) {
      throw const AgentApiException(
        409,
        'read_conflict',
        'read cursor revision changed',
      );
    }
    final target = seq > lastMessageSeq ? lastMessageSeq : seq;
    if (target > lastReadSeq) {
      lastReadSeq = target;
      unreadCount = 0;
      readRevision++;
    }
    return _chatWithRead;
  }

  @override
  Future<Chat?> chat(String id) async {
    if (id == 'c1') return _chatWithRead;
    if (id == 'c2') {
      return Chat(
        id: 'c2',
        hostId: 'local',
        title: 'Review the build',
        createdAt: DateTime(2026, 11, 11),
        updatedAt: DateTime(2026, 11, 11),
      );
    }
    return null;
  }

  @override
  Future<List<ChatMessage>> messages(String id) async {
    if (id != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $id not found');
    }
    return [
      ChatMessage(
        id: 'm1',
        chatId: id,
        seq: 1,
        role: MessageRole.user,
        createdAt: DateTime(2026, 11, 11),
        text: 'hello',
      ),
    ];
  }

  @override
  Future<List<ToolRun>> runs(String id) async {
    if (id != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $id not found');
    }
    return const [];
  }

  @override
  Future<void> openChat(String id) async {
    opened++;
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
    ActionOrigin? origin,
  }) async {
    sent.add((chatId, text, sendNow));
    sentAttachments.add(attachments);
    clientMessageIds.add(clientMessageId);
    sentOrigins.add(origin);
    sentKinds.add(kind);
  }

  @override
  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    stopped++;
    stopOrigins.add(origin);
  }

  @override
  Future<void> pause(String chatId, {ActionOrigin? origin}) =>
      Future<void>.value();

  @override
  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    decisions.add(action);
    decisionOrigins.add(origin);
  }

  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) async {
    answers.add(text);
    answerOrigins.add(origin);
  }

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) async {
    choices.add(choice);
    choiceOrigins.add(origin);
  }

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async => const [
    ApprovalRequest(
      id: 'a1',
      chatId: 'c1',
      toolName: 'run_command',
      summary: 'ls',
      reason: 'ask',
      diff: '@@ -1 +1 @@\n-old\n+new',
    ),
  ];

  @override
  ApprovalRequest? pendingApproval(String id) => approvalsById[id];

  @override
  UserQuestion? pendingQuestion(String id) => questionsById[id];

  @override
  EditFileChangesRequest? pendingEditFileChangesRequest(String id) =>
      editChangesById[id];

  @override
  Future<List<UserQuestion>> pendingQuestions(String chatId) async => const [
    UserQuestion(id: 'q1', chatId: 'c1', text: 'continue?'),
  ];

  @override
  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async => const [];

  @override
  Future<void> resumeAfterRestart() => Future<void>.value();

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
  Stream<InteractionDraftChange> get interactionDrafts =>
      _interactionDrafts.stream;
}

final class _FakeSecurityAudit implements SecurityAuditApi {
  SecurityRunMode? mode;

  @override
  Future<SecurityReport> run({
    SecurityRunMode mode = SecurityRunMode.gui,
  }) async {
    this.mode = mode;
    return SecurityReport(
      generatedAt: DateTime.utc(2026, 11, 12, 10, 0),
      mode: mode,
      platform: 'test',
      status: SecurityStatus.baseline,
      findings: const [
        SecurityFinding(
          code: SecurityFindingCode.headlessApi,
          severity: SecuritySeverity.info,
        ),
      ],
    );
  }
}

final class _FakePlugins implements PluginApi {
  var busy = false;
  Set<String>? lastIds;
  bool? lastEnabled;
  Map<String, Object?>? savedSettings;

  @override
  Future<PluginSnapshot> pluginSnapshot() async => const PluginSnapshot(
    plugins: [
      PluginDescriptor(id: 'first', dependsOn: {}, defaultEnabled: false),
      PluginDescriptor(
        id: 'second',
        dependsOn: {'first'},
        defaultEnabled: false,
      ),
    ],
    enabled: {'first'},
  );

  @override
  Future<Set<String>> missingDependencies(String id) async =>
      id == 'second' ? {'first'} : {};

  @override
  Future<Set<String>> dependents(String id) async =>
      id == 'first' ? {'second'} : {};

  @override
  Future<void> setEnabled(
    Set<String> ids, {
    required bool enabled,
    int? expectedRevision,
  }) async {
    if (busy) {
      throw const AgentApiException(
        409,
        'agent_busy',
        'cannot change plugins while the agent is running',
      );
    }
    lastIds = ids;
    lastEnabled = enabled;
  }

  @override
  plugins.PluginSettings settingsFor(String id) => _FakePluginSettings(this);

  @override
  Future<void> refresh() => Future<void>.value();
}

final class _FakePluginSettings implements plugins.PluginSettings {
  _FakePluginSettings(this._api);

  final _FakePlugins _api;

  @override
  Future<Map<String, Object?>> read() async => {'version': 1};

  @override
  Future<void> save(Map<String, Object?> value) async {
    _api.savedSettings = value;
  }

  @override
  Future<bool> hasSecret(String name) async => false;

  @override
  Future<void> writeSecret(String name, String? value) => Future<void>.value();
}

final class _FakePush implements PushApi {
  PushSettings? saved;
  String? token;
  var tested = false;
  var busy = false;

  @override
  Future<PushSettings> pushSettings() async => const PushSettings();

  @override
  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    saved = settings;
    this.token = token;
  }

  @override
  Future<void> testPush() async {
    if (busy) {
      throw const AgentApiException(
        409,
        'push_not_configured',
        'configure push relay URL and token first',
      );
    }
    tested = true;
  }
}

/// ChatApi с живым брокером: маршруты черновиков карточек не требуют
/// остальных возможностей чата.
final class _InteractionChatApi implements ChatApi {
  _InteractionChatApi(this.broker);

  @override
  final InteractionsStore broker;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is used only for card draft routes');
}

/// Минимальный адаптер брокера для HTTP-теста.
final class _BrokerInteractions implements InteractionsStore {
  _BrokerInteractions(this.broker);

  final InteractionBroker broker;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _saved(
    broker.saveQuestionDraft(
      questionId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'question_not_found',
  );

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _saved(
    broker.saveApprovalDraft(
      requestId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'approval_not_found',
  );

  InteractionDraft _saved(
    InteractionDraftSaveResult result, {
    required String missingCode,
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
      'card is already closed',
    ),
  };

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('only card draft methods are used');
}

final class _FakeDraftChatApi implements ChatApi {
  _FakeDraftChatApi(this.store);

  final _FakeDraftStore store;

  @override
  ChatStore get chatStore => store;

  @override
  Future<AppLimits> limits() async => AppLimits.defaults;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in draft tests');
}

/// ChatApi только с очередью: HTTP-маршруты очереди не ходят в остальные методы.
final class _FakeQueueChatApi implements ChatApi {
  _FakeQueueChatApi(this.queueSession);

  final _FakeQueueSession queueSession;

  @override
  ChatSessionApi session(String chatId) => queueSession;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is used only for queue routes');
}

/// Очередь с ревизией: проверяет, что маршрут передаёт id и ожидаемую ревизию.
final class _FakeQueueSession implements ChatSessionApi {
  final items = <QueuedPrompt>[
    const QueuedPrompt.user('a', id: 'q1'),
    const QueuedPrompt.user('b', id: 'q2'),
    const QueuedPrompt.user('c', id: 'q3'),
  ];
  var revision = 3;
  var pauseRequests = 0;
  final pauseOrigins = <ActionOrigin?>[];

  /// Идёт ли ход: пауза без хода не принимается.
  var running = false;
  var _pauseRequested = false;

  @override
  bool get isRunning => running;

  @override
  TurnSnapshot get turnSnapshot =>
      TurnSnapshot(pauseRequested: _pauseRequested);

  @override
  List<QueuedPrompt> get queue => List.unmodifiable(items);

  @override
  int get queueRevision => revision;

  @override
  Future<void> pause({ActionOrigin? origin}) async {
    pauseRequests++;
    pauseOrigins.add(origin);
    if (running) _pauseRequested = true;
  }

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
    return items.removeAt(index);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('only queue methods are used in queue tests');
}

final class _FakeDraftStore implements ChatStore, DraftCrdtPersistence {
  var revision = 0;
  var crdtRevision = 0;
  var crdt = DraftCrdtState.empty();
  final drafts = <String, ChatDraft>{};
  Map<String, ChatDraft> edits = {};

  /// Черновик основного чата. Остальные цели deposit проверяются через
  /// [draftFor]: один и тот же store обслуживает несколько чатов.
  ChatDraft? get draft => drafts['c1'];

  set draft(ChatDraft? value) {
    if (value == null) {
      drafts.remove('c1');
    } else {
      drafts['c1'] = value;
    }
  }

  ChatDraft draftFor(String chatId) => drafts[chatId] ?? ChatDraft.empty;

  @override
  Future<Chat?> chat(String id) async => Chat(
    id: id,
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime.utc(2026, 11, 11),
    updatedAt: DateTime.utc(2026, 11, 11),
    draft: draftFor(id),
    messageEdits: edits,
    draftRevision: revision,
    draftCrdtRevision: crdtRevision,
    draftCrdt: crdt,
  );

  @override
  Future<List<ChatMessage>> messages(String id) async => const [];

  @override
  Future<List<ToolRun>> toolRunsForChat(String id) async => const [];

  @override
  Future<void> createChat(Chat chat) => Future<void>.value();

  @override
  Future<void> saveChat(Chat chat) => Future<void>.value();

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
  }) async => throw UnimplementedError();

  @override
  Stream<String> watchDraftChanges() => const Stream.empty();

  @override
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async => (await chat(chatId))!.copyWith(lastReadSeq: seq);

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
    drafts[chatId] = value;
    return revision;
  }

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: crdtRevision,
        draftRevision: revision,
        state: crdt,
        draft: draftFor(chatId),
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final before = crdt;
    crdt = _mergeServerCrdt(crdt, state);
    final stateChanged = crdt != before;
    final text = crdt.text;
    final current = drafts[chatId] ?? ChatDraft.empty;
    final textChanged = current.text != text;
    if (stateChanged) crdtRevision++;
    if (textChanged) {
      drafts[chatId] = ChatDraft(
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

final class _FakeData implements DataApi {
  var clearCalls = 0;
  int? lastDays;

  @override
  Future<DataUsage> usage() async => const DataUsage(
    chats: 1,
    subagentChats: 0,
    messages: 2,
    toolRuns: 3,
    scheduledTasks: 1,
    completedTasks: 4,
    failedTasks: 0,
    cancelledTasks: 0,
    chatFilesBytes: 10,
    databaseBytes: 20,
  );

  @override
  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    clearCalls++;
    lastDays = olderThanDays;
    return const HistoryClearResult(
      deletedChats: 1,
      freedBytes: 10,
      compacted: false,
      deletedChatIds: ['c1'],
    );
  }

  @override
  Future<void> resetSettings() => Future<void>.value();
}

final class _FakeMcp implements McpApi {
  var servers = <McpServerConfig>[
    McpServerConfig(
      id: 'mcp-1',
      name: 'Search',
      transport: McpTransport.http,
      source: McpServerSource.user,
      url: 'https://example.test/mcp',
      createdAt: DateTime.utc(2026, 11, 11),
      updatedAt: DateTime.utc(2026, 11, 11),
    ),
  ];
  var states = <String, McpServerState>{
    'mcp-1': const McpServerState(
      serverId: 'mcp-1',
      status: McpConnectionStatus.connected,
      tools: [McpToolInfo(name: 'search', inputSchema: {})],
    ),
  };
  String? savedId;
  McpServerConfig? saved;
  String? deleted;
  String? restarted;
  String? refreshed;
  String? importedText;
  String? importedFrom;

  @override
  Future<McpSnapshot> mcpSnapshot() async =>
      McpSnapshot(servers: servers, states: states, configError: null);

  @override
  Stream<McpServerState> watchStates() => const Stream.empty();

  @override
  Future<void> ensureReady() => Future<void>.value();

  @override
  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
    savedId = server.id;
    saved = server;
  }

  @override
  Future<void> delete(McpServerConfig server) async {
    deleted = server.id;
  }

  @override
  Future<void> restart(McpServerConfig server) async {
    restarted = server.id;
  }

  @override
  Future<void> refreshTools(McpServerConfig server) async {
    refreshed = server.id;
  }

  @override
  Future<McpImportResult> importConfig() async =>
      const McpImportResult.imported('/default/mcp.json');

  @override
  Future<McpImportResult> importConfigText(
    String raw, {
    String? sourcePath,
  }) async {
    importedText = raw;
    importedFrom = sourcePath;
    return McpImportResult.imported(sourcePath);
  }

  @override
  Future<String> exportConfig() async => '{"mcpServers":{}}';
}

final class _FakeLocalModels implements LocalModelsSource {
  final installs = <String>[];
  final imports = <String>[];
  final deleted = <String>[];
  var cleared = 0;
  var autoUnload = 0;
  LocalModelSettings? settings;

  @override
  LocalModelsState get state => const LocalModelsState();

  @override
  Stream<LocalModelsState> watch() => Stream.value(state);

  @override
  Future<void> refresh() => Future<void>.value();

  Future<String> install(String source, {String? name, String? sha256}) =>
      startInstall(source, name: name, sha256: sha256);

  @override
  Future<String> startInstall(
    String source, {
    String? name,
    String? sha256,
  }) async {
    installs.add(source);
    return 'model-1';
  }

  @override
  Future<void> cancelInstall(String id) => Future<void>.value();

  @override
  Future<String> importPath(String path, {String? name}) async {
    imports.add(path);
    return 'model-2';
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  Future<void> updateSettings(String id, LocalModelSettings value) async {
    settings = value;
  }

  @override
  Future<void> clearCache() async => cleared++;

  @override
  Future<void> saveAutoUnload(int minutes) async => autoUnload = minutes;
}

final class _FakeSettings implements AgentSettingsApi {
  String? savedKey;
  final written = <String, String?>{};
  var pinned = <String>['openai/gpt-4o'];
  var denylist = <String>[];
  var securityProfile = const SecurityProfile();
  var steps = const StepsDisplay();
  var limits = const AppLimits();
  var refreshed = 0;
  var remembered = <String>[];
  var llamaCppBaseUrl = llamaCppDefaultBaseUrl;
  var llamaCppEnabled = true;
  var llamaCppApiKey = false;
  var llamaCppChecked = 0;

  final runtime = _FakeRuntime();
  final localModelsApi = _FakeLocalModels();

  @override
  ModelRuntimeSource get modelRuntime => runtime;

  @override
  LocalModelsSource get localModels => localModelsApi;

  LlmProviderStatus get _openRouter => LlmProviderStatus(
    id: openRouterProviderId,
    apiKeySet: savedKey != null,
    apiKeyTail: savedKey == null ? '' : 'abc',
    available: savedKey != null,
    keyInfo: savedKey == null
        ? null
        : const LlmKeyInfo(
            label: 'sk-or-v1-...abc',
            usage: 1,
            limit: 10,
            limitRemaining: 9,
          ),
  );

  LlmProviderStatus get _llamaCpp => LlmProviderStatus(
    id: llamaCppProviderId,
    enabled: llamaCppEnabled,
    baseUrl: llamaCppBaseUrl,
    apiKeySet: llamaCppApiKey,
    apiKeyTail: llamaCppApiKey ? 'key' : '',
    available: true,
    modelCount: 1,
  );

  AgentSettingsSnapshot get _snapshot => AgentSettingsSnapshot(
    defaultModel: 'openai/gpt-4o',
    titleModel: '',
    memoryModel: '',
    dictationModel: 'openai/gpt-4o-mini',
    subagentModel: '',
    fallbackModel: '',
    autoModelSelection: true,
    autoModelCheap: 'openai/gpt-4o-mini',
    autoModelStrong: 'openai/gpt-4o',
    autoModelThreshold: 3,
    autoModelDecide: 'typesafe/jev-1.13',
    autoModelDecideMode: AutoModelDecideMode.balanced,
    defaultReasoning: ReasoningPreference.high,
    memoryReasoning: ReasoningPreference.auto,
    dictationReasoning: ReasoningPreference.high,
    subagentReasoning: ReasoningPreference.auto,
    fallbackReasoning: ReasoningPreference.auto,
    defaultPolicy: 'ask',
    denylist: denylist,
    securityProfile: const SecurityProfile(),
    limits: limits,
    pinnedModels: pinned,
    stepsDisplay: steps,
    catalog: ModelCatalogState(
      models: const [
        LlmModelInfo(id: 'openai/gpt-4o', name: 'GPT-4o', supportsTools: true),
      ],
      providers: const [openRouterDescriptor, llamaCppDescriptor],
      providerStatuses: {
        openRouterProviderId: _openRouter,
        llamaCppProviderId: _llamaCpp,
      },
    ),
  );

  @override
  Future<AgentSettingsSnapshot> load() async => _snapshot;

  @override
  Stream<ModelCatalogState> watchCatalog() => Stream.value(_snapshot.catalog);

  @override
  Stream<List<String>> watchPinnedModels() => Stream.value(pinned);

  @override
  Future<void> writeSetting(
    String key,
    String? value, {
    ActionOrigin? origin,
  }) async {
    written[key] = value;
  }

  @override
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  }) async {
    written.addAll(values);
  }

  @override
  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    ActionOrigin? origin,
  }) async {
    steps = value;
  }

  @override
  Future<void> savePinnedModels(
    List<String> ids, {
    ActionOrigin? origin,
  }) async {
    pinned = ids;
  }

  @override
  Future<void> saveDenylist(
    List<String> patterns, {
    ActionOrigin? origin,
  }) async {
    denylist = patterns;
  }

  @override
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  }) async {
    securityProfile = profile;
  }

  @override
  Future<void> saveLimits(AppLimits value, {ActionOrigin? origin}) async {
    limits = value;
  }

  @override
  Future<void> refreshModels() async {
    refreshed++;
  }

  @override
  Future<void> rememberModels(List<String> ids) async {
    remembered = ids;
  }

  @override
  Future<List<LlmProviderStatus>> providerStatuses() async => [
    _openRouter,
    _llamaCpp,
  ];

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async {
    if (providerId == llamaCppProviderId) llamaCppChecked++;
    return providerId == openRouterProviderId ? _openRouter : _llamaCpp;
  }

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    if (providerId == llamaCppProviderId) {
      llamaCppBaseUrl = baseUrl ?? llamaCppDefaultBaseUrl;
    }
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    if (providerId == openRouterProviderId) {
      savedKey = key;
      return _openRouter;
    }
    llamaCppApiKey = true;
    return _llamaCpp;
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    if (providerId == openRouterProviderId) {
      savedKey = null;
    } else {
      llamaCppApiKey = false;
    }
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    if (providerId == llamaCppProviderId) llamaCppEnabled = enabled;
  }
}

final class _FakeRuntime implements ModelRuntimeSource {
  final loads = <String>[];
  final unloads = <String>[];

  @override
  ModelRuntimeState get runtime => const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() =>
      Stream.value(const ModelRuntimeState());

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) async => loads.add(modelId);

  @override
  Future<void> unloadModel(String modelId) async => unloads.add(modelId);
}

final class _FakeProjects implements ProjectsApi {
  ProjectMemory? memory;
  String? instruction;
  Project? found;
  List<WorkspaceEntry> entries = const [];

  @override
  Future<Project?> find({
    required String hostId,
    required String workspace,
  }) async => found;

  @override
  Future<List<WorkspaceEntry>> searchMentions(
    String projectId,
    String query,
  ) async => entries;

  @override
  Stream<ProjectMemory?> watchMemory(String projectId) => Stream.value(memory);

  @override
  Future<void> reviseMemory(String projectId, String instruction) async {
    this.instruction = instruction;
    memory = ProjectMemory(
      projectId: projectId,
      summary: '## Build\n- pnpm',
      updatedAt: DateTime.utc(2026, 11, 13),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsApi is not used in this test');
}

/// Бэкенд без необязательного реестра карточек: сервер не должен пропускать
/// решение, если не может узнать риск действия.
final class _NoLookupBackend implements AgentApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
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
