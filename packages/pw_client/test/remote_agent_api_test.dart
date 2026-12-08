import 'dart:async';
import 'dart:convert';
import 'dart:io';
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
import 'package:pw_agent/agent/api/device_request_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/guest_handoff_api.dart' as guest_api;
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/chat_snooze.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/mcp/mcp_client_manager.dart';
import 'package:pw_agent/agent/mcp/mcp_service.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/domain/mcp_server.dart';
import 'package:pw_agent/core/security/security_audit.dart';
import 'package:pw_agent/core/util/char_substring.dart';
import 'package:pw_agent/providers/ai/llama_cpp/llama_cpp_connection.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/openrouter/openrouter_llm_provider.dart';
import 'package:pw_client/pw_client.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _speechManifest = SpeechModelManifest(
  id: 'test',
  title: 'Test streaming',
  family: SpeechModelFamily.onlineTransducer,
  modelType: 'zipformer2',
  languages: ['ru'],
  sourceRepo: 'owner/repo',
  revision: 'main',
  assets: [
    SpeechAsset(
      role: SpeechAssetRole.encoder,
      path: 'encoder.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.decoder,
      path: 'decoder.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.joiner,
      path: 'joiner.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.tokens,
      path: 'tokens.txt',
      sizeBytes: 42,
    ),
  ],
);

const _token = 'client-token';

void main() {
  late _FakeAgent backend;
  late _FakeSettings settings;
  late _FakeData data;
  late _FakeMcp mcp;
  late _FakePlugins pluginsApi;
  late _FakeSecurityAudit securityAudit;
  late _FakePush push;
  late _FakeSpeech speechApi;
  late _FakeProjects projectsApi;
  late _FakeDraftStore draftStore;
  late _FakeQueueSession queueSession;
  late ApiServer server;
  late RemoteAgentApi remote;

  /// Поднимает сервер с текущими фейками и подключает к нему клиент.
  ///
  /// [sessions] позволяет подменить реестр сессий, а [clientHeaders] —
  /// менять отпечаток устройства уже после рукопожатия.
  Future<void> startServer({
    ClientSessionRegistry? sessions,
    Map<String, String>? clientHeaders,
  }) async {
    server = ApiServer(
      backend,
      _token,
      port: 0,
      projects: projectsApi,
      dataApi: data,
      settingsApi: settings,
      mcpApi: mcp,
      pluginApi: pluginsApi,
      securityAuditApi: securityAudit,
      pushApi: push,
      speechApi: speechApi,
      domainChanges: backend.changes,
      chat: _FakeDraftChatApi(store: draftStore, queueSession: queueSession),
      clientSessions: sessions,
    );
    final port = await server.start();
    remote = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:$port'),
      token: _token,
      clientHeaders: clientHeaders ?? const {},
    );
  }

  /// Перезапускает сервер и клиент, сохраняя фейки текущего теста.
  Future<void> restartServer({ClientSessionRegistry? sessions}) async {
    await remote.dispose();
    await server.stop();
    await startServer(sessions: sessions, clientHeaders: <String, String>{});
  }

  setUp(() async {
    backend = _FakeAgent();
    settings = _FakeSettings();
    data = _FakeData();
    mcp = _FakeMcp();
    pluginsApi = _FakePlugins();
    securityAudit = _FakeSecurityAudit();
    push = _FakePush();
    speechApi = _FakeSpeech();
    projectsApi = _FakeProjects();
    draftStore = _FakeDraftStore();
    queueSession = _FakeQueueSession();
    await startServer();
  });

  tearDown(() async {
    await remote.dispose();
    await server.stop();
    await backend.dispose();
  });

  test('reads usage, clears history and resets settings', () async {
    final usage = await remote.usage();
    expect(usage.chats, 2);
    expect(usage.messages, 10);
    expect(usage.completedTasks, 2);

    final result = await remote.clearHistory(olderThanDays: 30);
    expect(result.deletedChats, 1);
    expect(result.compacted, isFalse);
    expect(data.clearedDays, 30);

    await remote.resetSettings();
    expect(data.resets, 1);
  });

  test(
    'reads manifest support from a current daemon even without presets',
    () async {
      final catalog = await remote.speechCatalog();
      expect(catalog.supportsModelManifests, isTrue);
      expect(catalog.supportsDictationEditing, isTrue);
      expect(catalog.selected!.manifest, _speechManifest);
      speechApi.catalog = const SpeechCatalog();
      final empty = await remote.speechCatalog();
      expect(empty.models, isEmpty);
      expect(empty.supportsModelManifests, isTrue);
    },
  );

  test('applies a voice edit through the agent', () async {
    final result = await remote.editDictation(
      DictationEditRequest(
        text: 'Однажды в зимнюю пору',
        transcript: 'нет это была летняя пора',
        previousText: 'Однажды в пору',
        decisions: [
          DictationDecision(
            id: 'd0',
            rawText: 'однажды в пору',
            kind: DictationEditKind.dictate,
            status: DictationEditStatus.applied,
            createdAt: DateTime.utc(2026, 12, 6),
          ),
        ],
      ),
    );

    expect(result.text, 'Однажды в зимнюю пору!');
    expect(result.changed, isTrue);
    expect(result.decision.kind, DictationEditKind.edit);
    expect(speechApi.editedDraft?.text, 'Однажды в зимнюю пору');
    expect(speechApi.editedDraft?.previousText, 'Однажды в пору');
    expect(speechApi.editedDraft?.decisions.single.id, 'd0');
  });

  test('opens a speech stream with an application handshake', () async {
    final stream = await remote.openSpeechStream('test');
    expect(speechApi.opened, isTrue);

    final partial = stream.events.firstWhere(
      (event) => event.type == SpeechStreamEventType.partial,
    );
    stream.addPcm16(Uint8List.fromList([1, 2]));
    expect((await partial).text, 'hel');

    expect(await stream.finish(), 'hello');
  });

  test('receives a hands-free segment from the agent', () async {
    final stream = await remote.openSpeechStream('test');
    final segment = stream.events.firstWhere(
      (event) => event.type == SpeechStreamEventType.segmentFinal,
    );
    stream.addPcm16(Uint8List.fromList([1, 2]));
    expect((await segment).text, 'hello segment');
    await stream.cancel();
  });

  test('renews an expired session before opening a speech stream', () async {
    var now = DateTime.utc(2026, 12, 4, 12);
    final sessions = ClientSessionRegistry(
      ttl: const Duration(seconds: 60),
      now: () => now,
    );
    await restartServer(sessions: sessions);

    await remote.speechCatalog();
    now = now.add(const Duration(minutes: 2));

    final stream = await remote.openSpeechStream('test');
    // Первая попытка отвергнута до открытия модели, вторая прошла после
    // нового рукопожатия.
    expect(speechApi.opens, 1);
    expect(await stream.finish(), 'hello');
  });

  test('sends a new session id when the client re-handshakes', () async {
    var now = DateTime.utc(2026, 12, 4, 12);
    final sessions = ClientSessionRegistry(
      ttl: const Duration(seconds: 60),
      now: () => now,
    );
    await restartServer(sessions: sessions);

    await remote.speechCatalog();
    final stream = await remote.openSpeechStream('test');
    final streamError = stream.events.firstWhere(
      (event) => event.type == SpeechStreamEventType.error,
    );

    // Новое рукопожатие от другого устройства: если клиент пришлёт
    // `session`, сервер заметит несовпадение и закроет поток.
    remote.clientHeaders['x-client-id'] = 'other-device';
    now = now.add(const Duration(minutes: 2));
    await remote.usage();

    final event = await streamError.timeout(const Duration(seconds: 3));
    expect(event.error, contains('another device'));
  });

  test('reads chats, hosts and journal', () async {
    final chats = await remote.chats();
    final hosts = await remote.hosts();
    final messages = await remote.messages('c1');
    final runs = await remote.runs('c1');

    expect(chats.single.title, 'Test chat');
    expect(hosts.single.id, 'local');
    expect(hosts.single.systemLabel, 'Ubuntu 24.04.1 LTS');
    expect(messages.single.text, 'hello');
    expect(runs.single.status, ToolRunStatus.done);
    expect(runs.single.resultError, isTrue);
  });

  test('creates a phone upload link for the current chat', () async {
    final grant = await remote.createCompanionGrant('c1');
    expect(remote.supportsCompanionUpload, isTrue);
    expect(grant.url, contains('/companion#s='));
    final uri = Uri.parse(grant.url);
    expect(uri.fragment, contains('c=${grant.code}'));
    expect(grant.code, isNotEmpty);
    expect(grant.maxAttachments, greaterThan(0));
    expect(grant.allowText, isTrue);
    expect(grant.mode, CompanionUploadMode.draft);
    await remote.revokeCompanionGrant(grant.id);
  });

  test('creates a deposit link for an explicit set of chats', () async {
    final grant = await remote.createCompanionGrant(
      'c1',
      chatIds: ['c1', 'c2'],
      deposit: true,
    );
    expect(grant.mode, CompanionUploadMode.deposit);
    expect(grant.canChooseChat, isTrue);
    expect(grant.chats.map((chat) => chat.id), ['c1', 'c2']);
    await remote.revokeCompanionGrant(grant.id);
  });

  test('reports a closed phone upload window', () async {
    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));

    final grant = await remote.createCompanionGrant('c1');
    final closed = remote.closedGrants.firstWhere(
      (event) => event.grantId == grant.id,
    );
    await remote.revokeCompanionGrant(grant.id);

    final event = await closed.timeout(const Duration(seconds: 3));
    expect(event.chatId, 'c1');
    expect(event.reason, 'revoked');
  });

  test('creates and confirms a guest link for the current chat', () async {
    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));

    final grant = await remote.createGuestHandoff(
      'c1',
      guest_api.GuestHandoffScope.read,
    );
    expect(remote.supportsGuestHandoff, isTrue);
    expect(grant.url, contains('/handoff#s='));
    expect(grant.chatId, 'c1');
    expect(grant.scope, guest_api.GuestHandoffScope.read);

    // Гостевой экран получает код публичным маршрутом, без токена и сессии.
    final uri = Uri.parse(grant.url);
    final secret = Uri.splitQueryString(uri.fragment)['s']!;
    final claimed = await http.post(
      remote.baseUri.resolve('/api/v1/handoff/claim'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'secret': secret, 'name': 'TV'}),
    );
    expect(claimed.statusCode, 200);
    final code = (jsonDecode(claimed.body) as Map)['code'] as String;

    final approved = remote.guestHandoffUpdates.firstWhere(
      (event) => event.grantId == grant.id,
    );
    await remote.confirmGuestHandoff(grant.id, code);
    final event = await approved.timeout(const Duration(seconds: 3));
    expect(event, isA<guest_api.GuestHandoffApproved>());
    expect((event as guest_api.GuestHandoffApproved).deviceName, 'TV');

    await remote.revokeGuestHandoff(grant.id);
  });

  test('load() warms the synchronous settings cache', () async {
    expect(remote.settings.cached(SettingsRepository.keyDefaultModel), isNull);

    await remote.load();

    expect(
      remote.settings.cached(SettingsRepository.keyDefaultModel),
      'openai/gpt-4o',
    );
  });

  test('draft chat uses the profile default policy', () async {
    settings.defaultPolicy = 'yolo';
    await remote.load();

    expect(remote.draftChat(hostId: 'local').policyMode, PolicyMode.yolo);
  });

  test('reads and revises project memory', () async {
    expect(await remote.watchMemory('p1').first, isNull);

    await remote.reviseMemory('p1', 'add the build command');

    final memory = await remote.watchMemory('p1').first;
    expect(memory?.summary, contains('pnpm'));
    expect(projectsApi.instruction, 'add the build command');
  });

  test('parses server timestamps as UTC', () async {
    final chat = (await remote.chats()).single;
    final host = (await remote.hosts()).single;
    final message = (await remote.messages('c1')).single;

    expect(chat.createdAt.isUtc, isTrue);
    expect(chat.updatedAt.isUtc, isTrue);
    expect(message.createdAt.isUtc, isTrue);
    expect(host.createdAt.isUtc, isTrue);
    expect(host.updatedAt.isUtc, isTrue);
    expect(host.lastCheckAt?.isUtc, isTrue);
    expect(host.lastLatencyMs, 12);
  });

  test('sends a message and resolves a card', () async {
    await remote.send(
      'c1',
      'do it',
      sendNow: true,
      clientMessageId: 'client-1',
    );
    await remote.resolveApproval('a1', ApprovalAction.allowTurn);
    await remote.answerQuestion('q1', 'yes');

    expect(backend.sent, [('c1', 'do it', true)]);
    expect(backend.clientMessageIds, ['client-1']);
    expect(backend.decisions, [ApprovalAction.allowTurn]);
    expect(backend.answers, ['yes']);
  });

  test('sends an idempotent inline answer', () async {
    await remote.answerQuestion('q1', 'yes', answerId: 'inline:q1');

    expect(backend.answers, ['yes']);
    expect(backend.answerIds, ['inline:q1']);
  });

  test('upserts a chat through the remote API', () async {
    await remote.saveChat(
      Chat(
        id: 'new-chat',
        hostId: 'local',
        title: 'New',
        reasoning: ReasoningPreference.high,
        createdAt: DateTime.utc(2026, 11, 11),
        updatedAt: DateTime.utc(2026, 11, 11),
      ),
    );

    expect(backend.savedChatId, 'new-chat');
    expect(backend.savedReasoning, ReasoningPreference.high);
  });

  test('searches chats and messages through the remote API', () async {
    final hits = await remote.search(
      const SearchQuery(
        text: 'alpha',
        scope: SearchScope.project,
        projectId: 'p1',
        limit: 5,
      ),
    );

    expect(hits.single.kind, SearchHitKind.chat);
    expect(hits.single.chatId, 'c1');
    expect(backend.searchQueries.single.text, 'alpha');
    expect(backend.searchQueries.single.scope, SearchScope.project);
    expect(backend.searchQueries.single.projectId, 'p1');
  });

  test('creates a new chat with the client-generated id', () async {
    await remote.chatStore.createChat(
      Chat(
        id: 'draft-chat',
        hostId: 'local',
        title: 'New',
        createdAt: DateTime.utc(2026, 11, 11),
        updatedAt: DateTime.utc(2026, 11, 11),
      ),
    );

    expect(backend.savedChatId, 'draft-chat');
  });

  test('updates chat fields through the remote API', () async {
    await remote.updateChat('c1', model: 'vendor/model');

    expect(draftStore.model, 'vendor/model');
  });

  test('reads pending tasks and passes the fork choice', () async {
    backend.pendingTasks = 3;
    expect(await remote.pendingScheduledTasks('c1', untilMessageId: 'a1'), 3);
    expect(backend.countsUntilMessageId, 'a1');

    await remote.forkChat('c1', untilMessageId: 'a1', copyPendingTasks: true);
    expect(backend.copiedPendingTasks, isTrue);
    expect(backend.forkedUntilMessageId, 'a1');

    await remote.forkChat('c1');
    expect(backend.copiedPendingTasks, isFalse);
  });

  test('creates and reads side chats through the remote API', () async {
    final side = await remote.createSideChat(
      'c1',
      messageId: 'a1',
      title: 'Why this file?',
    );

    expect(backend.sideChatMessageId, 'a1');
    expect(remote.supportsSideChats, isTrue);
    expect(side?.kind, ChatKind.side);
    expect(side?.parentChatId, 'c1');
    expect(side?.originMessageId, 'a1');

    final chats = await remote.sideChats('c1');
    expect(chats.single.id, 'side1');
    expect(chats.single.originMessageId, 'a1');
  });

  test('round-trips the scheduled task count of a rewind card', () async {
    backend.editRequests.add(
      const EditFileChangesRequest(
        id: 'e1',
        chatId: 'c1',
        files: [],
        shellMayHaveChangedFiles: false,
        scheduledTasks: 2,
      ),
    );

    final request = (await remote.pendingEditFileChanges('c1')).single;

    expect(request.scheduledTasks, 2);
    expect(request.files, isEmpty);
  });

  test('maps missing resources to null and 404 errors', () async {
    expect(await remote.chat('missing'), isNull);
    await expectLater(
      remote.messages('missing'),
      throwsA(
        isA<AgentApiException>()
            .having((error) => error.status, 'status', 404)
            .having((error) => error.requestId, 'requestId', isNotNull),
      ),
    );
  });

  test('checks connection and reports online', () async {
    expect(await remote.checkConnection(), isTrue);
    expect(remote.status, AgentStatus.online);
  });

  test('exposes ChatApi for the remote chat screen', () async {
    final chat = await remote.chat('c1');

    expect(chat?.title, 'Test chat');
    expect(remote.draftChat(hostId: 'local').hostId, 'local');
    expect(remote.session('c1').isRunning, isFalse);
    expect(remote.chatStore, isNotNull);
  });

  test('receives local model downloads over SSE', () async {
    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));
    final states = <LocalModelsState>[];
    final sub = remote.localModels.watch().listen(states.add);
    addTearDown(sub.cancel);

    settings.localModelsApi.publish(
      const LocalModelsState(
        downloads: [
          LocalModelDownload(
            id: 'd',
            name: 'Qwen 4B',
            source: 'hf://owner/repo/qwen.gguf',
            receivedBytes: 10,
            totalBytes: 100,
          ),
        ],
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(states.last.downloads.single.receivedBytes, 10);
  });

  test('manages local model files through the remote API', () async {
    final state = await remote.localModels.watch().first;
    expect(state.supported, isTrue);

    await remote.localModels.startInstall(
      'hf://owner/repo/model.gguf',
      name: 'M',
    );
    expect(settings.localModelsApi.installs, ['hf://owner/repo/model.gguf']);

    await remote.localModels.importPath('/models/local.gguf');
    expect(settings.localModelsApi.imports, ['/models/local.gguf']);

    await remote.localModels.updateSettings(
      'model-1',
      const LocalModelSettings(contextSize: 8192),
    );
    expect(settings.localModelsApi.settings?.contextSize, 8192);

    await remote.localModels.saveAutoUnload(30);
    expect(settings.localModelsApi.autoUnload, 30);

    await remote.localModels.delete('model-1');
    expect(settings.localModelsApi.deleted, ['model-1']);

    await remote.localModels.clearCache();
    expect(settings.localModelsApi.cleared, 1);
  });

  test('reads and undoes actions from the journal', () async {
    backend.undoActions.add(
      ActionUndo(
        id: 'undo1',
        kind: ActionUndoKind.chatDelete,
        targetId: 'c1',
        title: 'Test chat',
        createdAt: DateTime.utc(2026, 11, 30, 12),
        expiresAt: DateTime.utc(2026, 11, 30, 12, 0, 30),
      ),
    );

    final actions = await remote.pendingUndoActions();
    expect(remote.supportsUndo, isTrue);
    expect(actions.single.kind, ActionUndoKind.chatDelete);

    await remote.undoAction('undo1');

    expect(backend.undoActions, isEmpty);
    expect(await remote.pendingUndoActions(), isEmpty);
  });

  test('reads and writes settings through the remote API', () async {
    final snapshot = await remote.load();

    expect(snapshot.defaultModel, 'openai/gpt-4o');
    expect(snapshot.defaultReasoning, ReasoningPreference.high);
    expect(snapshot.dictationModel, 'openai/gpt-4o-mini');
    expect(snapshot.dictationReasoning, ReasoningPreference.high);
    expect(snapshot.pinnedModels, ['openai/gpt-4o']);
    expect(snapshot.autoModelSelection, isTrue);
    expect(snapshot.autoModelCheap, 'openai/gpt-4o-mini');
    expect(snapshot.autoModelStrong, 'openai/gpt-4o');
    expect(snapshot.autoModelThreshold, 3);
    expect(snapshot.autoModelDecide, 'typesafe/jev-1.13');
    expect(snapshot.autoModelDecideMode, AutoModelDecideMode.balanced);
    expect(snapshot.catalog.loaded, isTrue);
    expect(
      snapshot.catalog.models
          .firstWhere((model) => model.id == 'typesafe/jev-1.13')
          .supportsDecisions,
      isTrue,
    );

    // Оптимистичная запись флага кладёт строку `yes`, а сервер присылает bool:
    // кэш должен читать оба варианта одинаково.
    await remote.writeSetting(SettingsRepository.keyAutoModelSelection, 'yes');
    expect(
      remote.settings.cached(SettingsRepository.keyAutoModelSelection),
      'yes',
    );
    await remote.writeSetting(SettingsRepository.keyAutoModelSelection, null);
    expect(
      remote.settings.cached(SettingsRepository.keyAutoModelSelection),
      isNull,
    );

    await remote.writeSetting('titleModel', 'openai/gpt-4o-mini');
    await remote.writeSettings({
      'model': 'openai/gpt-4o-mini',
      'reasoning': 'high',
    });
    await remote.writeSettings({
      'dictationModel': 'openai/gpt-4o-mini',
      'dictationReasoning': 'high',
    });
    await remote.savePinnedModels(['a']);
    await remote.saveStepsDisplay(
      const StepsDisplay(group: false, thoughts: ThoughtsVisibility.expanded),
    );
    await remote.saveDenylist(['rm -rf']);
    await remote.saveSecurityProfile(const SecurityProfile());
    await remote.saveLimits(const AppLimits(attachmentsPerMessage: 2));
    await remote.saveProviderApiKey(
      openRouterProviderId,
      'sk-or-v1-secret-abc',
    );

    expect(settings.written['titleModel'], 'openai/gpt-4o-mini');
    expect(settings.written['model'], 'openai/gpt-4o-mini');
    expect(settings.written['reasoning'], 'high');
    expect(settings.written['dictationModel'], 'openai/gpt-4o-mini');
    expect(settings.written['dictationReasoning'], 'high');
    expect(settings.pinned, ['a']);
    expect(settings.steps.group, isFalse);
    expect(settings.steps.thoughts, ThoughtsVisibility.expanded);
    expect(settings.denylist, ['rm -rf']);
    expect(settings.limits.attachmentsPerMessage, 2);
    expect(settings.statuses[openRouterProviderId]!.apiKeySet, isTrue);

    final info = await remote.checkProvider(openRouterProviderId);
    expect(info.keyInfo?.label, 'sk-or-v1-...abc');

    await remote.refreshModels();
    await remote.rememberModels(['openai/gpt-4o']);
    await remote.deleteProviderApiKey(openRouterProviderId);
    expect(settings.refreshed, 1);
    expect(settings.remembered, ['openai/gpt-4o']);
    expect(settings.statuses[openRouterProviderId]!.apiKeySet, isFalse);
  });

  test('reads and writes llama.cpp settings through the remote API', () async {
    final snapshot = await remote.load();
    final llama = snapshot.catalog.providerStatuses[llamaCppProviderId]!;
    expect(llama.enabled, isTrue);
    expect(llama.baseUrl, llamaCppDefaultBaseUrl);
    expect(llama.available, isTrue);

    await remote.saveProviderBaseUrl(
      llamaCppProviderId,
      'http://127.0.0.1:9000',
    );
    await remote.setProviderEnabled(llamaCppProviderId, false);
    await remote.saveProviderApiKey(llamaCppProviderId, 'secret-key');
    final status = await remote.checkProvider(llamaCppProviderId);
    expect(status.enabled, isFalse);
    expect(status.baseUrl, 'http://127.0.0.1:9000');
    expect(status.apiKeySet, isTrue);
    expect(status.apiKeyTail, 'key');
    expect(settings.llamaCppChecked, 1);

    await remote.deleteProviderApiKey(llamaCppProviderId);
    expect(settings.statuses[llamaCppProviderId]!.apiKeySet, isFalse);
  });

  test('streams catalog and pin updates without polling', () async {
    await remote.load();
    final catalogs = <ModelCatalogState>[];
    final pins = <List<String>>[];
    final catalogSub = remote.watchCatalog().listen(catalogs.add);
    final pinsSub = remote.watchPinnedModels().listen(pins.add);
    addTearDown(catalogSub.cancel);
    addTearDown(pinsSub.cancel);

    await Future<void>.delayed(Duration.zero);
    expect(catalogs, isNotEmpty);
    expect(pins, isNotEmpty);

    await remote.refreshModels();
    await remote.savePinnedModels(['b']);
    await Future<void>.delayed(Duration.zero);

    expect(catalogs.length, greaterThan(1));
    expect(pins.last, ['b']);
  });

  test('settings watchers reuse one snapshot and see saves', () async {
    final defaults = <String?>[];
    final steps = <String?>[];
    final defaultSub = remote.settings
        .watch(SettingsRepository.keyDefaultModel)
        .listen(defaults.add);
    final stepsSub = remote.settings
        .watch(SettingsRepository.keyStepsGroup)
        .listen(steps.add);
    addTearDown(defaultSub.cancel);
    addTearDown(stepsSub.cancel);

    await remote.settings.read(SettingsRepository.keyPinnedModels);
    await remote.settings.readStepsDisplay();
    expect(defaults, ['openai/gpt-4o']);
    expect(steps, isNotEmpty);

    await remote.writeSetting(
      SettingsRepository.keyDefaultModel,
      'openai/gpt-4o-mini',
    );
    await Future<void>.delayed(Duration.zero);

    expect(defaults.last, 'openai/gpt-4o-mini');
    expect(settings.loads, 1);
    await defaultSub.cancel();
    await stepsSub.cancel();
  });

  test('manages MCP servers through the remote API', () async {
    final snapshot = await remote.mcpSnapshot();
    expect(snapshot.servers.single.id, 'mcp-1');
    expect(snapshot.servers.single.createdAt.isUtc, isTrue);
    expect(snapshot.states['mcp-1']?.status, McpConnectionStatus.connected);

    final server = snapshot.servers.single.copyWith(name: 'Docs');
    await remote.save(server);
    await remote.restart(server);
    await remote.refreshTools(server);
    await remote.delete(server);

    expect(mcp.saved?.name, 'Docs');
    expect(mcp.saved?.createdAt.isUtc, isTrue);
    expect(mcp.restarted, 'mcp-1');
    expect(mcp.refreshed, 'mcp-1');
    expect(mcp.deleted, 'mcp-1');

    final imported = await remote.importConfigText(
      '{"mcpServers":{}}',
      sourcePath: '/tmp/mcp.json',
    );
    final exported = await remote.exportConfig();

    expect(imported.status, McpImportStatus.imported);
    expect(mcp.importedText, '{"mcpServers":{}}');
    expect(mcp.importedFrom, '/tmp/mcp.json');
    expect(exported, '{"mcpServers":{}}');
  });

  test('manages plugins through the remote API', () async {
    final snapshot = await remote.pluginSnapshot();
    expect(snapshot.plugins.first.id, 'first');
    expect(snapshot.enabled, {'first'});
    expect(await remote.missingDependencies('second'), {'first'});
    expect(await remote.dependents('first'), {'second'});

    await remote.setEnabled({'first', 'second'}, enabled: false);
    expect(pluginsApi.lastIds, {'first', 'second'});

    final settings = remote.settingsFor('first');
    expect(await settings.read(), {'version': 1});
    await settings.save({'commands': []});
    expect(pluginsApi.savedSettings, {'commands': []});
    expect(await settings.hasSecret('searchKey'), isFalse);
    await settings.writeSecret('searchKey', 'secret');
    expect(await settings.hasSecret('searchKey'), isTrue);
    await settings.writeSecret('searchKey', null);
    expect(pluginsApi.secrets, isEmpty);
    await remote.refresh();
    expect(pluginsApi.refreshed, 1);

    pluginsApi.busy = true;
    await expectLater(
      remote.setEnabled({'first'}, enabled: false),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'agent_busy',
        ),
      ),
    );
  });

  test('refreshes watched chats after a state change', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final snapshots = <List<Chat>>[];
    final changed = Completer<void>();
    final sub = remote.watchChats().listen((chats) {
      snapshots.add(chats);
      if (snapshots.length > 1 && !changed.isCompleted) changed.complete();
    });
    addTearDown(sub.cancel);
    await remote.chats();
    await Future<void>.delayed(Duration.zero);

    await remote.updateChat('c1', model: 'vendor/model');
    // Доменный сервис публикует изменение сам; маршрут его не подменяет.
    backend.changes.publish(SharedResource.chats);
    await changed.future.timeout(const Duration(seconds: 3));

    expect(snapshots.length, greaterThan(1));
    expect(snapshots.last.single.id, 'c1');
  });

  test('reads the server security report', () async {
    final report = await remote.run();

    expect(report.status, SecurityStatus.baseline);
    expect(report.mode, SecurityRunMode.headless);
    expect(report.generatedAt.isUtc, isTrue);
    expect(report.findings.single.code, SecurityFindingCode.headlessApi);
  });

  test('reads and saves push settings over HTTP', () async {
    final current = await remote.pushSettings();
    expect(current.enabled, isFalse);
    expect(current.hasToken, isFalse);

    await remote.savePush(
      const PushSettings(enabled: true, relayUrl: 'https://relay.test'),
      token: 'relay-token',
    );
    expect(push.saved?.enabled, isTrue);
    expect(push.saved?.relayUrl, 'https://relay.test');
    expect(push.token, 'relay-token');

    await remote.testPush();
    expect(push.tested, isTrue);
  });

  test('saves draft revisions through the remote chat store', () async {
    final revision = await remote.chatStore.saveDraft(
      'c1',
      const ChatDraft(text: 'hello'),
    );
    expect(revision, 1);
    final editsRevision = await remote.chatStore.saveMessageEdits('c1', {
      'm1': const ChatDraft(text: 'edited'),
    });
    expect(editsRevision, 2);
  });

  test('remote chat store advertises draft collaboration', () {
    // ChatDraftStore подписывается на живые обновления только у backend'а,
    // реализующего маркер: без него курсоры и CRDT-потоки молча пропадут.
    expect(remote.chatStore, isA<DraftCollaborationPersistence>());
    expect(remote.chatStore, isA<DraftCrdtPersistence>());
  });

  test('loads and merges CRDT draft state over HTTP', () async {
    final state = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello!', siteId: 'phone');

    final store = remote.chatStore as DraftCollaborationApi;
    final result = await (store as DraftCrdtPersistence).mergeDraftCrdt(
      'c1',
      state,
    );
    expect(result.text, 'hello!');
    expect(result.stateChanged, isTrue);
    expect(result.accepted, isTrue);

    final loaded = await (store as DraftCrdtPersistence).loadDraftCrdt('c1');
    expect(loaded.state.text, 'hello!');
    expect(loaded.revision, result.revision);

    final chat = await remote.chatStore.chat('c1');
    expect(chat!.draftCrdt?.text, 'hello!');
    expect(chat.draftCrdtRevision, result.revision);

    await store.saveDraftPresence('c1', offset: 3);
  });

  test('moves the shared read cursor through the remote chat store', () async {
    final chat = await remote.chatStore.markRead('c1', seq: 2);

    expect(chat.lastReadSeq, 2);
    expect(chat.lastMessageSeq, 4);
    expect(chat.unreadCount, 0);
    expect(chat.readRevision, 1);
    expect(backend.lastReadSeq, 2);
  });

  test('reads attention and applies an SSE snapshot', () async {
    backend.attentionValue = AttentionSnapshot(
      revision: 2,
      unreadTotal: 7,
      items: [
        ChatAttention(
          chatId: 'c1',
          hostId: 'local',
          title: 'Test chat',
          reasons: const {ChatAttentionReason.failed},
          approvals: const [],
          questions: const [],
          editFileChanges: const [],
          unreadCount: 1,
          lastReadSeq: 0,
          lastMessageSeq: 4,
          running: false,
          updatedAt: DateTime.utc(2026, 11, 27),
        ),
      ],
    );
    final loaded = await remote.attention();
    expect(loaded.revision, 2);
    expect(loaded.unreadTotal, 7);
    expect(loaded.items.single.reasons, {ChatAttentionReason.failed});

    await remote.startEvents();
    await remote.eventsReady;
    final received = Completer<AttentionSnapshot>();
    final sub = remote.attentionChanges.listen(received.complete);
    addTearDown(sub.cancel);

    backend.emitAttention(const AttentionSnapshot(revision: 3, items: []));
    final pushed = await received.future.timeout(const Duration(seconds: 3));
    expect(pushed.revision, 3);

    await remote.dismissAttention('c1');
    expect(backend.dismissedAttention, ['c1']);
  });

  test('reads the agent overview and applies an SSE snapshot', () async {
    backend.agentOverviewValue = _overviewSnapshot(revision: 2);
    final loaded = await remote.agentOverview();
    expect(loaded.revision, 2);
    final item = loaded.items.single;
    expect(item.chatId, 'c1');
    expect(item.running, isTrue);
    expect(item.queue.single.kind, QueuedPromptKind.queue);
    expect(item.activeTool?.status, ToolRunStatus.running);
    expect(item.dailyCostUsd, 0.42);

    await remote.startEvents();
    await remote.eventsReady;
    final received = Completer<AgentOverview>();
    final sub = remote.agentOverviewChanges.listen(received.complete);
    addTearDown(sub.cancel);

    backend.emitOverview(_overviewSnapshot(revision: 3));
    final pushed = await received.future.timeout(const Duration(seconds: 3));
    expect(pushed.revision, 3);
  });

  test(
    'reading the overview does not push it to changes subscribers',
    () async {
      backend.agentOverviewValue = _overviewSnapshot(revision: 2);
      final pushed = <AgentOverview>[];
      final sub = remote.agentOverviewChanges.listen(pushed.add);
      addTearDown(sub.cancel);

      final loaded = await remote.agentOverview();
      // Контроллер широковещательный и асинхронный: даём доставке шанс.
      await Future<void>.delayed(Duration.zero);

      expect(loaded.revision, 2);
      expect(pushed, isEmpty);
    },
  );

  test('snoozes a chat and receives the due reminder', () async {
    final until = DateTime.utc(2026, 11, 28, 9);
    await remote.snoozeAttention('c1', until);
    expect(backend.snoozed, [('c1', until)]);
    await remote.unsnoozeAttention('c1');
    expect(backend.unsnoozed, ['c1']);

    backend.attentionValue = AttentionSnapshot(
      revision: 6,
      items: const [],
      snoozed: [ChatSnooze(chatId: 'c1', until: until, revision: 3)],
    );
    final loaded = await remote.attention();
    expect(loaded.items, isEmpty);
    expect(loaded.snoozed.single.chatId, 'c1');
    expect(loaded.snoozed.single.until, until);
    expect(loaded.snoozed.single.revision, 3);
    // Новый демон присылает `snoozed` даже с пустым списком, поэтому действие
    // «Напомнить позже» доступно.
    expect(remote.supportsSnooze, isTrue);

    await remote.startEvents();
    await remote.eventsReady;
    final due = Completer<String>();
    final sub = remote.attentionDue.listen(due.complete);
    addTearDown(sub.cancel);

    backend.emitDue('c1');
    expect(await due.future.timeout(const Duration(seconds: 3)), 'c1');
  });

  test('pauses notifications and receives the digest', () async {
    final until = DateTime.utc(2026, 11, 28, 9);
    await remote.pauseNotifications(
      until,
      reason: NotificationPauseReason.meeting,
    );
    expect(backend.paused, [(until, NotificationPauseReason.meeting)]);
    await remote.resumeNotifications();
    expect(backend.resumed, 1);

    backend.attentionValue = AttentionSnapshot(
      revision: 7,
      items: const [],
      pause: NotificationPause(
        until: until,
        reason: NotificationPauseReason.overnight,
        revision: 4,
      ),
    );
    final loaded = await remote.attention();
    expect(loaded.notificationsPaused, isTrue);
    expect(loaded.pause?.reason, NotificationPauseReason.overnight);
    expect(remote.supportsPause, isTrue);

    await remote.startEvents();
    await remote.eventsReady;
    final digest = Completer<AttentionDigest>();
    final sub = remote.pauseDigestDue.listen(digest.complete);
    addTearDown(sub.cancel);

    backend.emitPauseDigest(
      const AttentionDigest(
        items: [
          AttentionDigestItem(
            chatId: 'c1',
            hostId: 'local',
            title: 'Chat',
            unreadMessages: 2,
          ),
        ],
      ),
    );
    final pushed = await digest.future.timeout(const Duration(seconds: 3));
    expect(pushed.newMessages, 2);
    expect(pushed.items.single.chatId, 'c1');
  });

  test('reads the attention digest', () async {
    backend.digestValue = const AttentionDigest(
      items: [
        AttentionDigestItem(
          chatId: 'c1',
          hostId: 'local',
          title: 'Test chat',
          unreadMessages: 4,
          finishedTurns: 2,
          approvals: 1,
          problems: 1,
        ),
      ],
    );

    final digest = await remote.attentionDigest();

    expect(digest.newMessages, 4);
    expect(digest.finishedTurns, 2);
    expect(digest.approvals, 1);
    expect(digest.problems, 1);
    expect(digest.items.single.chatId, 'c1');
  });

  test('streams draft changes from another client', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final changed = Completer<String>();
    final sub = remote.chatStore.watchDraftChanges().listen((chatId) {
      if (!changed.isCompleted) changed.complete(chatId);
    });
    addTearDown(sub.cancel);

    await remote.chatStore.saveDraft(
      'c1',
      const ChatDraft(text: 'from another client'),
    );

    expect(await changed.future.timeout(const Duration(seconds: 3)), 'c1');
  });

  test('streams SSE events into typed streams', () async {
    final events = <AgentEvent>[];
    final chatEvents = <AgentEvent>[];
    final approvals = <ApprovalRequest>[];
    final eventsSub = remote.events.listen(events.add);
    final chatSub = remote.session('c1').events.listen(chatEvents.add);
    final approvalsSub = remote.approvals.listen(approvals.add);
    addTearDown(eventsSub.cancel);
    addTearDown(chatSub.cancel);
    addTearDown(approvalsSub.cancel);

    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));
    await remote.syncChatSubscriptions();
    backend
      ..emit(const AgentTurnStarted('c1'))
      // Чужой чат не подписан: его тяжёлое событие не должно дойти до окна.
      ..emit(const AgentUsageUpdated('c2', 999, 32000))
      ..emit(
        const AgentUsageUpdated('c1', 123, 32000, contextWindowKnown: false),
      )
      ..emit(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Глобальный поток получает лёгкие события всех чатов и тяжёлые только
    // подписанного. usage чужого чата отфильтрован на сервере.
    expect(events.whereType<AgentTurnStarted>(), hasLength(1));
    final usage = events.whereType<AgentUsageUpdated>().single;
    expect(usage.chatId, 'c1');
    expect(usage.contextWindowKnown, false);
    expect(chatEvents.whereType<AgentUsageUpdated>().single.chatId, 'c1');
    expect(approvals.single.id, 'a1');
    expect(approvals.single.risk, ApprovalRisk.destructive);
    expect(approvals.single.requiresTrustedDevice, isTrue);
  });

  test('streams answer draft changes for an open card', () async {
    final drafts = <InteractionDraftChange>[];
    final draftsSub = remote.interactionDrafts.listen(drafts.add);
    // Подписка на чат нужна и для тяжёлых событий: черновик карточки идёт
    // только открытому экрану.
    final chatEvents = <AgentEvent>[];
    final chatSub = remote.session('c1').events.listen(chatEvents.add);
    addTearDown(draftsSub.cancel);
    addTearDown(chatSub.cancel);

    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));
    await remote.syncChatSubscriptions();
    backend.emit(
      const UserQuestion(
        id: 'q1',
        chatId: 'c1',
        text: 'continue?',
        answerDraft: InteractionDraft(
          text: 'started here',
          revision: 1,
          authorDeviceName: 'Mac',
          own: true,
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      remote.pendingQuestionsSync('c1').single.answerDraft.text,
      'started here',
    );

    backend.emit(
      const InteractionDraftChange(
        kind: InteractionDraftKind.question,
        cardId: 'q1',
        chatId: 'c1',
        draft: InteractionDraft(
          text: 'finished on the phone',
          revision: 2,
          authorDeviceName: 'iPhone',
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(drafts, hasLength(1));
    expect(drafts.single.cardId, 'q1');
    expect(drafts.single.draft.text, 'finished on the phone');
    expect(drafts.single.draft.authorDeviceName, 'iPhone');
    // Снимок карточки обновлён событием: следующий GET не нужен.
    expect(remote.pendingQuestionsSync('c1').single.answerDraft.revision, 2);
  });

  test('chat event stream supports several listeners', () async {
    final session = remote.session('c1');
    final stream = session.events;
    final first = <AgentEvent>[];
    final second = <AgentEvent>[];
    final firstSub = stream.listen(first.add);
    final secondSub = stream.listen(second.add);
    addTearDown(firstSub.cancel);
    addTearDown(secondSub.cancel);

    await remote.startEvents();
    await remote.eventsReady.timeout(const Duration(seconds: 3));
    await remote.syncChatSubscriptions();
    backend.emit(const AgentTextDelta('c1', 'hello'));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Подписка на сервере одна, но событие получают все слушатели потока.
    expect(first.whereType<AgentTextDelta>(), hasLength(1));
    expect(second.whereType<AgentTextDelta>(), hasLength(1));
  });

  test('delivers chat deletion to the open chat session', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final session = remote.session('c1');
    final deleted = Completer<AgentChatDeleted>();
    final sub = session.events.listen((event) {
      if (event is AgentChatDeleted && !deleted.isCompleted) {
        deleted.complete(event);
      }
    });
    addTearDown(sub.cancel);

    final ids = await remote.deleteChat('c1');

    expect(ids, ['c1']);
    final event = await deleted.future.timeout(const Duration(seconds: 3));
    expect(event.chatId, 'c1');
  });

  test('applies queue and live turn snapshots from SSE', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final session = remote.session('c1');
    final queueChanged = Completer<void>();
    final snapshotSeen = Completer<void>();
    final sub = session.events.listen((event) {
      if (event is AgentQueueChanged && !queueChanged.isCompleted) {
        queueChanged.complete();
      }
      if (event is AgentTurnSnapshot && !snapshotSeen.isCompleted) {
        snapshotSeen.complete();
      }
    });
    addTearDown(sub.cancel);
    await remote.syncChatSubscriptions();

    backend.emit(
      AgentQueueChanged('c1', [
        const QueuedPrompt.user('queued', kind: QueuedPromptKind.queue),
      ], revision: 3),
    );
    await queueChanged.future.timeout(const Duration(seconds: 3));
    expect(session.queue.single.text, 'queued');
    expect(session.queue.single.kind, QueuedPromptKind.queue);
    expect(session.queueRevision, 3);

    backend.emit(
      const AgentTurnSnapshot(
        'c1',
        text: 'partial',
        reasoning: 'thinking',
        pauseRequested: true,
      ),
    );
    await snapshotSeen.future.timeout(const Duration(seconds: 3));
    expect(session.turnSnapshot.text, 'partial');
    expect(session.turnSnapshot.reasoning, 'thinking');
    expect(session.turnSnapshot.pauseRequested, isTrue);
    expect(session.isRunning, isTrue);
  });

  test('a paused turn stays resumable after the SSE event', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final session = remote.session('c1');
    final pauseChanged = Completer<AgentPauseChanged>();
    final finished = Completer<AgentTurnFinished>();
    final sub = session.events.listen((event) {
      if (event is AgentPauseChanged && !pauseChanged.isCompleted) {
        pauseChanged.complete(event);
      }
      if (event is AgentTurnFinished && !finished.isCompleted) {
        finished.complete(event);
      }
    });
    addTearDown(sub.cancel);
    await remote.syncChatSubscriptions();

    backend.emit(const AgentPauseChanged('c1', requested: true));
    expect(
      (await pauseChanged.future.timeout(const Duration(seconds: 3))).requested,
      isTrue,
    );

    backend.emit(const AgentTurnFinished('c1', TurnEnd.paused));
    expect(
      (await finished.future.timeout(const Duration(seconds: 3))).end,
      TurnEnd.paused,
    );
    expect(session.isRunning, isFalse);
    expect(session.turnSnapshot.paused, isTrue);
  });

  test('keeps a durable turn recovery offer from SSE', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final session = remote.session('c1');
    final seen = Completer<AgentTurnSnapshot>();
    final sub = session.events.listen((event) {
      if (event is AgentTurnSnapshot && !seen.isCompleted) {
        seen.complete(event);
      }
    });
    addTearDown(sub.cancel);
    await remote.syncChatSubscriptions();

    backend.emit(
      const AgentTurnSnapshot(
        'c1',
        isRunning: false,
        recovery: TurnRecovery(
          chatId: 'c1',
          status: TurnCheckpointStatus.interrupted,
          step: 2,
          currentToolName: 'run_command',
          queueLength: 1,
          pendingApprovals: 1,
          pendingQuestions: 0,
        ),
      ),
    );
    await seen.future.timeout(const Duration(seconds: 3));

    final recovery = session.turnSnapshot.recovery;
    expect(recovery?.isInterrupted, isTrue);
    expect(recovery?.step, 2);
    expect(recovery?.currentToolName, 'run_command');
    expect(recovery?.queueLength, 1);
    expect(recovery?.pendingApprovals, 1);
    expect(session.isRunning, isFalse);
  });

  test('keeps action origins from SSE on queue, cards and stop', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final session = remote.session('c1');
    final queueChanged = Completer<AgentQueueChanged>();
    final stopped = Completer<AgentTurnFinished>();
    final resolved = Completer<ApprovalResolved>();
    final eventSub = session.events.listen((event) {
      if (event is AgentQueueChanged && !queueChanged.isCompleted) {
        queueChanged.complete(event);
      }
      if (event is AgentTurnFinished && !stopped.isCompleted) {
        stopped.complete(event);
      }
    });
    final resolutionSub = remote.resolutions.listen((event) {
      if (event is ApprovalResolved && !resolved.isCompleted) {
        resolved.complete(event);
      }
    });
    addTearDown(eventSub.cancel);
    addTearDown(resolutionSub.cancel);
    await remote.syncChatSubscriptions();

    final origin = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 's-source',
      deviceKey: 'install-2',
      clientId: 'install-2',
      deviceName: 'Work Mac',
      at: DateTime.utc(2026, 11, 30, 14, 32),
    );
    backend.emit(
      AgentQueueChanged('c1', [
        QueuedPrompt.user('queued', id: 'q1', origin: origin),
      ], revision: 3),
    );
    final queueEvent = await queueChanged.future.timeout(
      const Duration(seconds: 3),
    );
    expect(queueEvent.queue.single.origin?.deviceName, 'Work Mac');
    expect(session.queue.single.origin, origin);

    backend.emit(
      ApprovalResolved(
        chatId: 'c1',
        requestId: 'a1',
        action: ApprovalAction.allowOnce,
        origin: origin,
      ),
    );
    final resolution = await resolved.future.timeout(
      const Duration(seconds: 3),
    );
    expect(resolution.action, ApprovalAction.allowOnce);
    expect(resolution.origin, origin);

    backend.emit(AgentTurnFinished('c1', TurnEnd.stopped, origin: origin));
    final finished = await stopped.future.timeout(const Duration(seconds: 3));
    expect(finished.end, TurnEnd.stopped);
    expect(finished.origin, origin);
  });

  test(
    'queue actions use item ids and repeat once on a stale revision',
    () async {
      await remote.startEvents();
      await remote.eventsReady;
      final session = remote.session('c1');
      final queueChanged = Completer<void>();
      final sub = session.events.listen((event) {
        if (event is AgentQueueChanged && !queueChanged.isCompleted) {
          queueChanged.complete();
        }
      });
      addTearDown(sub.cancel);
      await remote.syncChatSubscriptions();

      backend.emit(
        AgentQueueChanged('c1', const [
          QueuedPrompt.user('a', id: 'q1'),
          QueuedPrompt.user('b', id: 'q2'),
          QueuedPrompt.user('c', id: 'q3'),
        ], revision: 3),
      );
      await queueChanged.future.timeout(const Duration(seconds: 3));

      // Устаревшая ревизия: клиент перечитывает снимок и повторяет действие
      // по id, поэтому промпт всё равно отправляется сейчас.
      expect(await session.promoteQueued('q3', expectedRevision: 2), isTrue);
      expect(queueSession.promoted, ['q3']);
      // Снимок обновлён сразу, не дожидаясь SSE: следующее действие увидит
      // свежую ревизию и порядок.
      expect(session.queueRevision, 4);
      expect([for (final item in session.queue) item.id], ['q3', 'q1', 'q2']);

      // Исчезнувший элемент: повторять нечего, действие не применяется.
      final promotedBefore = [...queueSession.promoted];
      final revisionBefore = session.queueRevision;
      expect(
        await session.promoteQueued('missing', expectedRevision: 4),
        isFalse,
      );
      expect(queueSession.promoted, promotedBefore);
      expect(session.queueRevision, revisionBefore);

      // Удаление тоже адресуется id и повторяется на свежей ревизии.
      final taken = await session.takeQueued('q1', expectedRevision: 3);
      expect(taken?.text, 'a');
      expect(session.queueRevision, 5);
      expect([for (final item in session.queue) item.id], ['q3', 'q2']);

      // Удалённый ранее элемент не находится в снимке и не трогает остальные.
      final revisionAfterDelete = session.queueRevision;
      expect(await session.takeQueued('q1', expectedRevision: 5), isNull);
      expect(session.queueRevision, revisionAfterDelete);
      expect(session.queue.any((item) => item.id == 'q1'), isFalse);
    },
  );

  test(
    'treats a normally finished SSE stream as a break and reconciles',
    () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final expiresAt = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 1))
          .toIso8601String();
      final keepingOpen = Completer<void>();
      var eventsRequests = 0;
      var sessionsRequests = 0;
      final secondEvents = Completer<void>();
      final reconciled = Completer<void>();
      final reconciledAfterReconnect = Completer<void>();
      httpServer.listen((request) async {
        final path = request.uri.path;
        final response = request.response;
        if (path == '/api/v1/client/handshake') {
          response.headers.contentType = ContentType.json;
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
              'presenceRevision': 1,
            }),
          );
          await response.close();
          return;
        }
        if (path == '/api/v1/events') {
          eventsRequests++;
          response
            ..bufferOutput = false
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'text',
              'event-stream',
              charset: 'utf-8',
            )
            ..write(': connected\n\n');
          await response.flush();
          if (eventsRequests == 1) {
            // Сервер закрывает поток без ошибки: соединение кончилось по FIN,
            // статус 200 уже был, исключения нет.
            await response.close();
            return;
          }
          if (!secondEvents.isCompleted) secondEvents.complete();
          await keepingOpen.future;
          await response.close();
          return;
        }
        if (path == '/api/v1/client/sessions') {
          sessionsRequests++;
          if (!reconciled.isCompleted) reconciled.complete();
          if (secondEvents.isCompleted &&
              !reconciledAfterReconnect.isCompleted) {
            reconciledAfterReconnect.complete();
          }
          response.headers.contentType = ContentType.json;
          response.write(
            jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
          );
          await response.close();
          return;
        }
        response.statusCode = HttpStatus.notFound;
        await response.close();
      });
      final api = RemoteAgentApi(
        baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
        token: 'token',
        reconnectBaseDelay: const Duration(milliseconds: 300),
        reconnectMaxDelay: const Duration(milliseconds: 600),
        reconnectJitter: 0,
      );
      final statuses = <AgentStatus>[];
      final statusSub = api.statusChanges.listen(statuses.add);
      final reconnected = Completer<void>();
      final reconnectSub = api.reconnects.listen((_) {
        if (!reconnected.isCompleted) reconnected.complete();
      });
      addTearDown(() async {
        await statusSub.cancel();
        await reconnectSub.cancel();
        await api.dispose();
        if (!keepingOpen.isCompleted) keepingOpen.complete();
        await httpServer.close(force: true);
      });

      await api.startEvents();
      await api.eventsReady.timeout(const Duration(seconds: 3));

      // Нормальный конец первого потока: клиент обязан считать это разрывом,
      // а не жить дальше со статусом online и пропущенными событиями.
      await reconnected.future.timeout(const Duration(seconds: 3));
      expect(statuses, contains(AgentStatus.offline));
      // Пока поток не вернулся, REST-ответы не должны выдавать себя за
      // восстановление.
      expect(api.status, AgentStatus.offline);
      await reconciled.future.timeout(const Duration(seconds: 3));
      // Даём фоновой сверке после обрыва завершиться до переподключения.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final sessionsBeforeReconnect = sessionsRequests;
      expect(sessionsBeforeReconnect, greaterThanOrEqualTo(1));

      // Переподключение состоялось: поток запрошен снова, статус снова online.
      await secondEvents.future.timeout(const Duration(seconds: 3));
      expect(eventsRequests, 2);
      // События между снимком при обрыве и новым потоком могли не дойти:
      // после подключения нужен ещё один снимок.
      await reconciledAfterReconnect.future.timeout(const Duration(seconds: 3));
      expect(api.status, AgentStatus.online);
      expect(sessionsRequests, greaterThan(sessionsBeforeReconnect));
    },
  );

  test('replays missed SSE events instead of re-reading snapshots', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    var eventsRequests = 0;
    String? lastEventId;
    final replayed = Completer<void>();
    final keepingOpen = Completer<void>();
    httpServer.listen((request) async {
      final path = request.uri.path;
      final response = request.response;
      if (path == '/api/v1/client/handshake') {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'presenceRevision': 1,
            'supportsSseReplay': true,
          }),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/client/subscriptions') {
        response.statusCode = HttpStatus.noContent;
        await response.close();
        return;
      }
      if (path == '/api/v1/client/sessions') {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/events') {
        eventsRequests++;
        if (eventsRequests > 1) {
          response.headers.set('x-sse-replay', 'replayed');
        }
        response
          ..bufferOutput = false
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          )
          ..write(': connected\n\n');
        if (eventsRequests == 1) {
          response.write(
            'id: instance-1:1\n'
            'event: turnStarted\n'
            'data: {"chatId":"c1","eventId":"instance-1:1","seq":1}\n\n',
          );
          await response.flush();
          await response.close();
          return;
        }
        lastEventId = request.headers.value('Last-Event-ID');
        response.write(
          'id: instance-1:2\n'
          'event: turnFinished\n'
          'data: {"chatId":"c1","end":"completed","eventId":"instance-1:2","seq":2}\n\n',
        );
        await response.flush();
        if (!replayed.isCompleted) replayed.complete();
        await keepingOpen.future;
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    });
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'token',
      reconnectBaseDelay: const Duration(milliseconds: 20),
      reconnectMaxDelay: const Duration(milliseconds: 40),
      reconnectJitter: 0,
    );
    var reconnects = 0;
    var resumes = 0;
    final reconnectSub = api.reconnects.listen((_) => reconnects++);
    final resumeSub = api.resumes.listen((_) => resumes++);
    final seen = <String>[];
    final eventsSub = api.events.listen((event) {
      if (event is AgentTurnStarted) seen.add('started');
      if (event is AgentTurnFinished) seen.add('finished');
    });
    addTearDown(() async {
      await reconnectSub.cancel();
      await resumeSub.cancel();
      await eventsSub.cancel();
      await api.dispose();
      if (!keepingOpen.isCompleted) keepingOpen.complete();
      await httpServer.close(force: true);
    });

    await api.startEvents();
    await api.eventsReady.timeout(const Duration(seconds: 3));
    await replayed.future.timeout(const Duration(seconds: 3));
    // Событие из первого потока успело прийти до обрыва.
    expect(seen, ['started']);
    expect(lastEventId, 'instance-1:1');
    expect(api.supportsSseReplay, isTrue);

    // Повтор применил пропущенное событие без полного перечитывания чата.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(seen, ['started', 'finished']);
    expect(api.runningChatIds, isEmpty);
    expect(api.status, AgentStatus.online);
    expect(reconnects, 0);
    // Лёгкий сигнал даёт экрану шанс перечитать то, что не успело
    // загрузиться до обрыва, не перезагружая остальное.
    expect(resumes, 1);
  });

  test('an unknown turn end from a newer daemon does not break SSE', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    final keepingOpen = Completer<void>();
    httpServer.listen((request) async {
      final path = request.uri.path;
      final response = request.response;
      if (path == '/api/v1/client/handshake') {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'presenceRevision': 1,
            'supportsSseReplay': true,
          }),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/client/subscriptions') {
        response.statusCode = HttpStatus.noContent;
        await response.close();
        return;
      }
      if (path == '/api/v1/client/sessions') {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/events') {
        response
          ..bufferOutput = false
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          )
          ..write(': connected\n\n')
          ..write(
            'id: instance-1:1\n'
            'event: turnStarted\n'
            'data: {"chatId":"c1","eventId":"instance-1:1","seq":1}\n\n',
          )
          ..write(
            'id: instance-1:2\n'
            'event: turnFinished\n'
            'data: {"chatId":"c1","end":"paused","eventId":"instance-1:2","seq":2}\n\n',
          )
          // Значение, которого эта сборка клиента ещё не знает.
          ..write(
            'id: instance-1:3\n'
            'event: turnFinished\n'
            'data: {"chatId":"c1","end":"future-end","eventId":"instance-1:3","seq":3}\n\n',
          );
        await response.flush();
        await keepingOpen.future;
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    });
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'token',
      reconnectBaseDelay: const Duration(milliseconds: 20),
      reconnectMaxDelay: const Duration(milliseconds: 40),
      reconnectJitter: 0,
    );
    final ends = <TurnEnd>[];
    final seen = Completer<void>();
    final eventsSub = api.events.listen((event) {
      if (event is AgentTurnFinished) {
        ends.add(event.end);
        if (ends.length == 2 && !seen.isCompleted) seen.complete();
      }
    });
    addTearDown(() async {
      await eventsSub.cancel();
      await api.dispose();
      if (!keepingOpen.isCompleted) keepingOpen.complete();
      await httpServer.close(force: true);
    });

    await api.startEvents();
    await seen.future.timeout(const Duration(seconds: 3));

    // Неизвестный конец не тянет за собой исключение и не оставляет ход
    // «идущим»: поток продолжает жить, а состояние снимается.
    expect(ends, [TurnEnd.paused, TurnEnd.stopped]);
    expect(api.runningChatIds, isEmpty);
  });

  test('reconciles when the server rejects SSE replay', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    var eventsRequests = 0;
    var sessionsRequests = 0;
    final resetSent = Completer<void>();
    final keepingOpen = Completer<void>();
    httpServer.listen((request) async {
      final path = request.uri.path;
      final response = request.response;
      if (path == '/api/v1/client/handshake') {
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'presenceRevision': 1,
            'supportsSseReplay': true,
          }),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/client/subscriptions') {
        response.statusCode = HttpStatus.noContent;
        await response.close();
        return;
      }
      if (path == '/api/v1/client/sessions') {
        sessionsRequests++;
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
        await response.close();
        return;
      }
      if (path == '/api/v1/events') {
        eventsRequests++;
        if (eventsRequests > 1) {
          response.headers.set('x-sse-replay', 'reset');
        }
        response
          ..bufferOutput = false
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          )
          ..write(': connected\n\n');
        if (eventsRequests == 1) {
          response.write(
            'id: instance-1:1\n'
            'event: turnStarted\n'
            'data: {"chatId":"c1","eventId":"instance-1:1","seq":1}\n\n',
          );
          await response.flush();
          await response.close();
          return;
        }
        response.write(
          'event: reset\n'
          'data: {"reason":"expired","instanceId":"instance-1"}\n\n',
        );
        await response.flush();
        if (!resetSent.isCompleted) resetSent.complete();
        await keepingOpen.future;
        await response.close();
        return;
      }
      response.statusCode = HttpStatus.notFound;
      await response.close();
    });
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'token',
      reconnectBaseDelay: const Duration(milliseconds: 20),
      reconnectMaxDelay: const Duration(milliseconds: 40),
      reconnectJitter: 0,
    );
    var reconnects = 0;
    final reconnectSub = api.reconnects.listen((_) => reconnects++);
    addTearDown(() async {
      await reconnectSub.cancel();
      await api.dispose();
      if (!keepingOpen.isCompleted) keepingOpen.complete();
      await httpServer.close(force: true);
    });

    await api.startEvents();
    await api.eventsReady.timeout(const Duration(seconds: 3));
    await resetSent.future.timeout(const Duration(seconds: 3));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(reconnects, greaterThanOrEqualTo(1));
    expect(sessionsRequests, greaterThanOrEqualTo(1));
  });

  test(
    'does not leak unhandled errors when the server is gone after a break',
    () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final expiresAt = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 1))
          .toIso8601String();
      final firstEvents = Completer<void>();
      httpServer.listen((request) async {
        final path = request.uri.path;
        final response = request.response;
        if (path == '/api/v1/client/handshake') {
          response.headers.contentType = ContentType.json;
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
              'presenceRevision': 1,
            }),
          );
          await response.close();
          return;
        }
        if (path == '/api/v1/events') {
          response
            ..bufferOutput = false
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType(
              'text',
              'event-stream',
              charset: 'utf-8',
            )
            ..write(': connected\n\n');
          await response.flush();
          await response.close();
          if (!firstEvents.isCompleted) firstEvents.complete();
          return;
        }
        response.statusCode = HttpStatus.notFound;
        await response.close();
      });
      final api = RemoteAgentApi(
        baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
        token: 'token',
        reconnectBaseDelay: const Duration(milliseconds: 50),
        reconnectMaxDelay: const Duration(milliseconds: 100),
        reconnectJitter: 0,
      );
      addTearDown(api.dispose);

      await api.startEvents();
      await api.eventsReady.timeout(const Duration(seconds: 3));
      await firstEvents.future.timeout(const Duration(seconds: 3));
      // Сервер ушёл целиком: сверка после обрыва и переподключение бьются в
      // закрытый порт. Необработанные ошибки фоновых футур уронили бы тест.
      await httpServer.close(force: true);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(api.status, AgentStatus.offline);
    },
  );

  test('stops SSE reconnects after an unauthorized response', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var requests = 0;
    httpServer.listen((request) {
      requests++;
      request.response.statusCode = HttpStatus.unauthorized;
      request.response.close();
    });
    final unauthorized = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'bad',
      reconnectBaseDelay: const Duration(milliseconds: 10),
      reconnectMaxDelay: const Duration(milliseconds: 40),
      reconnectJitter: 0,
    );
    addTearDown(() async {
      await unauthorized.dispose();
      await httpServer.close(force: true);
    });

    await unauthorized.startEvents();
    await Future<void>.delayed(const Duration(milliseconds: 150));

    expect(requests, 1);
    expect(unauthorized.status, AgentStatus.offline);
  });

  test('grows the SSE reconnect delay between failed attempts', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final attempts = <DateTime>[];
    httpServer.listen((request) {
      attempts.add(DateTime.now());
      request.response.statusCode = HttpStatus.internalServerError;
      request.response.close();
    });
    final retrying = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'token',
      reconnectBaseDelay: const Duration(milliseconds: 30),
      reconnectMaxDelay: const Duration(milliseconds: 120),
      reconnectJitter: 0,
    );
    addTearDown(() async {
      await retrying.dispose();
      await httpServer.close(force: true);
    });

    await retrying.startEvents();
    await Future<void>.delayed(const Duration(milliseconds: 700));

    expect(attempts.length, greaterThanOrEqualTo(3));
    final firstGap = attempts[1].difference(attempts.first).inMilliseconds;
    final secondGap = attempts[2].difference(attempts[1]).inMilliseconds;
    expect(secondGap, greaterThan(firstGap));
  });

  test('drains a failed SSE response before reconnecting', () async {
    final errorBody = StreamController<List<int>>();
    final bodyListened = Completer<void>();
    final secondEvents = Completer<void>();
    var bodyCancelled = false;
    errorBody
      ..onListen = () {
        if (!bodyListened.isCompleted) bodyListened.complete();
      }
      ..onCancel = () {
        bodyCancelled = true;
      };
    addTearDown(() async {
      if (!errorBody.isClosed) await errorBody.close();
    });

    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    final fake = _FakeSseClient(
      handshakeBody: jsonEncode({
        'sessionId': 's1',
        'instanceId': 'instance-1',
        'deviceId': 'device-1',
        'protocol': 1,
        'expiresAt': expiresAt,
        'heartbeatIntervalMs': 60000,
        'presenceRevision': 1,
      }),
      eventsResponse: (attempt) {
        if (attempt > 1) {
          if (!secondEvents.isCompleted) secondEvents.complete();
          return http.StreamedResponse(
            Stream<List<int>>.empty(),
            HttpStatus.ok,
          );
        }
        return http.StreamedResponse(
          errorBody.stream,
          HttpStatus.serviceUnavailable,
        );
      },
    );
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:1'),
      token: _token,
      client: fake,
      reconnectBaseDelay: const Duration(milliseconds: 100),
      reconnectMaxDelay: const Duration(milliseconds: 200),
      reconnectJitter: 0,
    );
    addTearDown(api.dispose);

    await api.startEvents();
    // Ошибка SSE дочитывается, а не бросается как есть: иначе соединение
    // остаётся висеть, и повторные 5xx копят сокеты.
    await bodyListened.future.timeout(const Duration(seconds: 2));
    expect(bodyCancelled, isFalse);

    errorBody.add(utf8.encode('{"error":{"code":"events_failed"}}'));
    await errorBody.close();

    // Переподключение начинается только после того, как тело дочитано.
    await secondEvents.future.timeout(const Duration(seconds: 2));
    expect(fake.eventsRequests, greaterThanOrEqualTo(2));
  });

  test('lists client sessions and keeps the current one marked', () async {
    final sessions = await remote.refreshClientSessions();

    expect(sessions, hasLength(1));
    expect(sessions.single.current, isTrue);
    // Список отдаёт fingerprint, а не сырой id: для UI этого достаточно, а
    // продолжение сессии по одному id без секрета запрещено.
    expect(sessions.single.id, isNot(remote.sessionId));
    expect(sessions.single.id, hasLength(8));
  });

  test('monitor mode is read-only and not counted as presence', () async {
    final monitor = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      mode: ClientSessionMode.monitor,
    );
    addTearDown(monitor.dispose);

    final sessions = await monitor.refreshClientSessions();
    final current = sessions.singleWhere((session) => session.current);
    expect(monitor.supportsMonitor, isTrue);
    expect(current.mode, ClientSessionMode.monitor);
    expect(current.isMonitor, isTrue);
    expect(current.active, isFalse);
    expect(current.attention, isFalse);

    // Любое изменение общих данных отклоняется сервером до маршрута.
    await expectLater(
      monitor.resetSettings(),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'monitor_read_only',
        ),
      ),
    );
  });

  test('monitor shares the paired device credential of its profile', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => httpServer.close(force: true));
    Map<String, dynamic>? handshake;
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response..headers.contentType = ContentType.json;
      if (request.uri.path == '/api/v1/client/handshake') {
        handshake = body.isEmpty
            ? null
            : jsonDecode(body) as Map<String, dynamic>;
        response.write(
          jsonEncode({
            'sessionId': 'monitor-session',
            'resumeSecret': 'resume',
            'instanceId': 'instance-1',
            'deviceId': 'tablet',
            'clientId': 'tablet',
            'protocol': 1,
            'mode': 'monitor',
            'supportsMonitor': true,
            'expiresAt': DateTime.now()
                .add(const Duration(minutes: 5))
                .toUtc()
                .toIso8601String(),
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (request.uri.path == '/api/v1/client/sessions') {
        response.write(
          jsonEncode({'sessions': [], 'currentSessionId': 'monitor-session'}),
        );
      } else {
        response
          ..statusCode = HttpStatus.notFound
          ..write(
            jsonEncode({
              'error': {'code': 'not_found', 'message': 'unknown endpoint'},
            }),
          );
      }
      await response.close();
    });
    final credentials = MemoryDeviceCredentialStore();
    await credentials.write('profile-1.deviceCredential', 'device-secret');
    final monitor = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      mode: ClientSessionMode.monitor,
      deviceCredentials: credentials,
      sessionKey: 'profile-1.monitor',
      deviceCredentialSessionKey: 'profile-1',
    );
    addTearDown(monitor.dispose);

    await monitor.refreshClientSessions();

    expect(handshake?['mode'], 'monitor');
    expect(handshake?['deviceToken'], 'device-secret');
  });

  test('closes another screen by its fingerprint', () async {
    final second = RemoteAgentApi(baseUri: remote.baseUri, token: _token);
    addTearDown(second.dispose);
    // Первый запрос второго клиента создаёт его сессию.
    await second.refreshClientSessions();

    final before = await remote.refreshClientSessions();
    expect(before, hasLength(2));
    final other = before.firstWhere((session) => !session.current);

    await remote.closeClientSession(other.id);

    final after = await remote.refreshClientSessions();
    expect(after, hasLength(1));
    expect(after.single.current, isTrue);
  });

  test('hands off a chat and makes the source read-only', () async {
    final phone = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      capabilities: const DeviceCapabilities(
        handoff: true,
        approvalActions: true,
      ),
      clientHeaders: const {
        'x-client-id': 'phone-install',
        'x-client-app': 'ProbablyWorks',
        'x-client-package': 'probably_works',
        'x-client-version': '1.0.0',
        'x-client-build': '1',
        'x-client-platform': 'android',
        'x-client-name': 'Phone',
      },
    );
    addTearDown(phone.dispose);
    await phone.refreshClientSessions();
    await phone.startEvents();
    await phone.eventsReady.timeout(const Duration(seconds: 2));

    final sessions = await remote.refreshClientSessions();
    final target = sessions.firstWhere((session) => !session.current);
    final requested = phone.handoffEvents
        .where((event) => event is ClientHandoffRequested)
        .cast<ClientHandoffRequested>()
        .first;
    final accepted = phone.handoffEvents
        .where((event) => event is ClientHandoffAccepted)
        .cast<ClientHandoffAccepted>()
        .first;

    final request = await remote.requestHandoff(
      'c1',
      targetSessionId: target.id,
      mode: ClientHandoffMode.move,
    );
    final incoming = await requested.timeout(const Duration(seconds: 3));
    expect(incoming.request.id, request.id);
    expect(incoming.request.chatId, 'c1');
    expect(incoming.request.chatTitle, 'Test chat');

    await phone.acceptHandoff(request.id);
    final done = await accepted.timeout(const Duration(seconds: 3));
    expect(done.chatId, 'c1');
    expect(done.mode, ClientHandoffMode.move);
    expect(done.byCurrentSession, isTrue);
    expect(done.canRelease, isTrue);

    final sourceSnapshot = await remote.refreshHandoffs();
    expect(sourceSnapshot.ownerOf('c1')?.ownedByCurrent, isFalse);
    final targetSnapshot = await phone.refreshHandoffs();
    expect(targetSnapshot.ownerOf('c1')?.ownedByCurrent, isTrue);

    await expectLater(
      remote.send('c1', 'from the old screen'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'chat_handed_off',
        ),
      ),
    );
    await phone.send('c1', 'from the new screen');
  });

  test('hands off the whole workspace and restores its chats', () async {
    final phone = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      capabilities: const DeviceCapabilities(
        handoff: true,
        workspace: true,
        approvalActions: true,
      ),
      clientHeaders: const {
        'x-client-id': 'workspace-phone',
        'x-client-app': 'ProbablyWorks',
        'x-client-package': 'probably_works',
        'x-client-version': '1.0.0',
        'x-client-build': '1',
        'x-client-platform': 'android',
        'x-client-name': 'Workspace Phone',
      },
    );
    addTearDown(phone.dispose);
    await phone.refreshClientSessions();
    await phone.startEvents();
    await phone.eventsReady.timeout(const Duration(seconds: 2));

    // Источник сообщает рабочую область: открытые чаты и активный проект.
    await remote.sendJson(
      'PUT',
      '/client/session',
      body: {
        'focused': true,
        'activeChatId': 'c1',
        'openChatIds': ['c1', 'c2'],
        'activeArea': 'projects',
        'activeProjectId': 'p1',
        'presenceRevision': 99,
      },
    );

    final sessions = await remote.refreshClientSessions();
    final target = sessions.firstWhere((session) => !session.current);
    final requested = phone.handoffEvents
        .where((event) => event is ClientHandoffRequested)
        .cast<ClientHandoffRequested>()
        .first;
    final accepted = phone.handoffEvents
        .where((event) => event is ClientHandoffAccepted)
        .cast<ClientHandoffAccepted>()
        .first;

    final request = await remote.requestHandoff(
      'c1',
      targetSessionId: target.id,
      workspace: true,
    );
    final incoming = await requested.timeout(const Duration(seconds: 3));
    final workspace = incoming.request.workspace;
    expect(workspace, isNotNull);
    expect(workspace!.chatCount, 2);
    expect(workspace.activeArea, ClientWorkspaceArea.projects);
    expect(workspace.activeProjectId, 'p1');
    expect(workspace.chats.map((chat) => chat.id), ['c1', 'c2']);

    await phone.acceptHandoff(request.id);
    final done = await accepted.timeout(const Duration(seconds: 3));
    expect(done.workspace?.chatCount, 2);
    expect(done.byCurrentSession, isTrue);

    final targetSnapshot = await phone.refreshHandoffs();
    expect(targetSnapshot.ownerOf('c1')?.ownedByCurrent, isTrue);
    expect(targetSnapshot.ownerOf('c2')?.ownedByCurrent, isTrue);

    await expectLater(
      remote.send('c2', 'from the old screen'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'chat_handed_off',
        ),
      ),
    );
    await phone.send('c2', 'from the restored workspace');

    await remote.cancelHandoff(request.id);
    final sourceSnapshot = await remote.refreshHandoffs();
    expect(sourceSnapshot.ownerOf('c1'), isNull);
    expect(sourceSnapshot.ownerOf('c2'), isNull);
    await remote.send('c2', 'back on the source');
  });

  test('moves a chat to another host with its workspace', () async {
    await remote.refreshClientSessions();
    expect(remote.supportsHostHandoff, isTrue);

    final preview = await remote.previewHostHandoff(
      'c1',
      targetHostId: 'ssh1',
      targetWorkspace: '/work/repo',
    );
    expect(preview.sourceHostId, 'local');
    expect(preview.targetHostId, 'ssh1');
    expect(preview.workspaceTransfer, isTrue);
    expect(preview.canTransfer, isTrue);

    final result = await remote.handoffHost(
      'c1',
      targetHostId: 'ssh1',
      targetWorkspace: '/work/repo',
      expectedRevision: 1,
    );
    expect(result.chat.hostId, 'ssh1');
    expect(result.chat.workspace, '/work/repo');
    expect(result.workspaceCopied, isTrue);
    expect(result.bytes, 42);
  });

  test('reads and renames devices from the registry', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.now().toUtc();
    final expiresAt = now.add(const Duration(minutes: 1)).toIso8601String();
    var name = 'Рабочий Mac';
    final requests = <String>[];
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add('${request.method} ${request.uri.path}');
      final response = request.response..headers.contentType = ContentType.json;
      final path = request.uri.path;
      if (path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'clientId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (path.startsWith('/api/v1/client/devices')) {
        if (request.method == 'PATCH') {
          name = (jsonDecode(body) as Map)['name'] as String;
        }
        response.write(
          jsonEncode({
            'presenceRevision': 1,
            'devices': [
              {
                'id': 'device-1',
                'name': name,
                'platform': 'macos',
                'app': 'ProbablyWorks',
                'version': '2.0.0',
                'firstSeenAt': now.toIso8601String(),
                'lastSeenAt': now.toIso8601String(),
                'online': true,
                'sessionCount': 1,
                'current': true,
              },
            ],
          }),
        );
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    final emitted = <List<ClientDeviceView>>[];
    final sub = api.clientDevices.listen(emitted.add);
    addTearDown(sub.cancel);

    final devices = await api.refreshClientDevices();
    expect(api.supportsClientDevices, isTrue);
    expect(devices.single.name, 'Рабочий Mac');
    expect(devices.single.online, isTrue);
    expect(devices.single.sessionCount, 1);
    expect(devices.single.current, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(emitted, hasLength(1));

    await api.renameClientDevice('device-1', 'Новое имя');
    await Future<void>.delayed(Duration.zero);
    expect(requests, contains('PATCH /api/v1/client/devices/device-1'));
    expect(emitted.last.single.name, 'Новое имя');
  });

  test('pairs a device and restores trust on handshake', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.now().toUtc();
    final expiresAt = now.add(const Duration(minutes: 5)).toIso8601String();
    var paired = false;
    var required = false;
    var revision = 0;
    final requests = <String>[];
    final credentials = MemoryDeviceCredentialStore();
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add('${request.method} ${request.uri.path}');
      final response = request.response..headers.contentType = ContentType.json;
      final path = request.uri.path;
      final json = body.isEmpty
          ? const <String, dynamic>{}
          : jsonDecode(body) as Map<String, dynamic>;
      if (path == '/api/v1/client/handshake') {
        paired = json['deviceToken'] == 'device-secret';
        response.write(
          jsonEncode({
            'sessionId': paired ? 'trusted-session' : 'untrusted-session',
            'resumeSecret': 'resume',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'clientId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'trusted': paired,
            'trustRequired': required,
            'trustRevision': revision,
            'trustDegraded': required && !paired,
          }),
        );
      } else if (path == '/api/v1/client/pairing/start') {
        response.write(
          jsonEncode({
            'id': 'pair-1',
            'code': 'ABCDE-FGHJK',
            'expiresAt': expiresAt,
          }),
        );
      } else if (path == '/api/v1/client/pairing/claim') {
        response.write(
          jsonEncode({
            'deviceId': 'device-1',
            'deviceToken': 'device-secret',
            'trustedAt': now.toIso8601String(),
          }),
        );
      } else if (path == '/api/v1/client/devices/trust' &&
          request.method == 'PUT') {
        required = json['required'] as bool;
        revision++;
        response.write(
          jsonEncode({
            'required': required,
            'revision': revision,
            'trustDegraded': false,
            'recoveryKeySet': required,
            'recoveryKey': required ? 'recovery-secret' : null,
          }),
        );
      } else if (path == '/api/v1/client/trust/recover') {
        required = false;
        revision++;
        response.write(jsonEncode({'required': false, 'revision': revision}));
      } else if (path.startsWith('/api/v1/client/devices')) {
        response.write(
          jsonEncode({
            'trustRequired': required,
            'trustRevision': revision,
            'trustDegraded': false,
            'devices': [
              {
                'id': 'device-1',
                'name': 'Device',
                'trusted': paired,
                'trustedAt': paired ? now.toIso8601String() : null,
                'online': true,
                'sessionCount': 1,
                'current': true,
              },
            ],
          }),
        );
      } else {
        response
          ..statusCode = HttpStatus.notFound
          ..write(
            jsonEncode({
              'error': {'code': 'not_found', 'message': 'unknown endpoint'},
            }),
          );
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      deviceCredentials: credentials,
      sessionKey: 'profile-1',
    );
    addTearDown(api.dispose);

    final devices = await api.refreshClientDevices();
    expect(api.supportsDeviceTrust, isTrue);
    expect(api.trustState.required, isFalse);
    expect(devices.single.trusted, isFalse);

    final offer = await api.startDevicePairing();
    expect(offer.code, 'ABCDE-FGHJK');
    expect(requests, contains('POST /api/v1/client/pairing/start'));

    await api.claimDevicePairing(offer.code);
    expect(
      await credentials.read('profile-1.deviceCredential'),
      'device-secret',
    );
    expect(api.sessionId, 'trusted-session');

    final update = await api.setTrustRequired(true);
    expect(update.state.required, isTrue);
    expect(update.state.revision, 1);
    expect(update.recoveryKey, 'recovery-secret');

    await api.revokeDeviceTrust('device-1');
    expect(requests, contains('DELETE /api/v1/client/devices/device-1/trust'));

    await api.recoverDeviceTrust('recovery-secret');
    expect(
      api.trustState,
      isA<DeviceTrustState>()
          .having((state) => state.required, 'required', isFalse)
          .having((state) => state.recoveryKeySet, 'recoveryKeySet', isFalse),
    );
    expect(requests, contains('POST /api/v1/client/trust/recover'));
  });

  test('pairs the current device without a code', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.now().toUtc();
    final expiresAt = now.add(const Duration(minutes: 5)).toIso8601String();
    final requests = <String>[];
    final credentials = MemoryDeviceCredentialStore();
    var paired = false;
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add('${request.method} ${request.uri.path}');
      final json = body.isEmpty
          ? const <String, dynamic>{}
          : jsonDecode(body) as Map<String, dynamic>;
      final response = request.response..headers.contentType = ContentType.json;
      if (request.uri.path == '/api/v1/client/handshake') {
        paired = paired || json['deviceToken'] == 'self-secret';
        response.write(
          jsonEncode({
            'sessionId': paired ? 'trusted-session' : 'untrusted-session',
            'resumeSecret': 'resume',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'clientId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'trusted': paired,
            'devicePaired': paired,
            'trustRequired': false,
            'trustRevision': 0,
            'canPairCurrentDevice': !paired,
          }),
        );
      } else if (request.uri.path == '/api/v1/client/devices/self/pair') {
        paired = true;
        response.write(
          jsonEncode({
            'deviceId': 'device-1',
            'deviceToken': 'self-secret',
            'trustedAt': now.toIso8601String(),
            'devicePaired': true,
            'canPairCurrentDevice': false,
          }),
        );
      } else {
        response
          ..statusCode = HttpStatus.notFound
          ..write(
            jsonEncode({
              'error': {'code': 'not_found', 'message': 'unknown endpoint'},
            }),
          );
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      deviceCredentials: credentials,
      sessionKey: 'profile-self',
    );
    addTearDown(api.dispose);

    await api.pairCurrentDevice();
    expect(api.trustState.devicePaired, isTrue);
    expect(api.trustState.canPairCurrentDevice, isFalse);
    expect(
      await credentials.read('profile-self.deviceCredential'),
      'self-secret',
    );
    expect(
      requests.where((line) => line == 'POST /api/v1/client/devices/self/pair'),
      hasLength(1),
    );
  });

  test('device_not_trusted drops the saved key and keeps offline', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response
        ..statusCode = HttpStatus.forbidden
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'error': {
              'code': 'device_not_trusted',
              'message': 'this device is not paired with the agent',
            },
          }),
        );
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final credentials = MemoryDeviceCredentialStore();
    await credentials.write('profile-drop.deviceCredential', 'device-secret');
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      deviceCredentials: credentials,
      sessionKey: 'profile-drop',
    );
    addTearDown(api.dispose);

    await expectLater(
      api.refreshClientDevices(),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'device_not_trusted',
        ),
      ),
    );
    expect(api.status, AgentStatus.offline);
    // Ключ отвергнут сервером: хранить мёртвый секрет незачем.
    expect(await credentials.read('profile-drop.deviceCredential'), isNull);
  });

  test('a store failure keeps the saved device key', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'error': {
              'code': 'device_store_unavailable',
              'message': 'cannot verify the device credential',
            },
          }),
        );
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final credentials = MemoryDeviceCredentialStore();
    await credentials.write('profile-store.deviceCredential', 'device-secret');
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      deviceCredentials: credentials,
      sessionKey: 'profile-store',
    );
    addTearDown(api.dispose);

    await expectLater(
      api.refreshClientDevices(),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'device_store_unavailable',
        ),
      ),
    );
    // Сбой хранилища — не отзыв ключа: секрет остаётся до следующей попытки.
    expect(
      await credentials.read('profile-store.deviceCredential'),
      'device-secret',
    );
  });

  test('a degraded agent tells the profile how to get back in', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response
        ..statusCode = HttpStatus.forbidden
        ..headers.contentType = ContentType.json
        ..write(
          jsonEncode({
            'error': {
              'code': 'device_trust_degraded',
              'message': 'no trusted device is left',
            },
          }),
        );
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    await expectLater(
      api.refreshClientDevices(),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'device_trust_degraded',
        ),
      ),
    );
    expect(api.status, AgentStatus.offline);
    // Интерфейс должен предложить ключ восстановления, а не просто «офлайн».
    expect(
      api.trustState,
      isA<DeviceTrustState>()
          .having((state) => state.required, 'required', isTrue)
          .having((state) => state.degraded, 'degraded', isTrue)
          .having((state) => state.devicePaired, 'devicePaired', isFalse),
    );
  });

  test('hides the device registry on a server without the routes', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.now().toUtc();
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response..headers.contentType = ContentType.json;
      if (request.uri.path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'clientId': 'device-1',
            'protocol': 1,
            'expiresAt': now.add(const Duration(minutes: 1)).toIso8601String(),
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else {
        // Старый демон: поля `devices` нет, маршрута тоже.
        response
          ..statusCode = HttpStatus.notFound
          ..write(
            jsonEncode({
              'error': {'code': 'not_found', 'message': 'unknown endpoint'},
            }),
          );
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    final before = api.supportsClientDevices;
    expect(before, isFalse);
    await expectLater(
      api.refreshClientDevices(),
      throwsA(isA<AgentApiException>()),
    );
    expect(api.supportsClientDevices, isFalse);
  });

  test('registers a device token and updates its push policy', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.utc(2026, 11, 28, 12);
    final requests = <String>[];
    var token = '';
    var policy = 'all';
    int? offset;
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      requests.add('${request.method} ${request.uri.path}');
      final response = request.response..headers.contentType = ContentType.json;
      if (request.uri.path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'clientId': 'device-1',
            'protocol': 1,
            'expiresAt': now.add(const Duration(minutes: 1)).toIso8601String(),
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (request.uri.path == '/api/v1/client/devices/device-1/push') {
        if (request.method == 'PUT') {
          final json = jsonDecode(body) as Map;
          token = json['token'] as String;
          offset = json['utcOffsetMinutes'] as int?;
        } else if (request.method == 'PATCH') {
          final json = jsonDecode(body) as Map;
          policy = json['policy'] as String;
        } else if (request.method == 'DELETE') {
          token = '';
        }
        response.write(
          jsonEncode({
            'deviceId': 'device-1',
            'push': {
              'deviceId': 'device-1',
              'policy': policy,
              'hasToken': token.isNotEmpty,
              'revision': 2,
              'platform': 'linux',
              'quietHours': {
                'enabled': true,
                'startMinutes': 23 * 60,
                'endMinutes': 7 * 60,
                'utcOffsetMinutes': 180,
              },
              'tokenUpdatedAt': now.toIso8601String(),
            },
          }),
        );
      } else if (request.uri.path ==
          '/api/v1/client/devices/device-1/push/test') {
        response.statusCode = HttpStatus.noContent;
      } else if (request.uri.path == '/api/v1/client/devices') {
        response.write(
          jsonEncode({
            'presenceRevision': 1,
            'devices': [
              {
                'id': 'device-1',
                'name': 'Рабочий Mac',
                'platform': 'linux',
                'app': 'ProbablyWorks',
                'version': '2.0.0',
                'firstSeenAt': now.toIso8601String(),
                'lastSeenAt': now.toIso8601String(),
                'online': true,
                'sessionCount': 1,
                'current': true,
                'push': {
                  'policy': policy,
                  'hasToken': token.isNotEmpty,
                  'revision': 2,
                  'quietHours': {
                    'enabled': true,
                    'startMinutes': 23 * 60,
                    'endMinutes': 7 * 60,
                    'utcOffsetMinutes': 180,
                  },
                },
              },
            ],
          }),
        );
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    final before = await api.devicePush('device-1');
    expect(api.supportsDevicePush, isTrue);
    expect(before?.hasToken, isFalse);
    expect(before?.quietHours.startMinutes, 23 * 60);

    await api.registerDevicePushToken(
      'device-1',
      'fcm-token',
      platform: 'linux',
      utcOffsetMinutes: 180,
    );
    expect(requests, contains('PUT /api/v1/client/devices/device-1/push'));
    // Смещение едет вместе с токеном: сервер не знает зону устройства.
    expect(offset, 180);
    expect(api.supportsClientDevices, isTrue);
    expect((await api.refreshClientDevices()).single.push?.hasToken, isTrue);

    await api.saveDevicePushPreferences(
      'device-1',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(
        enabled: true,
        startMinutes: 23 * 60,
        endMinutes: 7 * 60,
        utcOffsetMinutes: 180,
      ),
      expectedRevision: 1,
    );
    expect(requests, contains('PATCH /api/v1/client/devices/device-1/push'));
    final patchRequest = requests.where(
      (value) => value.startsWith('PATCH /api/v1/client/devices/device-1/push'),
    );
    expect(patchRequest, hasLength(1));

    await api.testDevicePush('device-1');
    expect(
      requests,
      contains('POST /api/v1/client/devices/device-1/push/test'),
    );
    await api.revokeDevicePushToken('device-1');
    expect(requests, contains('DELETE /api/v1/client/devices/device-1/push'));
  });

  test('presence changes from another client arrive as a snapshot', () async {
    await remote.startEvents();
    await remote.eventsReady;

    final seen = Completer<List<ClientSessionView>>();
    final sub = remote.clientSessions.listen((items) {
      final hasSecondPresence = items.any(
        (session) => session.activeChatId == 'c1',
      );
      if (items.length > 1 && hasSecondPresence && !seen.isCompleted) {
        seen.complete(items);
      }
    });
    addTearDown(sub.cancel);

    final second = RemoteAgentApi(baseUri: remote.baseUri, token: _token);
    addTearDown(second.dispose);
    second.setPresence(focused: true, activeChatId: 'c1');

    // Событие несёт снимок целиком: первый клиент не делает отдельный GET.
    final sessions = await seen.future.timeout(const Duration(seconds: 3));
    expect(sessions, hasLength(2));
    expect(
      sessions.where((session) => session.activeChatId == 'c1'),
      hasLength(1),
    );
    expect(sessions.where((session) => session.current), hasLength(1));
  });

  test('presence refresh reads the session list back', () async {
    final list = Completer<List<ClientSessionView>>();
    final sub = remote.clientSessions.listen((items) {
      if (!list.isCompleted) list.complete(items);
    });
    addTearDown(sub.cancel);

    remote.setPresence(focused: true);

    final sessions = await list.future.timeout(const Duration(seconds: 2));
    expect(sessions.single.current, isTrue);
    expect(sessions.single.focused, isTrue);
  });

  test('mirror follow publishes the anchor and can be stopped', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final second = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      capabilities: DeviceCapabilities.desktop,
      clientHeaders: const {
        'x-client-id': 'follow-second',
        'x-client-platform': 'android',
      },
    );
    addTearDown(second.dispose);
    await second.startEvents();
    await second.eventsReady;

    final sessions = await remote.refreshClientSessions();
    final target = sessions.firstWhere((session) => !session.current);
    expect(remote.supportsFollow, isTrue);

    // Источник публикует позицию; следящий экран получит её в снимке.
    final anchorSeen = Completer<void>();
    final anchorSub = remote.clientSessions.listen((items) {
      if (items.any((item) => item.current && item.lastVisibleSeq == 12) &&
          !anchorSeen.isCompleted) {
        anchorSeen.complete();
      }
    });
    addTearDown(anchorSub.cancel);
    remote.setVisibleSeq(12);
    await anchorSeen.future.timeout(const Duration(seconds: 3));

    final requested = second.handoffEvents
        .where((event) => event is ClientHandoffRequested)
        .cast<ClientHandoffRequested>()
        .first;
    final request = await remote.requestHandoff(
      'c1',
      targetSessionId: target.id,
      mode: ClientHandoffMode.mirror,
    );
    await requested.timeout(const Duration(seconds: 3));
    await second.acceptHandoff(request.id);

    final followed = await second.refreshClientSessions();
    final current = followed.firstWhere((session) => session.current);
    expect(current.followSession, isNotNull);
    final source = followed.firstWhere(
      (session) => session.id == current.followSession,
    );
    expect(source.lastVisibleSeq, 12);

    await second.stopFollowing();
    final stopped = await second.refreshClientSessions();
    expect(
      stopped.firstWhere((session) => session.current).followSession,
      isNull,
    );
  });

  test('manual control is parsed and can be changed', () async {
    await remote.startEvents();
    await remote.eventsReady;
    final second = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      clientHeaders: const {
        'x-client-id': 'install-2',
        'x-client-platform': 'android',
      },
    );
    addTearDown(second.dispose);
    await second.startEvents();
    await second.eventsReady;

    final sessions = await remote.refreshClientSessions();
    expect(remote.supportsControl, isTrue);
    expect(remote.supportsHandoff, isTrue);
    expect(remote.supportsWorkspace, isTrue);
    expect(sessions, hasLength(2));
    final currentKey = sessions.firstWhere((item) => item.current).deviceKey;
    final otherKey = sessions.firstWhere((item) => !item.current).deviceKey;

    await remote.takeControl(otherKey);
    final controlled = await remote.refreshClientSessions();
    final controlledSession = controlled.firstWhere(
      (item) => item.deviceKey == otherKey,
    );
    expect(controlledSession.control, isTrue);
    expect(controlledSession.attention, isTrue);
    expect(
      controlled.where((item) => item.control).map((item) => item.deviceKey),
      [otherKey],
    );

    await remote.releaseControl(otherKey);
    final released = await remote.refreshClientSessions();
    expect(released.any((item) => item.control), isFalse);
    expect(
      released.firstWhere((item) => item.deviceKey == currentKey).control,
      isFalse,
    );
  });

  test('a refresh with the same revision does not re-emit', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final now = DateTime.now().toUtc();
    final expiresAt = now.add(const Duration(minutes: 1)).toIso8601String();
    httpServer.listen((request) async {
      final response = request.response..headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/v1/client/handshake':
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
            }),
          );
        case '/api/v1/client/sessions':
          response.write(
            jsonEncode({
              'currentSessionId': 's1',
              'presenceRevision': 1,
              'sessions': [
                {
                  'id': 's1',
                  'deviceId': 'device-1',
                  'clientApp': 'ProbablyWorks',
                  'clientVersion': '1.0.0',
                  'clientBuild': '1',
                  'clientPlatform': 'linux',
                  'createdAt': now.toIso8601String(),
                  'lastSeenAt': now.toIso8601String(),
                  'expiresAt': expiresAt,
                  'focused': true,
                  'online': true,
                  'current': true,
                },
              ],
            }),
          );
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    final emitted = <List<ClientSessionView>>[];
    final sub = api.clientSessions.listen(emitted.add);
    addTearDown(sub.cancel);

    await api.refreshClientSessions();
    await api.refreshClientSessions();
    await Future<void>.delayed(Duration.zero);

    // Подписчик, который сам запросил снимок, не должен получать событие с
    // тем же `presenceRevision`: иначе мост уведомлений пересматривал бы
    // очередь бесконечно.
    expect(emitted, hasLength(1));
    expect(emitted.single.single.current, isTrue);
  });

  test('sends visibility, the end position and interaction age', () async {
    final presence = <Map<String, dynamic>>[];
    final firstReceived = Completer<void>();
    final secondReceived = Completer<void>();
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      final path = request.uri.path;
      if (path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (path == '/api/v1/client/sessions') {
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
      } else if (path == '/api/v1/client/session' && request.method == 'PUT') {
        presence.add(jsonDecode(body) as Map<String, dynamic>);
        if (presence.length == 1 && !firstReceived.isCompleted) {
          firstReceived.complete();
        }
        if (presence.length == 2 && !secondReceived.isCompleted) {
          secondReceived.complete();
        }
        response.write(jsonEncode({'expiresAt': expiresAt}));
      } else if (path == '/api/v1/client/session' &&
          request.method == 'DELETE') {
        response.statusCode = HttpStatus.noContent;
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    api.setPresence(
      focused: true,
      activeChatId: 'c1',
      visibility: ClientVisibility.foreground,
      activeChatAtEnd: false,
    );
    await firstReceived.future.timeout(const Duration(seconds: 2));
    expect(presence.first['visibility'], 'foreground');
    expect(presence.first['activeChatAtEnd'], isFalse);
    // Без явного взаимодействия возраст не выдумывается: старый сервер не
    // должен получить поле, которого не понимает.
    expect(presence.first.containsKey('idleMs'), isFalse);

    api.noteInteraction();
    await secondReceived.future.timeout(const Duration(seconds: 2));
    expect(presence.last['idleMs'], isA<int>());
    expect(presence.last['idleMs'], greaterThanOrEqualTo(0));
  });

  test('serializes presence and sends the latest revision in order', () async {
    final presence = <Map<String, dynamic>>[];
    final firstStarted = Completer<void>();
    final releaseFirst = Completer<void>();
    final secondReceived = Completer<void>();
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      final path = request.uri.path;
      if (path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'presenceRevision': 4,
          }),
        );
      } else if (path == '/api/v1/chats') {
        response.write(jsonEncode({'chats': <Object>[]}));
      } else if (path == '/api/v1/client/sessions') {
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
      } else if (path == '/api/v1/client/session' && request.method == 'PUT') {
        presence.add(jsonDecode(body) as Map<String, dynamic>);
        if (presence.length == 1) {
          firstStarted.complete();
          await releaseFirst.future;
        }
        if (presence.length == 2 && !secondReceived.isCompleted) {
          secondReceived.complete();
        }
        response.write(jsonEncode({'expiresAt': expiresAt}));
      } else if (path == '/api/v1/client/session' &&
          request.method == 'DELETE') {
        response.statusCode = HttpStatus.noContent;
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    // Присутствие уходит до любого другого запроса: рукопожатие внутри
    // отправки возвращает ревизию 4, и первый снимок должен быть новее неё.
    api.setPresence(focused: true, activeChatId: 'a');
    await firstStarted.future.timeout(const Duration(seconds: 2));

    // Второе изменение приходит, пока первый запрос ещё не завершён.
    api.setPresence(clearActiveChat: true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(presence, hasLength(1));

    releaseFirst.complete();
    await secondReceived.future.timeout(const Duration(seconds: 2));

    expect(presence, hasLength(2));
    // Ревизия продолжает серверную после рукопожатия, а порядок запросов
    // совпадает с порядком изменений: устаревшее состояние не уходит позже.
    expect(presence.first, {
      'focused': true,
      'activeChatId': 'a',
      'presenceRevision': 5,
    });
    expect(presence[1], {
      'focused': true,
      'activeChatId': null,
      'presenceRevision': 6,
    });
  });

  test('a presence response advances a lagging revision', () async {
    final revisions = <int>[];
    final flushed = Completer<void>();
    final secondReceived = Completer<void>();
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      final path = request.uri.path;
      if (path == '/api/v1/client/handshake') {
        response.write(
          jsonEncode({
            'sessionId': 's1',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': expiresAt,
            'heartbeatIntervalMs': 60000,
            'presenceRevision': 0,
          }),
        );
      } else if (path == '/api/v1/client/sessions') {
        // Чтение списка идёт после отправки присутствия: к этому моменту
        // клиент уже разобрал ответ и обновил ревизию.
        if (!flushed.isCompleted) flushed.complete();
        response.write(
          jsonEncode({'currentSessionId': 's1', 'sessions': <Object>[]}),
        );
      } else if (path == '/api/v1/client/session' && request.method == 'PUT') {
        final map = jsonDecode(body) as Map<String, dynamic>;
        final revision = map['presenceRevision']! as int;
        revisions.add(revision);
        if (revisions.length == 2 && !secondReceived.isCompleted) {
          secondReceived.complete();
        }
        response.write(
          jsonEncode({
            'expiresAt': expiresAt,
            // Сессию делит другая вкладка: сервер уже принял ревизию 40 и
            // отклоняет наш снимок, возвращая принятое значение.
            'presenceRevision': revisions.length == 1 ? 40 : revision,
          }),
        );
      } else if (path == '/api/v1/client/session' &&
          request.method == 'DELETE') {
        response.statusCode = HttpStatus.noContent;
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    api.setPresence(focused: true);
    await flushed.future.timeout(const Duration(seconds: 2));

    api.setPresence(clearActiveChat: true);
    await secondReceived.future.timeout(const Duration(seconds: 2));

    // Первый снимок отклонён как устаревший, но ответ вернул 40, поэтому
    // следующая отправка идёт с 41 и снова попадает в состояние сервера.
    expect(revisions, [1, 41]);
  });

  test(
    'a stale session list response does not overwrite a newer one',
    () async {
      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var sessionsCalls = 0;
      final firstStarted = Completer<void>();
      final expiresAt = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 1))
          .toIso8601String();
      Map<String, Object?> sessionJson(String id) => {
        'id': id,
        'deviceId': 'device-$id',
        'clientApp': 'ProbablyWorks',
        'clientVersion': '1.0.0',
        'clientBuild': '1',
        'clientPlatform': 'web',
        'createdAt': expiresAt,
        'lastSeenAt': expiresAt,
        'expiresAt': expiresAt,
        'focused': false,
        'online': true,
        'current': id == 's1',
      };
      httpServer.listen((request) async {
        await request.drain<void>();
        final response = request.response;
        response.headers.contentType = ContentType.json;
        if (request.uri.path == '/api/v1/client/handshake') {
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
            }),
          );
        } else if (request.uri.path == '/api/v1/client/sessions') {
          sessionsCalls++;
          final call = sessionsCalls;
          if (call == 1) firstStarted.complete();
          // Первый ответ медленнее: он приходит позже и содержит старый снимок.
          await Future<void>.delayed(
            Duration(milliseconds: call == 1 ? 150 : 10),
          );
          final ids = call == 1 ? ['s1', 's2'] : ['s1', 's2', 's3'];
          response.write(
            jsonEncode({
              'currentSessionId': 's1',
              'sessions': [for (final id in ids) sessionJson(id)],
            }),
          );
        } else {
          response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      addTearDown(() => httpServer.close(force: true));
      final api = RemoteAgentApi(
        baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
        token: _token,
      );
      addTearDown(api.dispose);
      final emitted = <List<ClientSessionView>>[];
      final sub = api.clientSessions.listen(emitted.add);
      addTearDown(sub.cancel);

      final first = api.refreshClientSessions();
      await firstStarted.future;
      final second = api.refreshClientSessions();
      final results = await Future.wait([first, second]);

      // Старый ответ не попал в поток: остался только свежий снимок на три экрана.
      expect(emitted, hasLength(1));
      expect(emitted.single, hasLength(3));
      // И вызывающему тоже не отдан устаревший снимок на два экрана.
      expect(results.first, hasLength(3));
      expect(results.last, hasLength(3));
    },
  );

  test('handshakes and exposes the session and instance ids', () async {
    await remote.chats();

    expect(remote.sessionId, isNotNull);
    expect(remote.instanceId, isNotNull);
  });

  test('reuses the stored session for a new client instance', () async {
    final store = MemoryClientSessionStore();
    final first = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      sessionStore: store,
      sessionKey: 'profile-1',
    );
    addTearDown(first.dispose);
    await first.chats();
    final sessionId = first.sessionId;
    expect(sessionId, isNotNull);
    expect(store.read('profile-1.resume'), isNotNull);

    final second = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      sessionStore: store,
      sessionKey: 'profile-1',
    );
    addTearDown(second.dispose);
    await second.chats();

    expect(second.sessionId, sessionId);
  });

  test('re-handshakes after the server expires the session', () async {
    final store = MemoryClientSessionStore();
    var now = DateTime.utc(2026, 11, 24, 12);
    final sessions = ClientSessionRegistry(
      ttl: const Duration(seconds: 60),
      sweepInterval: const Duration(hours: 1),
      now: () => now,
    );
    addTearDown(sessions.dispose);
    final expiringServer = ApiServer(
      backend,
      _token,
      port: 0,
      chat: _FakeDraftChatApi(store: _FakeDraftStore()),
      clientSessions: sessions,
    );
    final port = await expiringServer.start();
    addTearDown(expiringServer.stop);
    final expiring = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:$port'),
      token: _token,
      sessionStore: store,
      sessionKey: 'profile-expiring',
    );
    addTearDown(expiring.dispose);

    await expiring.chats();
    final firstSession = expiring.sessionId;
    expect(firstSession, isNotNull);

    now = now.add(const Duration(seconds: 61));
    await expiring.chats();

    expect(expiring.sessionId, isNot(firstSession));
  });

  test('retries a request that lost the session before the route', () async {
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var handshakes = 0;
    var chats = 0;
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.uri.path == '/api/v1/client/handshake') {
        handshakes++;
        response.write(
          jsonEncode({
            'sessionId': 's$handshakes',
            'instanceId': 'instance-1',
            'deviceId': 'device-1',
            'protocol': 1,
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 1))
                .toIso8601String(),
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (request.uri.path == '/api/v1/chats') {
        chats++;
        final session = request.headers.value('x-client-session');
        if (session == 's1') {
          response
            ..statusCode = HttpStatus.badRequest
            ..write(
              jsonEncode({
                'error': {
                  'code': 'session_required',
                  'message': 'session is required',
                },
                'requestId': 'test',
              }),
            );
        } else {
          response.write(jsonEncode({'chats': []}));
        }
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));

    final remote = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(remote.dispose);

    expect(await remote.chats(), isEmpty);
    expect(handshakes, 2);
    expect(chats, 2);
  });

  test('a recovered instance change notifies subscribers once', () async {
    var healthCalls = 0;
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/v1/client/handshake':
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 1))
                  .toIso8601String(),
              'heartbeatIntervalMs': 60000,
            }),
          );
        case '/api/v1/chats':
          response.write(jsonEncode({'chats': <Object>[]}));
        case '/api/v1/health':
          healthCalls++;
          if (healthCalls == 1) {
            response.statusCode = HttpStatus.internalServerError;
          } else {
            response.write(
              jsonEncode({
                'ok': true,
                'version': '1',
                'instanceId': 'instance-2',
              }),
            );
          }
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));

    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);
    final reconnects = <void>[];
    final sub = api.reconnects.listen(reconnects.add);
    addTearDown(sub.cancel);

    await api.chats();
    expect(api.instanceId, 'instance-1');

    expect(await api.checkConnection(), isFalse);
    expect(await api.checkConnection(), isTrue);

    // Статус поднялся после offline и instanceId сменился: оба пути должны
    // схлопнуться в одно уведомление.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(reconnects, hasLength(1));
  });

  test('a server restart does not freeze the presence snapshot', () async {
    var instance = 'instance-1';
    var presenceRevision = 5;
    var sessionId = 's1';
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();
    Map<String, Object?> sessionJson(String id) => {
      'id': id,
      'deviceId': 'device-1',
      'clientApp': 'ProbablyWorks',
      'clientVersion': '1.0.0',
      'clientBuild': '1',
      'clientPlatform': 'web',
      'createdAt': expiresAt,
      'lastSeenAt': expiresAt,
      'expiresAt': expiresAt,
      'focused': false,
      'online': true,
      'current': true,
    };

    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/v1/client/handshake':
          response.write(
            jsonEncode({
              'sessionId': sessionId,
              'instanceId': instance,
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
            }),
          );
        case '/api/v1/client/sessions':
          response.write(
            jsonEncode({
              'currentSessionId': sessionId,
              'instanceId': instance,
              'presenceRevision': presenceRevision,
              'sessions': [sessionJson(sessionId)],
            }),
          );
        case '/api/v1/health':
          response.write(
            jsonEncode({'ok': true, 'version': '1', 'instanceId': instance}),
          );
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));

    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    final before = await api.refreshClientSessions();
    expect(before.single.id, 's1');
    expect(api.instanceId, 'instance-1');

    final updated = api.clientSessions
        .firstWhere((items) => items.any((session) => session.id == 's2'))
        .timeout(const Duration(seconds: 2));

    // Перезапуск сервера: новый экземпляр начинает нумерацию ревизий заново.
    instance = 'instance-2';
    presenceRevision = 1;
    sessionId = 's2';
    expect(await api.checkConnection(), isTrue);
    expect(api.instanceId, 'instance-2');

    // Снимок применит сверка после смены экземпляра или явный запрос: низкая
    // ревизия нового сервера больше не считается устаревшей.
    unawaited(api.refreshClientSessions());
    final sessions = await updated;
    expect(sessions.single.id, 's2');
  });

  test('a server restart does not freeze the attention snapshot', () async {
    var instance = 'instance-1';
    var attentionRevision = 5;
    var sessionId = 's1';
    final expiresAt = DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 1))
        .toIso8601String();

    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/v1/client/handshake':
          response.write(
            jsonEncode({
              'sessionId': sessionId,
              'instanceId': instance,
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': expiresAt,
              'heartbeatIntervalMs': 60000,
            }),
          );
        case '/api/v1/attention':
          response.write(
            jsonEncode({'revision': attentionRevision, 'items': <Object>[]}),
          );
        case '/api/v1/health':
          response.write(
            jsonEncode({'ok': true, 'version': '1', 'instanceId': instance}),
          );
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));

    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
    );
    addTearDown(api.dispose);

    expect((await api.attention()).revision, 5);
    // Старый сервер не присылает `snoozed`: действие «напомнить позже» должно
    // остаться скрытым.
    expect(api.supportsSnooze, isFalse);
    expect(api.instanceId, 'instance-1');

    final updated = api.attentionChanges
        .firstWhere((snapshot) => snapshot.revision == 1)
        .timeout(const Duration(seconds: 2));

    // Перезапуск сервера: новый экземпляр начинает нумерацию ревизий заново.
    instance = 'instance-2';
    attentionRevision = 1;
    sessionId = 's2';
    expect(await api.checkConnection(), isTrue);
    expect(api.instanceId, 'instance-2');

    expect((await api.attention()).revision, 1);
    expect((await updated).revision, 1);
  });

  test(
    'a server restart does not freeze the device request snapshot',
    () async {
      var instance = 'instance-1';
      var revision = 5;
      var sessionId = 's1';
      var pending = <Map<String, Object?>>[
        {
          'requestId': 'r1',
          'action': 'openDiff',
          'targetCapability': 'diffView',
          'deviceId': 'device-1',
          'deviceName': 'Work Mac',
          'chatId': 'c1',
          'title': '',
          'payload': {'path': 'lib/main.dart'},
          'destructive': false,
          'status': 'pending',
          'createdAt': '2026-12-01T12:00:00.000Z',
          'expiresAt': '2026-12-01T12:02:00.000Z',
        },
      ];
      final expiresAt = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 1))
          .toIso8601String();

      final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      httpServer.listen((request) async {
        await request.drain<void>();
        final response = request.response;
        response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/v1/client/handshake':
            response.write(
              jsonEncode({
                'sessionId': sessionId,
                'instanceId': instance,
                'deviceId': 'device-1',
                'protocol': 1,
                'expiresAt': expiresAt,
                'heartbeatIntervalMs': 60000,
              }),
            );
          case '/api/v1/client/device-requests':
            if (request.headers.value('x-client-session') != sessionId) {
              response
                ..statusCode = HttpStatus.badRequest
                ..write(
                  jsonEncode({
                    'error': {
                      'code': 'session_required',
                      'message': 'session is required',
                    },
                    'requestId': 'test',
                  }),
                );
            } else {
              response.write(
                jsonEncode({
                  'revision': revision,
                  'supportsDeviceRequests': true,
                  'pending': pending,
                }),
              );
            }
          case '/api/v1/health':
            response.write(
              jsonEncode({'ok': true, 'version': '1', 'instanceId': instance}),
            );
          default:
            response.statusCode = HttpStatus.notFound;
        }
        await response.close();
      });
      addTearDown(() => httpServer.close(force: true));

      final api = RemoteAgentApi(
        baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
        token: _token,
      );
      addTearDown(api.dispose);

      final before = await api.refreshDeviceRequests();
      expect(before.revision, 5);
      expect(before.pending.single.id, 'r1');
      expect(api.supportsDeviceRequests, isTrue);

      // Перезапуск сервера: новый экземпляр начинает ревизию заново, запросов
      // в памяти нового сервера нет. Старый pending не должен всплыть.
      instance = 'instance-2';
      revision = 0;
      sessionId = 's2';
      pending = [];
      expect(await api.checkConnection(), isTrue);
      expect(api.instanceId, 'instance-2');

      final after = await api.refreshDeviceRequests();
      expect(after.revision, 0);
      expect(after.pending, isEmpty);
    },
  );

  test('dispose keeps a session stored by another instance', () async {
    final store = MemoryClientSessionStore();
    final releaseDelete = Completer<void>();
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    httpServer.listen((request) async {
      await request.drain<void>();
      final response = request.response;
      response.headers.contentType = ContentType.json;
      switch (request.uri.path) {
        case '/api/v1/client/handshake':
          response.write(
            jsonEncode({
              'sessionId': 's1',
              'instanceId': 'instance-1',
              'deviceId': 'device-1',
              'protocol': 1,
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 1))
                  .toIso8601String(),
              'heartbeatIntervalMs': 60000,
            }),
          );
        case '/api/v1/chats':
          response.write(jsonEncode({'chats': <Object>[]}));
        case '/api/v1/client/session':
          // Закрытие сессии задерживается: за это время другой экземпляр
          // профиля успевает записать свой id в то же хранилище.
          await releaseDelete.future;
          response.statusCode = HttpStatus.noContent;
        default:
          response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    });
    addTearDown(() => httpServer.close(force: true));

    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: _token,
      sessionStore: store,
      sessionKey: 'profile-1',
    );
    await api.chats();
    expect(store.read('profile-1'), 's1');

    final disposal = api.dispose();
    store.write('profile-1', 's2');
    releaseDelete.complete();
    await disposal;

    expect(store.read('profile-1'), 's2');
  });

  test('receives and accepts an addressed device request', () async {
    final capable = RemoteAgentApi(
      baseUri: remote.baseUri,
      token: _token,
      capabilities: DeviceCapabilities.desktop,
    );
    addTearDown(capable.dispose);
    await capable.startEvents();
    await capable.eventsReady.timeout(const Duration(seconds: 2));
    final sessions = await capable.refreshClientSessions();
    final current = sessions.firstWhere((session) => session.current);
    final requested = Completer<DeviceRequested>();
    final sub = capable.deviceRequestEvents.listen((event) {
      if (event is DeviceRequested && !requested.isCompleted) {
        requested.complete(event);
      }
    });
    addTearDown(sub.cancel);
    final start = server.deviceRequests.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: current.deviceKey,
      title: 'Open the diff',
    );

    final event = await requested.future.timeout(const Duration(seconds: 2));
    expect(event.request.id, start.request.id);
    expect(event.request.action, DeviceRequestAction.openDiff);

    await capable.acceptDeviceRequest(
      start.request.id,
      result: const {'opened': true},
    );
    final outcome = await start.outcome;
    expect(outcome.accepted, isTrue);
    expect(outcome.result, {'opened': true});
    expect(capable.supportsDeviceRequests, isTrue);
  });
}

final class _FakeData implements DataApi {
  int? clearedDays;
  var resets = 0;

  @override
  Future<DataUsage> usage() async => const DataUsage(
    chats: 2,
    subagentChats: 1,
    messages: 10,
    toolRuns: 3,
    scheduledTasks: 1,
    completedTasks: 2,
    failedTasks: 0,
    cancelledTasks: 0,
    chatFilesBytes: 1024,
    databaseBytes: 2048,
  );

  @override
  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    clearedDays = olderThanDays;
    return const HistoryClearResult(
      deletedChats: 1,
      freedBytes: 512,
      compacted: false,
    );
  }

  @override
  Future<void> resetSettings() async => resets++;
}

final class _FakeAgent
    implements
        AgentApi,
        InteractionEventsApi,
        ApprovalLookupApi,
        AgentOverviewApi,
        AttentionApi,
        AttentionDigestApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        SideChatsApi,
        HostHandoffApi,
        UndoApi {
  final changes = DomainChangeBus();
  final _undo = StreamController<List<ActionUndo>>.broadcast();
  final undoActions = <ActionUndo>[];
  final _agentOverview = StreamController<AgentOverview>.broadcast();
  AgentOverview agentOverviewValue = AgentOverview.empty;
  final _attention = StreamController<AttentionSnapshot>.broadcast();
  final _attentionDue = StreamController<String>.broadcast();
  final _pauseDigest = StreamController<AttentionDigest>.broadcast();
  AttentionSnapshot attentionValue = AttentionSnapshot.empty;
  AttentionDigest digestValue = AttentionDigest.empty;
  final dismissedAttention = <String>[];
  final snoozed = <(String, DateTime)>[];
  final unsnoozed = <String>[];
  final paused = <(DateTime, NotificationPauseReason)>[];
  var resumed = 0;
  final _events = StreamController<AgentEvent>.broadcast();
  final _approvals = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editChanges = StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _interactionDrafts =
      StreamController<InteractionDraftChange>.broadcast();

  final sent = <(String, String, bool)>[];
  final clientMessageIds = <String?>[];
  final decisions = <ApprovalAction>[];
  final answers = <String?>[];
  final answerIds = <String>[];
  final searchQueries = <SearchQuery>[];
  String? updatedModel;
  String? savedChatId;
  ReasoningPreference? savedReasoning;
  int pendingTasks = 0;
  bool? copiedPendingTasks;
  String? forkedUntilMessageId;
  String? sideChatMessageId;
  var lastReadSeq = 0;
  var readRevision = 0;
  var lastMessageSeq = 4;
  var unreadCount = 1;

  final _chat = Chat(
    id: 'c1',
    hostId: 'local',
    title: 'Test chat',
    createdAt: DateTime.utc(2026, 11, 11),
    updatedAt: DateTime.utc(2026, 11, 11),
  );

  Chat get _chatWithRead => _chat.copyWith(
    lastReadSeq: lastReadSeq,
    readRevision: readRevision,
    lastMessageSeq: lastMessageSeq,
    unreadCount: unreadCount,
  );

  @override
  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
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
        _interactionDrafts.add(value);
    }
  }

  Future<void> dispose() async {
    await _events.close();
    await _approvals.close();
    await _questions.close();
    await _editChanges.close();
    await _resolutions.close();
    await _interactionDrafts.close();
    await _agentOverview.close();
    await _attention.close();
    await _attentionDue.close();
    await _pauseDigest.close();
    await _undo.close();
    await changes.close();
  }

  @override
  Future<AgentOverview> agentOverview() async => agentOverviewValue;

  @override
  Stream<AgentOverview> get agentOverviewChanges => _agentOverview.stream;

  void emitOverview(AgentOverview value) {
    agentOverviewValue = value;
    _agentOverview.add(value);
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
  bool get supportsUndo => true;

  @override
  Stream<List<ActionUndo>> get undoChanges => _undo.stream;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async =>
      List<ActionUndo>.of(undoActions);

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    undoActions.removeWhere((action) => action.id == id);
    _undo.add(List<ActionUndo>.of(undoActions));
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
  Stream<List<Chat>> watchChats() => Stream.value([_chatWithRead]);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(const []);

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

  @override
  Future<List<Host>> hosts() async => [
    Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      createdAt: DateTime.utc(2026, 11, 11),
      updatedAt: DateTime.utc(2026, 11, 11),
      systemLabel: 'Ubuntu 24.04.1 LTS',
      lastCheckAt: DateTime(2026, 11, 11, 12, 30),
      lastLatencyMs: 12,
    ),
  ];

  @override
  Future<List<Chat>> chats() async => [_chatWithRead];

  @override
  Future<List<SearchHit>> search(SearchQuery query) async {
    searchQueries.add(query);
    return const [
      SearchHit(
        kind: SearchHitKind.chat,
        title: 'Test chat',
        chatId: 'c1',
        chatTitle: 'Test chat',
        projectId: 'p1',
        score: 1,
      ),
    ];
  }

  @override
  Future<Chat?> chat(String id) async {
    if (id == 'c1') return _chatWithRead;
    if (id == 'c2') {
      return Chat(
        id: 'c2',
        hostId: 'local',
        title: 'Second chat',
        createdAt: DateTime.utc(2026, 11, 11),
        updatedAt: DateTime.utc(2026, 11, 11),
      );
    }
    return null;
  }

  @override
  Future<Chat> createChat(String hostId) async => _chat.copyWith(id: 'c2');

  @override
  Future<void> saveChat(Chat chat) async {
    savedChatId = chat.id;
    savedReasoning = chat.reasoning;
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
    updatedModel = model;
    changes.publish(SharedResource.chats);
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
  bool get supportsHostHandoff => true;

  @override
  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  }) async => HostHandoffPreview(
    chatId: chatId,
    sourceHostId: 'local',
    targetHostId: targetHostId,
    sourceWorkspace: '/work/repo',
    targetWorkspace: targetWorkspace ?? '/work/repo',
    sourceExists: true,
    targetExists: false,
    targetEmpty: null,
    workspaceTransfer: true,
    maxBytes: 1024,
  );

  @override
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    final moved = _chat.copyWith(
      hostId: targetHostId,
      workspace: targetWorkspace ?? '/work/repo',
      projectId: 'p1',
    );
    return HostHandoffResult(
      chat: moved,
      workspaceCopied: true,
      workspace: moved.workspace,
      bytes: 42,
    );
  }

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async {
    sideChatMessageId = messageId;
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
    ),
  ];

  @override
  Future<List<String>> deleteChat(
    String chatId, {
    ActionOrigin? origin,
  }) async => [chatId];

  @override
  Future<List<ChatMessage>> messages(String chatId) async {
    if (chatId != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $chatId not found');
    }
    return [
      ChatMessage(
        id: 'm1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: DateTime.utc(2026, 11, 11),
        text: 'hello',
      ),
    ];
  }

  @override
  Future<List<ToolRun>> runs(String chatId) async {
    if (chatId != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $chatId not found');
    }
    final start = DateTime.utc(2026, 11, 11);
    return [
      ToolRun(
        id: 'r1',
        chatId: chatId,
        messageId: 'm1',
        toolName: 'run_command',
        argsJson: '{"command":"false"}',
        command: 'false',
        status: ToolRunStatus.done,
        resultError: true,
        exitCode: 1,
        startedAt: start,
        finishedAt: start.add(const Duration(seconds: 1)),
      ),
    ];
  }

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
    sent.add((chatId, text, sendNow));
    clientMessageIds.add(clientMessageId);
  }

  @override
  Future<void> stop(String chatId, {String? reason, ActionOrigin? origin}) =>
      Future<void>.value();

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
  }

  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) async {
    answers.add(text);
    if (answerId != null) answerIds.add(answerId);
  }

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) => Future<void>.value();

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async =>
      const [];

  @override
  ApprovalRequest? pendingApproval(String id) => null;

  @override
  Future<List<UserQuestion>> pendingQuestions(String chatId) async => const [];

  final editRequests = <EditFileChangesRequest>[];

  @override
  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async => editRequests;

  @override
  Future<void> resumeAfterRestart() => Future<void>.value();
}

final class _FakeSecurityAudit implements SecurityAuditApi {
  @override
  Future<SecurityReport> run({
    SecurityRunMode mode = SecurityRunMode.gui,
  }) async => SecurityReport(
    generatedAt: DateTime.utc(2026, 11, 12, 10, 0),
    mode: SecurityRunMode.headless,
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

final class _FakePush implements PushApi {
  PushSettings? saved;
  String? token;
  var tested = false;

  @override
  Future<PushSettings> pushSettings() async => saved ?? const PushSettings();

  @override
  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    saved = settings.copyWith(hasToken: token != null || !clearToken);
    this.token = token;
  }

  @override
  Future<void> testPush() async {
    tested = true;
  }
}

final class _FakePlugins implements PluginApi {
  var busy = false;
  var refreshed = 0;
  Set<String>? lastIds;
  Map<String, Object?>? savedSettings;
  final secrets = <String, String>{};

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
  }

  @override
  plugins.PluginSettings settingsFor(String id) => _FakePluginSettings(this);

  @override
  Future<void> refresh() async {
    refreshed++;
  }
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
  Future<bool> hasSecret(String name) async => _api.secrets.containsKey(name);

  @override
  Future<void> writeSecret(String name, String? value) {
    if (value == null) {
      _api.secrets.remove(name);
    } else {
      _api.secrets[name] = value;
    }
    return Future<void>.value();
  }
}

final class _FakeDraftChatApi implements ChatApi {
  _FakeDraftChatApi({required this.store, this.queueSession});

  final _FakeDraftStore store;
  final _FakeQueueSession? queueSession;

  @override
  ChatStore get chatStore => store;

  @override
  Future<AppLimits> limits() async => AppLimits.defaults;

  @override
  ChatSessionApi session(String chatId) =>
      queueSession ??
      (throw UnsupportedError('queue session is not configured in this test'));

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in remote tests');
}

/// Очередь с ревизией: проверяет путь клиента через HTTP и восстановление
/// снимка после `409 queue_conflict`.
final class _FakeQueueSession implements ChatSessionApi {
  final items = <QueuedPrompt>[
    const QueuedPrompt.user('a', id: 'q1'),
    const QueuedPrompt.user('b', id: 'q2'),
    const QueuedPrompt.user('c', id: 'q3'),
  ];
  var revision = 3;
  final promoted = <String>[];

  @override
  bool get isRunning => false;

  @override
  TurnSnapshot get turnSnapshot => const TurnSnapshot();

  @override
  List<QueuedPrompt> get queue => List.unmodifiable(items);

  @override
  int get queueRevision => revision;

  @override
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision != revision) return false;
    final index = items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    promoted.add(itemId);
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
  ChatDraft? draft;
  String? model;
  Map<String, ChatDraft> edits = {};

  @override
  Future<Chat?> chat(String id) async => Chat(
    id: id,
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime.utc(2026, 11, 11),
    updatedAt: DateTime.utc(2026, 11, 11),
    draft: draft ?? ChatDraft.empty,
    messageEdits: edits,
    draftRevision: revision,
    draftCrdtRevision: crdtRevision,
    draftCrdt: crdt,
    model: model,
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
  }) async {
    revision++;
    this.model = model ?? this.model;
    return Chat(
      id: chatId,
      hostId: 'local',
      title: title ?? 'Chat',
      model: model,
      reasoning: reasoning ?? ReasoningPreference.inherit,
      policyMode: policyMode ?? PolicyMode.ask,
      workspace: workspace,
      draft: draft ?? ChatDraft.empty,
      messageEdits: edits,
      draftRevision: revision,
      messageEditsRevision: revision,
      revision: revision,
      createdAt: DateTime.utc(2026, 11, 11),
      updatedAt: DateTime.utc(2026, 11, 11),
    );
  }

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: crdtRevision,
        draftRevision: revision,
        state: crdt,
        draft: draft ?? ChatDraft.empty,
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final before = crdt;
    crdt = _mergeServerCrdt(crdt, state);
    final stateChanged = crdt != before;
    if (stateChanged) crdtRevision++;
    draft = ChatDraft(text: crdt.text);
    revision++;
    return DraftCrdtMergeResult(
      revision: crdtRevision,
      draftRevision: revision,
      state: crdt,
      text: crdt.text,
      stateChanged: stateChanged,
      textChanged: stateChanged,
      accepted: state.epoch >= before.epoch,
    );
  }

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
    draft = value;
    return revision;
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

final class _FakeMcp implements McpApi {
  McpServerConfig? saved;
  String? deleted;
  String? restarted;
  String? refreshed;
  String? importedText;
  String? importedFrom;

  final _server = McpServerConfig(
    id: 'mcp-1',
    name: 'Search',
    transport: McpTransport.http,
    source: McpServerSource.user,
    url: 'https://example.test/mcp',
    createdAt: DateTime.utc(2026, 11, 11),
    updatedAt: DateTime.utc(2026, 11, 11),
  );

  @override
  Future<McpSnapshot> mcpSnapshot() async => McpSnapshot(
    servers: [_server],
    states: const {
      'mcp-1': McpServerState(
        serverId: 'mcp-1',
        status: McpConnectionStatus.connected,
        tools: [McpToolInfo(name: 'search', inputSchema: {})],
      ),
    },
  );

  @override
  Stream<McpServerState> watchStates() => const Stream.empty();

  @override
  Future<void> ensureReady() => Future<void>.value();

  @override
  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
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
  final changes = StreamController<LocalModelsState>.broadcast();
  LocalModelSettings? settings;
  var autoUnload = 0;
  var cleared = 0;
  LocalModelsState _state = const LocalModelsState();

  @override
  LocalModelsState get state => _state;

  void publish(LocalModelsState state) {
    _state = state;
    changes.add(state);
  }

  @override
  Stream<LocalModelsState> watch() => Stream.multi((controller) {
    controller.add(_state);
    final sub = changes.stream.listen(
      controller.add,
      onError: controller.addError,
      onDone: controller.close,
    );
    controller.onCancel = sub.cancel;
  });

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
    publish(
      LocalModelsState(
        models: [
          LocalModelFile(
            id: 'model-1',
            name: name ?? 'Model',
            source: source,
            sourceKind: LocalModelSourceKind.huggingFace,
            cacheKey: 'cache-1',
            settings: const LocalModelSettings(),
            createdAt: DateTime.utc(2026),
          ),
        ],
      ),
    );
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
  Future<void> delete(String id) async {
    deleted.add(id);
    _state = const LocalModelsState();
  }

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
  final written = <String, String?>{};
  var pinned = <String>['openai/gpt-4o'];
  var denylist = <String>[];
  var securityProfile = const SecurityProfile();
  var steps = const StepsDisplay();
  var limits = const AppLimits();
  var defaultPolicy = 'ask';
  var refreshed = 0;
  var remembered = <String>[];
  var llamaCppChecked = 0;

  @override
  ModelRuntimeSource get modelRuntime => _FakeRuntime();

  final localModelsApi = _FakeLocalModels();

  @override
  LocalModelsSource get localModels => localModelsApi;

  final statuses = <String, LlmProviderStatus>{
    openRouterProviderId: const LlmProviderStatus(
      id: openRouterProviderId,
      available: true,
    ),
    llamaCppProviderId: LlmProviderStatus(
      id: llamaCppProviderId,
      baseUrl: llamaCppDefaultBaseUrl,
      available: true,
      modelCount: 1,
      checkedAt: DateTime.utc(2026, 11, 14),
    ),
  };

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
    defaultPolicy: defaultPolicy,
    denylist: denylist,
    securityProfile: const SecurityProfile(),
    limits: limits,
    pinnedModels: pinned,
    stepsDisplay: steps,
    catalog: ModelCatalogState(
      models: [
        LlmModelInfo(id: 'openai/gpt-4o', name: 'GPT-4o', supportsTools: true),
        LlmModelInfo(
          id: 'typesafe/jev-1.13',
          name: 'Jev',
          supportsChat: false,
          supportsDecisions: true,
        ),
      ],
      syncedAt: DateTime.utc(2026, 11, 11),
      providers: const [openRouterDescriptor, llamaCppDescriptor],
      providerStatuses: Map.of(statuses),
    ),
  );

  var loads = 0;

  @override
  Future<AgentSettingsSnapshot> load() async {
    loads++;
    return _snapshot;
  }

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
  Future<List<LlmProviderStatus>> providerStatuses() async =>
      statuses.values.toList();

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async {
    if (providerId == llamaCppProviderId) llamaCppChecked++;
    final current = statuses[providerId]!;
    final next = current.copyWith(checkedAt: DateTime.utc(2026, 11, 14));
    statuses[providerId] = next;
    return next;
  }

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    statuses[providerId] = statuses[providerId]!.copyWith(baseUrl: baseUrl);
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    final current = statuses[providerId]!;
    final next = current.copyWith(
      apiKeySet: true,
      apiKeyTail: charSuffix(key, 3),
      available: true,
      clearError: true,
      keyInfo: providerId == openRouterProviderId
          ? const LlmKeyInfo(
              label: 'sk-or-v1-...abc',
              usage: 1,
              limit: 10,
              limitRemaining: 9,
            )
          : null,
    );
    statuses[providerId] = next;
    return next;
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    statuses[providerId] = statuses[providerId]!.copyWith(
      apiKeySet: false,
      apiKeyTail: '',
      clearKeyInfo: true,
    );
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    statuses[providerId] = statuses[providerId]!.copyWith(enabled: enabled);
  }
}

final class _FakeRuntime implements ModelRuntimeSource {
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

/// Подставной HTTP-клиент для проверки SSE без реального сокета.
///
/// Рукопожатие и служебные запросы получают минимальные ответы, а `/events`
/// отдаёт заданную последовательность ответов по номеру попытки.
final class _FakeSseClient extends http.BaseClient {
  _FakeSseClient({required this.handshakeBody, required this.eventsResponse});

  final String handshakeBody;
  final http.StreamedResponse Function(int attempt) eventsResponse;
  var eventsRequests = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final path = request.url.path;
    if (path == '/api/v1/client/handshake') {
      return http.StreamedResponse(
        Stream.value(utf8.encode(handshakeBody)),
        HttpStatus.ok,
        headers: {'content-type': 'application/json'},
      );
    }
    if (path == '/api/v1/events') {
      eventsRequests++;
      return eventsResponse(eventsRequests);
    }
    return http.StreamedResponse(
      Stream<List<int>>.empty(),
      HttpStatus.noContent,
    );
  }
}

final class _FakeProjects implements ProjectsApi {
  ProjectMemory? memory;
  String? instruction;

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

final class _FakeSpeech implements SpeechApi {
  var opened = false;
  var opens = 0;
  DictationEditRequest? editedDraft;

  var catalog = const SpeechCatalog(
    selectedId: 'test',
    supportsDictationEditing: true,
    models: [
      SpeechModelInfo(
        manifest: _speechManifest,
        status: SpeechModelStatus.ready,
        filesComplete: true,
      ),
    ],
  );

  @override
  Future<SpeechCatalog> speechCatalog() async => catalog;

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) async =>
      SpeechRepository(repoId: repo, revision: 'main', files: const []);

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) =>
      Future<void>.value();

  @override
  Future<void> validateSpeechModel(String id) => Future<void>.value();

  @override
  Future<void> installSpeechModel(String id) => Future<void>.value();
  @override
  Future<void> cancelSpeechModelInstall(String id) => Future<void>.value();
  @override
  Future<void> removeSpeechModel(String id) => Future<void>.value();
  @override
  Future<void> selectSpeechModel(String id) => Future<void>.value();

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async => 'hello';

  @override
  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async {
    editedDraft = request;
    return DictationEditResult(
      text: '${request.text}!',
      changed: true,
      decision: DictationDecision(
        id: 'd1',
        rawText: request.transcript,
        kind: DictationEditKind.edit,
        status: DictationEditStatus.applied,
        createdAt: DateTime.utc(2026, 12, 6),
        summary: 'edited',
      ),
    );
  }

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    opened = true;
    opens++;
    return _FakeSpeechHandle();
  }
}

final class _FakeSpeechHandle implements SpeechStreamHandle {
  final _events = StreamController<SpeechStreamEvent>.broadcast();
  var _closed = false;

  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  @override
  void addPcm16(Uint8List bytes) {
    if (_closed) return;
    _events
      ..add(SpeechStreamEvent.partial('hel'))
      ..add(SpeechStreamEvent.segmentFinal('hello segment'));
  }

  @override
  Future<String> finish() async {
    _closed = true;
    if (!_events.isClosed) await _events.close();
    return 'hello';
  }

  @override
  Future<void> cancel() async {
    _closed = true;
    if (!_events.isClosed) await _events.close();
  }
}

AgentOverview _overviewSnapshot({required int revision}) => AgentOverview(
  revision: revision,
  items: [
    AgentOverviewItem(
      chatId: 'c1',
      hostId: 'local',
      title: 'Test chat',
      running: true,
      paused: false,
      pauseRequested: false,
      queue: const [
        AgentOverviewQueueItem(
          id: 'q1',
          text: 'run the tests',
          kind: QueuedPromptKind.queue,
          isEvent: false,
        ),
      ],
      pendingApprovals: 1,
      pendingQuestions: 0,
      pendingEditFileChanges: 0,
      activeTool: AgentOverviewTool(
        runId: 'r1',
        name: 'run_command',
        status: ToolRunStatus.running,
        startedAt: DateTime.utc(2026, 11, 30),
        command: 'flutter test',
      ),
      dailyCostUsd: 0.42,
      dailyBudgetUsd: 5,
      updatedAt: DateTime.utc(2026, 11, 30),
    ),
  ],
);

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
