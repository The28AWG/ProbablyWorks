import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/test_support/pipe_pty_launcher.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/local_chat_api.dart';
import 'package:pw_agent/agent/context/context_builder.dart';
import 'package:pw_agent/agent/context/context_compactor.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/exec/active_exec_registry.dart';
import 'package:pw_agent/agent/exec/command_executor.dart';
import 'package:pw_agent/agent/exec/exec_log_store.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/chat_session.dart';
import 'package:pw_agent/agent/loop/chat_title.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/mcp/mcp_client_manager.dart';
import 'package:pw_agent/agent/mcp/mcp_service.dart';
import 'package:pw_agent/agent/memory/project_memory_service.dart';
import 'package:pw_agent/agent/plugins/plugin_registry.dart';
import 'package:pw_agent/agent/plugins/plugin_service.dart';
import 'package:pw_agent/agent/policy/command_risk.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/recovery/startup_recovery.dart';
import 'package:pw_agent/agent/schedule/scheduled_task.dart';
import 'package:pw_agent/agent/schedule/scheduled_task_repository.dart';
import 'package:pw_agent/agent/schedule/task_scheduler.dart';
import 'package:pw_agent/agent/state/session_state_service.dart';
import 'package:pw_agent/agent/tools/self_tool_handler.dart';
import 'package:pw_agent/agent/tools/tool_catalog.dart';
import 'package:pw_agent/agent/tools/tool_executor.dart';
import 'package:pw_agent/agent/turn/turn_changeset_service.dart';
import 'package:pw_agent/agent/turn/turn_changeset_store.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/agent/workspace/workspace_context_loader.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/mcp_server_repository.dart';
import 'package:pw_agent/core/data/policy_profile_repository.dart';
import 'package:pw_agent/core/data/project_repository.dart';
import 'package:pw_agent/core/data/saved_model_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/data/virtual_host_provisioner.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_agent/host/host_capture.dart';
import 'package:pw_agent/host/host_diagnostics.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/host_runtime_factory.dart';
import 'package:pw_agent/host/read_file_output.dart';
import 'package:pw_agent/host/ssh_connection_pool.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/src/agent/loop/agent_hub.dart';

import '../../test_support/fake_appearance.dart';
import '../../test_support/fake_url_opener.dart';

/// Скриптованный LLM: каждый вызов stream() отдаёт очередной сценарий ответа.
class _FakeLlm implements LlmProvider, LlmDecisionProvider {
  ProviderStepPolicy stepPolicy = ProviderStepPolicy.standard;

  final List<List<LlmEvent>> script = [];
  final List<LlmRequest> requests = [];
  final List<LlmRequest> titleRequests = [];

  @override
  List<LlmProviderDescriptor> get providers => [
    LlmProviderDescriptor(id: 'test', label: 'Test', stepPolicy: stepPolicy),
  ];

  @override
  Future<List<LlmProviderStatus>> configStatuses() async => const [
    LlmProviderStatus(id: 'test'),
  ];

  @override
  Future<List<LlmProviderStatus>> statuses() => configStatuses();

  /// Ответ модели на запрос заголовка (отдельно от сценария хода).
  String titleReply = '';

  /// Список моделей, который вернёт OpenRouter при обновлении каталога.
  List<LlmModelInfo> models = const [];
  int listCalls = 0;

  /// Если задано — следующий ход завершится этой ошибкой вместо ответа.
  LlmFailure? nextFailure;

  /// Если задано — очередной сценарий отдаётся целиком, после чего поток
  /// падает. Нужно для проверки ошибки уже после `LlmCompleted`.
  Object? streamErrorAfterScript;

  /// Запросы к decide-модели и необязательный заданный ответ.
  final List<LlmDecisionRequest> decisions = [];
  Future<LlmDecision> Function(LlmDecisionRequest request)? onDecide;

  @override
  bool supportsDecisions(String modelId) => true;

  @override
  Future<LlmDecision> decide(LlmDecisionRequest request) async {
    decisions.add(request);
    final handler = onDecide;
    if (handler != null) return handler(request);
    return const LlmDecision(value: true);
  }

  @override
  Stream<LlmEvent> stream(LlmRequest request) {
    if (request.messages.first.content.startsWith(
      'You maintain the long-lived memory',
    )) {
      // Фоновый memory-цикл не должен забирать сценарии обычных ходов.
      return Stream.value(const LlmCompleted());
    }
    if (request.messages.first.content == ChatTitle.systemPrompt) {
      titleRequests.add(request);
      return Stream.fromIterable([
        LlmTextDelta(titleReply),
        const LlmCompleted(),
      ]);
    }
    requests.add(request);
    final failure = nextFailure;
    if (failure != null) {
      nextFailure = null;
      return Stream.error(failure);
    }
    final events = script.removeAt(0);
    final trailingError = streamErrorAfterScript;
    if (trailingError == null) return Stream.fromIterable(events);
    streamErrorAfterScript = null;
    return (() async* {
      yield* Stream.fromIterable(events);
      throw trailingError;
    })();
  }

  @override
  Future<List<LlmModelInfo>> listModels() async {
    listCalls++;
    return models;
  }
}

class _RecordingNotifier implements AppNotifier {
  final notices = <String?>[];
  final cancelled = <String>[];
  final events = <String>[];

  /// Если задан, `notify` ждёт его: так проверяется закрытие карточки во время
  /// платформенного показа.
  Completer<void>? gate;

  @override
  Future<void> notify({
    required AgentNoticeKind kind,
    required String chatTitle,
    String? detail,
    String? profileId,
    String? chatId,
    String? approvalId,
    String? questionId,
    String? noticeId,
  }) async {
    final pending = gate;
    if (pending != null) await pending.future;
    notices.add(noticeId);
    events.add('notify:${noticeId ?? ''}');
  }

  @override
  Future<void> cancel(String noticeId) async {
    cancelled.add(noticeId);
    events.add('cancel:$noticeId');
  }

  @override
  Future<void> setUnreadCount(int count) => Future<void>.value();
}

LlmToolCall _call(String id, String name, String args) =>
    LlmToolCall(id: id, name: name, arguments: args);

/// Длинный код для проверки автоматического выбора модели.
final _longCode = List.filled(100, 'final x = 1;\n').join();

/// Один шаг модели: вызов команды на локальном хосте.
List<LlmEvent> _toolStep(String id, String command) => [
  LlmCompleted(
    toolCalls: [
      _call(id, ToolNames.runCommand, jsonEncode({'command': command})),
    ],
  ),
];

void main() {
  late AppDatabase db;
  late Directory tmp;
  late _FakeLlm llm;
  late AgentHub hub;
  late InteractionBroker broker;
  late ChatDraftStore drafts;
  late _RecordingNotifier notifier;

  setUp(() async {
    db = openInMemoryDatabase();
    tmp = Directory.systemTemp.createTempSync('pw_e2e');
    final chats = ChatRepository(db);
    final settings = SettingsRepository(db);
    await settings.preload();
    final secrets = MemorySecretStore();
    final hosts = HostRepository(db, secrets);
    final pool = SshConnectionPool(
      hosts,
      secrets,
      settings,
      HostKeyConfirmations(),
    );
    broker = InteractionBroker();
    notifier = _RecordingNotifier();
    final registry = ActiveExecRegistry();
    final bus = LiveOutputBus();
    final logs = ExecLogStore(tmp);
    final turnChangesets = TurnChangesetService(TurnChangesetStore(tmp));
    final commands = CommandExecutor(logs, registry, bus);
    final state = SessionStateService(chats);
    final workspace = WorkspaceContextLoader(settings);
    final builder = ContextBuilder();
    llm = _FakeLlm();
    final modelCatalog = ModelCatalogService(SavedModelRepository(db), llm);
    final runtimes = HostRuntimeFactory(
      pool,
      const PipePtyLauncher(),
      VirtualHostProvisioner(db),
    );
    final self = SelfToolHandler(
      hosts,
      settings,
      FakeAppearance(),
      modelCatalog,
      HostDiagnostics(hosts, MemorySecretStore(), settings, runtimes),
    );
    final tools = ToolExecutor(
      chats,
      commands,
      broker,
      state,
      workspace,
      self,
      ProjectRepository(db),
      turnChangesets,
      ScheduledTaskRepository(db),
      DeviceRequestService(),
    );
    final compactor = ContextCompactor(chats, llm, builder);
    final mcp = McpService(
      McpServerRepository(db),
      McpClientManager(secrets, FakeUrlOpener()),
      tools,
      secrets,
    );
    final plugins = PluginService(
      const PluginRegistry([]),
      settings,
      tools,
      commands,
      secrets,
    );
    drafts = ChatDraftStore(chats);
    final projectStore = ProjectRepository(db);
    hub = AgentHub(
      chats,
      settings,
      hosts,
      runtimes,
      llm,
      modelCatalog,
      builder,
      compactor,
      tools,
      mcp,
      plugins,
      workspace,
      state,
      broker,
      registry,
      logs,
      turnChangesets,
      notifier,
      ProjectLifecycleService(db, projectStore, hosts, runtimes),
      projectStore,
      PolicyProfileRepository(db),
      ProjectMemoryService(projectStore, chats, settings, llm),
      ScheduledTaskRepository(db),
    );
    await hosts.ensureLocalHost(DateTime.now());
    await settings.write(SettingsRepository.keyDefaultModel, 'fake/model');
  });

  tearDown(() async {
    // Отложенная запись черновика не должна сработать после закрытия БД.
    await drafts.flush();
    await db.close();
    tmp.deleteSync(recursive: true);
  });

  Future<String> createChatWithId(String id) async {
    final now = DateTime.now();
    await hub.chats.saveChat(
      Chat(id: id, hostId: 'local', title: id, createdAt: now, updatedAt: now),
    );
    return id;
  }

  Future<String> createChat({
    PolicyMode mode = PolicyMode.yolo,
    ChatTitleSource titleSource = ChatTitleSource.user,
  }) async {
    final now = DateTime.now();
    await hub.chats.saveChat(
      Chat(
        id: 'chat-1',
        hostId: 'local',
        title: 'test',
        titleSource: titleSource,
        createdAt: now,
        updatedAt: now,
        policyMode: mode,
        model: 'fake/model',
      ),
    );
    return 'chat-1';
  }

  /// Отправляет текст и ждёт конца хода.
  Future<void> runTurn(ChatSession session, String text) async {
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    await session.submit(text);
    await finished;
  }

  /// Отправляет текст и возвращает причину завершения хода.
  Future<TurnEnd> runTurnEnd(ChatSession session, String text) async {
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    await session.submit(text);
    return (await finished as AgentTurnFinished).end;
  }

  Future<void> setLimits(Map<String, Object> values) =>
      hub.settings.write(SettingsRepository.keyLimits, jsonEncode(values));

  test('a handoff blocks new turns for the same chat', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    final gate = Completer<void>();
    final handoff = hub.runWithHandoff(chatId, () => gate.future);

    expect(
      () => session.submit('hello'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'chat_running',
        ),
      ),
    );
    await expectLater(
      hub.runWithHandoff(chatId, () async => 0),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'chat_running',
        ),
      ),
    );

    gate.complete();
    await handoff;
    expect(hub.isHandoffInProgress(chatId), isFalse);
  });

  test('daily spending limit blocks a new step', () async {
    final chatId = await createChat();
    await hub.settings.saveDailyBudget(chatId, 0.5);
    await hub.settings.addDailyUsage(
      chatId,
      promptTokens: 1,
      completionTokens: 1,
      costUsd: 1,
    );
    final session = hub.session(chatId);
    final failures = <AppFailure>[];
    final sub = session.events.listen((event) {
      if (event is AgentFailureRaised) failures.add(event.failure);
    });
    addTearDown(sub.cancel);

    await runTurn(session, 'hello');

    expect(failures.single.message, contains('daily spending limit'));
  });

  test('a due scheduled task runs in its chat and awaitTurns waits', () async {
    final chatId = await createChat();
    final tasks = ScheduledTaskRepository(db);
    final task = await tasks.create(
      chatId: chatId,
      prompt: 'run later',
      dueAt: DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
    );
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);

    await TaskScheduler(hub, tasks).tick(awaitTurns: true);

    expect((await tasks.byId(task.id))!.status, ScheduledTaskStatus.dispatched);
    final messages = await hub.chats.messages(chatId);
    final prompt = messages.singleWhere((m) => m.role == MessageRole.user);
    expect(prompt.text, 'run later');
    // Ключ идемпотентности позволяет повторить доставку после падения, не
    // создавая второе сообщение.
    expect(prompt.clientMessageId, 'scheduled:${task.id}');
    expect(
      messages.any((m) => m.role == MessageRole.assistant && m.text == 'done'),
      isTrue,
    );
    // Опоздание на минуту — обычная задержка тика, заметки быть не должно.
    expect(messages.where((m) => m.role == MessageRole.event), isEmpty);
  });

  test('a scheduled task answers a prompt persisted before a crash', () async {
    final chatId = await createChat();
    final tasks = ScheduledTaskRepository(db);
    final task = await tasks.create(
      chatId: chatId,
      prompt: 'run later',
      dueAt: DateTime.now().toUtc().subtract(const Duration(minutes: 1)),
    );
    // Имитируем падение после записи промпта и до `markDispatched`: сообщение
    // уже в истории, а задача осталась `pending`. Повторный тик должен найти
    // сообщение по clientMessageId, не вставить дубль, закрыть задачу и
    // довести промпт до ответа агента.
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'persisted-before-crash',
        chatId: chatId,
        clientMessageId: 'scheduled:${task.id}',
        seq: await hub.chats.nextSeq(chatId),
        role: MessageRole.user,
        createdAt: DateTime.now(),
        text: 'run later',
      ),
    );
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);

    await TaskScheduler(hub, tasks).tick(awaitTurns: true);

    expect((await tasks.byId(task.id))!.status, ScheduledTaskStatus.dispatched);
    final messages = await hub.chats.messages(chatId);
    final users = messages.where((m) => m.role == MessageRole.user).toList();
    expect(users.single.id, 'persisted-before-crash');
    final answers = messages
        .where((m) => m.role == MessageRole.assistant)
        .toList();
    expect(answers, hasLength(1));
    expect(answers.single.text, 'done');
    // Повторный вызов ничего не запускает: последнее сообщение — уже ответ
    // агента, а не промпт задачи.
    expect(
      await hub
          .session(chatId)
          .startTurnForPersistedPrompt('scheduled:${task.id}'),
      isFalse,
    );
  });

  test('a long overdue task notes how late it started', () async {
    final chatId = await createChat();
    final tasks = ScheduledTaskRepository(db);
    await tasks.create(
      chatId: chatId,
      prompt: 'check the deploy',
      dueAt: DateTime.now().toUtc().subtract(const Duration(days: 3)),
    );
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);

    await TaskScheduler(hub, tasks).tick(awaitTurns: true);

    final messages = await hub.chats.messages(chatId);
    final note = messages.singleWhere((m) => m.role == MessageRole.event);
    expect(note.text, contains('scheduled task was due'));
    expect(note.text, contains('late'));
    // Текст пользователя остаётся тем, что было запланировано.
    expect(
      messages.singleWhere((m) => m.role == MessageRole.user).text,
      'check the deploy',
    );
  });

  test('editing a scheduled prompt removes its overdue note', () async {
    final chatId = await createChat();
    final tasks = ScheduledTaskRepository(db);
    await tasks.create(
      chatId: chatId,
      prompt: 'check the deploy',
      dueAt: DateTime.now().toUtc().subtract(const Duration(days: 3)),
    );
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);
    await TaskScheduler(hub, tasks).tick(awaitTurns: true);
    final prompt = (await hub.chats.messages(chatId))
        .singleWhere((message) => message.role == MessageRole.user);

    final session = hub.session(chatId);
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    llm.script.add([const LlmTextDelta('edited'), const LlmCompleted()]);

    expect(await session.editUserMessage(prompt.id, 'new text'), isTrue);
    await finished;

    final messages = await hub.chats.messages(chatId);
    // Заметка описывала доставку промпта, которого больше нет.
    expect(messages.where((m) => m.role == MessageRole.event), isEmpty);
    expect(
      messages.singleWhere((m) => m.role == MessageRole.user).text,
      'new text',
    );
  });

  test('the global step ceiling stops a turn', () async {
    await setLimits({'maxAgentSteps': 2});
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script.addAll([
      _toolStep('c1', 'echo one'),
      _toolStep('c2', 'echo two'),
      _toolStep('c3', 'echo three'),
    ]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.stepLimit);
    final tools = (await hub.chats.messages(chatId))
        .where((message) => message.role == MessageRole.tool)
        .toList();
    expect(tools, hasLength(3));
    expect(tools.last.text, contains('step limit'));
    expect(llm.requests, hasLength(3));
  });

  test('an economical provider has its own finite ceiling', () async {
    llm.stepPolicy = ProviderStepPolicy.economical;
    await setLimits({'maxAgentSteps': 0, 'economicalMaxAgentSteps': 2});
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script.addAll([
      _toolStep('c1', 'echo one'),
      _toolStep('c2', 'echo two'),
      _toolStep('c3', 'echo three'),
    ]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.stepLimit);
    final tools = (await hub.chats.messages(chatId))
        .where((message) => message.role == MessageRole.tool)
        .toList();
    expect(tools, hasLength(3));
    expect(tools.last.text, contains('step limit'));
  });

  test('a standard provider runs past the old 25-step limit', () async {
    await setLimits({'maxAgentSteps': 0});
    final chatId = await createChat();
    final session = hub.session(chatId);
    for (var i = 1; i <= 30; i++) {
      llm.script.add(_toolStep('c$i', 'echo $i'));
    }
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.completed);
    final tools = (await hub.chats.messages(chatId))
        .where((message) => message.role == MessageRole.tool)
        .toList();
    expect(tools, hasLength(30));
    expect(
      tools.where((message) => message.text.contains('not executed')),
      isEmpty,
    );
  });

  test('turn token budget stops before the next tool call', () async {
    await setLimits({'maxTurnTokens': 50});
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _call(
            'c1',
            ToolNames.runCommand,
            jsonEncode({'command': 'echo one'}),
          ),
        ],
        usage: const LlmUsage(promptTokens: 40, completionTokens: 20),
      ),
    ]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.budget);
    final tools = (await hub.chats.messages(chatId))
        .where((message) => message.role == MessageRole.tool)
        .toList();
    expect(tools.single.text, contains('step limit'));
    expect(llm.requests, hasLength(1));
  });

  test(
    'exact usage suppresses the estimate for the rest of the turn',
    () async {
      final chatId = await createChat();
      final session = hub.session(chatId);
      final usage = <AgentUsageUpdated>[];
      final sub = session.events
          .where((event) => event is AgentUsageUpdated)
          .cast<AgentUsageUpdated>()
          .listen(usage.add);
      addTearDown(sub.cancel);
      llm.script.add([
        LlmCompleted(
          toolCalls: [
            _call(
              'c1',
              ToolNames.runCommand,
              jsonEncode({'command': 'echo one'}),
            ),
          ],
          usage: const LlmUsage(promptTokens: 100, completionTokens: 5),
        ),
      ]);
      llm.script.add([
        const LlmTextDelta('done'),
        const LlmCompleted(
          usage: LlmUsage(promptTokens: 120, completionTokens: 5),
        ),
      ]);

      expect(await runTurnEnd(session, 'hello'), TurnEnd.completed);

      // Оценка была только до первого точного значения. Дальше провайдер уже
      // известен, и оценка не подменяет его число.
      expect(usage.where((event) => event.estimated), hasLength(1));
      final exact = usage.where((event) => !event.estimated).toList();
      expect(exact, hasLength(2));
      expect(exact.last.promptTokens, 120);
    },
  );

  test('without exact usage every step keeps the estimate', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    final usage = <AgentUsageUpdated>[];
    final sub = session.events
        .where((event) => event is AgentUsageUpdated)
        .cast<AgentUsageUpdated>()
        .listen(usage.add);
    addTearDown(sub.cancel);
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _call(
            'c1',
            ToolNames.runCommand,
            jsonEncode({'command': 'echo one'}),
          ),
        ],
      ),
    ]);
    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.completed);

    // Провайдер не прислал usage: оценка — единственный источник размера.
    expect(usage.where((event) => event.estimated), hasLength(2));
    expect(usage.where((event) => !event.estimated), isEmpty);
  });

  test('the context window comes from the model catalog', () async {
    llm.models = const [
      LlmModelInfo(
        id: 'fake/model',
        name: 'Fake',
        supportsTools: true,
        contextLength: 1000000,
      ),
    ];
    await hub.models.refresh();
    final chatId = await createChat();
    final session = hub.session(chatId);
    final usage = <AgentUsageUpdated>[];
    final sub = session.events
        .where((event) => event is AgentUsageUpdated)
        .cast<AgentUsageUpdated>()
        .listen(usage.add);
    addTearDown(sub.cancel);
    llm.script.add([
      const LlmTextDelta('done'),
      const LlmCompleted(
        usage: LlmUsage(promptTokens: 120, completionTokens: 5),
      ),
    ]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.completed);

    // В чате окно не записано: оно должно прийти из каталога модели, а не
    // подмениться значением по умолчанию 128k.
    expect(usage, isNotEmpty);
    expect(usage.every((event) => event.limit == 1000000), isTrue);
  });

  test('turn cost budget uses catalog prices', () async {
    llm.models = const [
      LlmModelInfo(
        id: 'fake/model',
        name: 'Fake',
        supportsTools: true,
        promptPrice: '0.0001',
        completionPrice: '0.0001',
      ),
    ];
    await hub.models.refresh();
    await setLimits({'maxTurnCostUsd': 0.0001});
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _call(
            'c1',
            ToolNames.runCommand,
            jsonEncode({'command': 'echo one'}),
          ),
        ],
        usage: const LlmUsage(promptTokens: 10, completionTokens: 10),
      ),
    ]);

    expect(await runTurnEnd(session, 'hello'), TurnEnd.budget);
    expect(llm.requests, hasLength(1));
  });

  test('ProgressGuard warns and stops on repeated identical results', () async {
    final file = File('${tmp.path}/progress.txt')
      ..writeAsStringSync('same content\n');
    await setLimits({'progressRepeatLimit': 3});
    final chatId = await createChat();
    final session = hub.session(chatId);
    for (var i = 1; i <= 4; i++) {
      llm.script.add([
        LlmCompleted(
          toolCalls: [
            _call('c$i', ToolNames.readFile, jsonEncode({'path': file.path})),
          ],
        ),
      ]);
    }

    expect(await runTurnEnd(session, 'hello'), TurnEnd.stalled);
    final messages = await hub.chats.messages(chatId);
    final events = messages.where(
      (message) => message.role == MessageRole.event,
    );
    expect(
      events.any(
        (message) => message.text.contains('repeated the same action'),
      ),
      isTrue,
    );
    final tools = messages
        .where((message) => message.role == MessageRole.tool)
        .toList();
    expect(tools, hasLength(4));
    expect(
      tools.where((message) => message.text.contains('not executed')),
      isEmpty,
    );
  });

  test('model not found switches to the fallback model', () async {
    final chatId = await createChat();
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Primary', supportsTools: true),
      LlmModelInfo(id: 'fallback/model', name: 'Fallback', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(
      SettingsRepository.keyFallbackModel,
      'fallback/model',
    );
    llm.nextFailure = const LlmFailure(
      'model not found',
      statusCode: 404,
      modelNotFound: true,
    );
    llm.script.add([
      const LlmTextDelta('fallback answer'),
      const LlmCompleted(),
    ]);

    final session = hub.session(chatId);
    await runTurn(session, 'hello');

    final messages = await hub.chats.messages(chatId);
    expect(
      messages.any(
        (message) =>
            message.role == MessageRole.assistant &&
            message.text.contains('fallback answer'),
      ),
      isTrue,
    );
    expect(
      messages.any(
        (message) =>
            message.role == MessageRole.event &&
            message.text.contains('fallback/model'),
      ),
      isTrue,
    );
    expect(llm.requests.last.model, 'fallback/model');
  });

  test(
    'a retryable provider failure is retried before the turn fails',
    () async {
      final chatId = await createChat();
      final session = hub.session(chatId);
      llm.nextFailure = const LlmFailure(
        'rate limited',
        statusCode: 429,
        retryable: true,
      );
      llm.script.add([const LlmTextDelta('recovered'), const LlmCompleted()]);

      await runTurn(session, 'hello');

      expect(llm.requests, hasLength(2));
      final assistant = (await hub.chats.messages(chatId)).last;
      expect(assistant.role, MessageRole.assistant);
      expect(assistant.text, 'recovered');
    },
  );

  test('a stream that ends without completion is retried', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script
      ..add([const LlmTextDelta('partial')])
      ..add([const LlmTextDelta('answer'), const LlmCompleted()]);

    await runTurn(session, 'hello');

    expect(llm.requests, hasLength(2));
    final assistant = (await hub.chats.messages(chatId)).last;
    expect(assistant.role, MessageRole.assistant);
    expect(assistant.text, 'answer');
  });

  test('an error after completion does not repeat the answer', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script.add([const LlmTextDelta('answer'), const LlmCompleted()]);
    llm.streamErrorAfterScript = StateError('connection closed after done');

    await runTurn(session, 'hello');

    expect(llm.requests, hasLength(1));
    final assistant = (await hub.chats.messages(chatId)).last;
    expect(assistant.role, MessageRole.assistant);
    expect(assistant.text, 'answer');
  });

  test('auto model picks cheap or strong by task complexity', () async {
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    await hub.settings.write(SettingsRepository.keyAutoModelThreshold, '2');
    final chatId = await createChatWithId('auto-chat');
    final chat = (await hub.chats.chat(chatId))!;
    await hub.chats.saveChat(chat.copyWith(model: autoModelId));
    final session = hub.session(chatId);

    llm.script.add([const LlmTextDelta('short'), const LlmCompleted()]);
    await runTurn(session, 'переименуй переменную');
    expect(llm.requests.last.model, 'cheap/model');

    llm.script.add([const LlmTextDelta('long'), const LlmCompleted()]);
    await runTurn(session, 'разберись с архитектурой\n```dart\n$_longCode```');
    expect(llm.requests.last.model, 'strong/model');
  });

  test('a chat without its own model keeps the default', () async {
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    final chatId = await createChatWithId('default-chat');
    final session = hub.session(chatId);

    llm.script.add([const LlmTextDelta('default'), const LlmCompleted()]);
    await runTurn(session, 'разберись с архитектурой\n```dart\n$_longCode```');

    expect(llm.requests.last.model, 'fake/model');
  });

  test(
    'an explicit chat model is never replaced by automatic selection',
    () async {
      llm.models = const [
        LlmModelInfo(id: 'fake/model', name: 'Explicit', supportsTools: true),
        LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
        LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
      ];
      await hub.models.refresh();
      await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
      await hub.settings.write(
        SettingsRepository.keyAutoModelCheap,
        'cheap/model',
      );
      await hub.settings.write(
        SettingsRepository.keyAutoModelStrong,
        'strong/model',
      );
      final chatId = await createChat();
      final session = hub.session(chatId);

      llm.script.add([const LlmTextDelta('explicit'), const LlmCompleted()]);
      await runTurn(
        session,
        'разберись с архитектурой\n```dart\n$_longCode```',
      );

      expect(llm.requests.last.model, 'fake/model');
    },
  );

  test('fallback model wins over automatic selection', () async {
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
      LlmModelInfo(id: 'fallback/model', name: 'Fallback', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    await hub.settings.write(
      SettingsRepository.keyFallbackModel,
      'fallback/model',
    );
    final chatId = await createChatWithId('auto-fallback-chat');
    final chat = (await hub.chats.chat(chatId))!.copyWith(model: autoModelId);
    await hub.chats.saveChat(chat);
    final session = hub.session(chatId);
    llm.nextFailure = const LlmFailure(
      'model not found',
      statusCode: 404,
      modelNotFound: true,
    );
    llm.script.add([const LlmTextDelta('fallback'), const LlmCompleted()]);

    await runTurn(session, 'разберись с архитектурой\n```dart\n$_longCode```');

    expect(llm.requests.last.model, 'fallback/model');
  });

  test('subagent uses automatic selection when the parent is Auto', () async {
    final parentId = await createChatWithId('auto-parent');
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    final parent = (await hub.chats.chat(parentId))!
        .copyWith(model: autoModelId);

    Future<String> runModel(String task) async {
      llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
      final run = await hub.subagents.start(
        parent: parent,
        title: 'Task',
        task: task,
      );
      await hub.subagents.wait(run.id, chatId: parentId);
      return (await hub.chats.chat(run.id))!.model!;
    }

    expect(await runModel('переименуй переменную'), 'cheap/model');
    expect(
      await runModel('разберись с архитектурой\n```dart\n$_longCode```'),
      'strong/model',
    );
  });

  test('auto model picks a model that accepts the attachment', () async {
    llm.models = const [
      LlmModelInfo(
        id: 'fake/model',
        name: 'Default',
        supportsTools: true,
        inputModalities: ['text', 'file'],
      ),
      LlmModelInfo(
        id: 'cheap/model',
        name: 'Cheap',
        supportsTools: true,
        inputModalities: ['text'],
      ),
      LlmModelInfo(
        id: 'strong/model',
        name: 'Strong',
        supportsTools: true,
        inputModalities: ['text', 'file'],
      ),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    final chatId = await createChat();
    final chat = (await hub.chats.chat(chatId))!.copyWith(model: autoModelId);
    await hub.chats.saveChat(chat);
    final session = hub.session(chatId);
    final pdf = AttachmentRef(
      name: 'scan.pdf',
      mode: AttachmentMode.file,
      mimeType: 'application/pdf',
      sizeBytes: 8,
      bytes: Uint8List.fromList(utf8.encode('%PDF-1.4')),
    );
    llm.script.add([const LlmTextDelta('вижу PDF'), const LlmCompleted()]);

    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    await session.submit('что в файле?', attachments: [pdf]);
    await finished;

    // Рутина выбрала бы дешёвую модель, но PDF она не принимает.
    expect(llm.requests.single.model, 'strong/model');
  });

  test('a generous decide model overrides the heuristic route', () async {
    llm
      ..models = const [
        LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
        LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
        LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
        LlmModelInfo(
          id: 'decide/model',
          name: 'Decide',
          supportsDecisions: true,
        ),
      ]
      ..onDecide = (request) async => const LlmDecision(value: true);
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelDecide,
      'decide/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelDecideMode,
      AutoModelDecideMode.generous.settingValue,
    );
    final chatId = await createChat();
    final chat = (await hub.chats.chat(chatId))!.copyWith(model: autoModelId);
    await hub.chats.saveChat(chat);
    final session = hub.session(chatId);
    llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await runTurn(session, 'переименуй переменную');

    expect(llm.decisions.single.model, 'decide/model');
    expect(llm.requests.single.model, 'strong/model');
  });

  test('an exhausted daily budget does not ask the decide model', () async {
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
      LlmModelInfo(id: 'decide/model', name: 'Decide', supportsDecisions: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelCheap,
      'cheap/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelDecide,
      'decide/model',
    );
    await hub.settings.write(
      SettingsRepository.keyAutoModelDecideMode,
      AutoModelDecideMode.generous.settingValue,
    );
    final chatId = await createChatWithId('auto-budget-chat');
    final chat = (await hub.chats.chat(chatId))!.copyWith(model: autoModelId);
    await hub.chats.saveChat(chat);
    await hub.settings.saveDailyBudget(chatId, 0.5);
    await hub.settings.addDailyUsage(
      chatId,
      promptTokens: 1,
      completionTokens: 1,
      costUsd: 1,
    );
    final session = hub.session(chatId);
    final failures = <AppFailure>[];
    final sub = session.events.listen((event) {
      if (event is AgentFailureRaised) failures.add(event.failure);
    });
    addTearDown(sub.cancel);

    await runTurn(session, 'переименуй переменную');

    expect(failures.single.message, contains('daily spending limit'));
    // Auto-решение платное: при исчерпанном бюджете оно не должно уходить
    // провайдеру до проверки лимита.
    expect(llm.decisions, isEmpty);
  });

  test('model without tools is rejected before the request', () async {
    final chatId = await createChat();
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'No tools', supportsTools: false),
    ];
    await hub.models.refresh();
    final failures = <AppFailure>[];
    final session = hub.session(chatId);
    final sub = session.events.listen((event) {
      if (event is AgentFailureRaised) failures.add(event.failure);
    });
    addTearDown(sub.cancel);

    await runTurn(session, 'hello');

    expect(failures.single.message, contains('does not support tools'));
    expect(llm.requests, isEmpty);
  });

  test('context length failure retries once with a rebuilt request', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.nextFailure = const LlmFailure(
      'context length exceeded',
      contextLengthExceeded: true,
    );
    llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await runTurn(session, 'hello');

    final assistant = (await hub.chats.messages(chatId)).last;
    expect(assistant.role, MessageRole.assistant);
    expect(assistant.text, 'ok');
  });

  test('a length finish asks the model to continue the answer', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    llm.script
      ..add([
        const LlmTextDelta('part'),
        const LlmCompleted(finishReason: 'length'),
      ])
      ..add([const LlmTextDelta(' rest'), const LlmCompleted()]);

    await runTurn(session, 'hello');

    final messages = await hub.chats.messages(chatId);
    final answers = [
      for (final message in messages)
        if (message.role == MessageRole.assistant) message.text,
    ];
    final events = [
      for (final message in messages)
        if (message.role == MessageRole.event) message.text,
    ];
    expect(answers, ['part', ' rest']);
    expect(events.single, contains('cut by the model output limit'));
  });

  test('editing a message after compaction clears the stale summary', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    for (var seq = 1; seq <= 4; seq++) {
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm$seq',
          chatId: chatId,
          seq: seq,
          role: seq.isOdd ? MessageRole.user : MessageRole.assistant,
          createdAt: now,
          text: 'message $seq',
        ),
      );
    }
    final before = (await hub.chats.chat(chatId))!;
    await hub.chats.saveChat(
      before.copyWith(compactionSummary: 'old summary', compactedUntilSeq: 3),
    );

    final users = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.user) message,
    ];
    final session = hub.session(chatId);
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);

    expect(await session.editUserMessage(users.first.id, 'new task'), isTrue);
    await finished;

    final updated = (await hub.chats.chat(chatId))!;
    // Сводка описывала удалённые сообщения, а cutoff был больше нового seq.
    expect(updated.compactionSummary, isNull);
    expect(updated.compactedUntilSeq, 0);
  });

  test('subagent runs in a hidden chat and returns its result', () async {
    final chatId = await createChat();
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Fake', supportsTools: true),
    ];
    await hub.models.refresh();
    llm.script.add([const LlmTextDelta('child result'), const LlmCompleted()]);

    final parent = (await hub.chats.chat(chatId))!;
    final run = await hub.subagents.start(
      parent: parent,
      title: 'Child',
      task: 'child task',
      context: 'parent context',
    );
    final result = await hub.subagents.wait(run.id, chatId: chatId);

    expect(result.text, contains('child result'));
    expect(run.title, 'Child');
    final childMessages = await hub.chats.messages(run.id);
    expect(childMessages.first.text, contains('parent context'));
    expect(
      hub.subagents.readReport(run.id, chatId: chatId),
      contains('child result'),
    );
    final chunk = hub.subagents.readReport(
      run.id,
      chatId: chatId,
      offset: 0,
      limit: 5,
    );
    expect(chunk, contains('more: offset=5'));
    final child = await hub.chats.chat(run.id);
    expect(child?.kind, ChatKind.subagent);
    expect(child?.parentChatId, chatId);
    expect(child?.rootChatId, chatId);
    expect(child?.depth, 1);
    expect(
      (await hub.chats.watchChats().first).map((chat) => chat.id),
      isNot(contains(run.id)),
    );

    await hub.chats.deleteChat(chatId);
    expect(await hub.chats.chat(run.id), isNull);
  });

  test('subagent model follows parent, setting and tool strategy', () async {
    final chatId = await createChat();
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Parent', supportsTools: true),
      LlmModelInfo(id: 'cheap/model', name: 'Cheap', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(
      SettingsRepository.keySubagentModel,
      'cheap/model',
    );
    final parent = (await hub.chats.chat(chatId))!;

    Future<String> runModel(String? strategy) async {
      llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
      final run = await hub.subagents.start(
        parent: parent,
        title: 'Task',
        task: 'task',
        modelStrategy: strategy,
      );
      await hub.subagents.wait(run.id, chatId: chatId);
      return (await hub.chats.chat(run.id))!.model!;
    }

    expect(await runModel(null), 'cheap/model');
    expect(await runModel('default'), 'cheap/model');
    expect(await runModel('parent'), 'fake/model');

    await hub.settings.write(SettingsRepository.keySubagentModel, '');
    expect(await runModel('default'), 'fake/model');
  });

  test(
    'subagent reports are visible to the root and the parent only',
    () async {
      final chatId = await createChat();
      llm.models = const [
        LlmModelInfo(id: 'fake/model', name: 'Fake', supportsTools: true),
      ];
      await hub.models.refresh();
      final parent = (await hub.chats.chat(chatId))!;

      llm.script.add([
        const LlmTextDelta('child result'),
        const LlmCompleted(),
      ]);
      final child = await hub.subagents.start(
        parent: parent,
        title: 'Child',
        task: 'child task',
      );
      await hub.subagents.wait(child.id, chatId: chatId);

      final childChat = (await hub.chats.chat(child.id))!;
      llm.script.add([
        const LlmTextDelta('grandchild result'),
        const LlmCompleted(),
      ]);
      final grandchild = await hub.subagents.start(
        parent: childChat,
        title: 'Grandchild',
        task: 'grandchild task',
      );
      await hub.subagents.wait(grandchild.id, chatId: child.id);

      // Корень видит любую глубину, прямой родитель — своего ребёнка.
      expect(
        hub.subagents.readReport(grandchild.id, chatId: chatId),
        contains('grandchild result'),
      );
      expect(
        hub.subagents.readReport(grandchild.id, chatId: child.id),
        contains('grandchild result'),
      );

      await createChatWithId('chat-2');
      expect(hub.subagents.runFor(grandchild.id, 'chat-2'), isNull);
      expect(
        () => hub.subagents.readReport(grandchild.id, chatId: 'chat-2'),
        throwsStateError,
      );
      await expectLater(
        hub.subagents.wait(grandchild.id, chatId: 'chat-2'),
        throwsStateError,
      );

      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'read',
                ToolNames.readSubagentReport,
                jsonEncode({'runId': grandchild.id}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('done'), const LlmCompleted()]);
      await runTurn(hub.session('chat-2'), 'read a foreign subagent');

      final tool = (await hub.chats.messages('chat-2'))
          .firstWhere((message) => message.role == MessageRole.tool);
      expect(tool.text, contains('not found in this chat'));
      expect(tool.text, isNot(contains('grandchild result')));
    },
  );

  test('manual compaction records when and why it happened', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    for (var seq = 1; seq <= 4; seq++) {
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm$seq',
          chatId: chatId,
          seq: seq,
          role: seq.isOdd ? MessageRole.user : MessageRole.assistant,
          createdAt: now,
          text: 'message $seq',
        ),
      );
    }
    final session = hub.session(chatId);
    llm.script.add([const LlmTextDelta('summary'), const LlmCompleted()]);

    await session.compactNow(force: true);

    final updated = (await hub.chats.chat(chatId))!;
    expect(updated.compactedUntilSeq, greaterThan(0));
    final info = await hub.settings.readCompactionInfo(chatId);
    expect(info, isNotNull);
    expect(info!.reason, 'manual');
    expect(info.cutoffSeq, updated.compactedUntilSeq);
    expect(info.summaryChars, updated.compactionSummary?.length);
  });

  /// Готовит чат с историей, которую можно сжать, и возвращает её id.
  Future<String> chatReadyForCompaction() async {
    final chatId = await createChat();
    final now = DateTime.now();
    for (var seq = 1; seq <= 4; seq++) {
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm$seq',
          chatId: chatId,
          seq: seq,
          role: seq.isOdd ? MessageRole.user : MessageRole.assistant,
          createdAt: now,
          text: 'message $seq',
        ),
      );
    }
    return chatId;
  }

  /// Добавляет модели в каталог, чтобы они считались известными.
  Future<void> knowModels(List<String> ids) async {
    llm.models = [
      for (final id in ids) LlmModelInfo(id: id, name: id, supportsTools: true),
    ];
    await hub.models.refresh();
  }

  test('compaction prefers the memory model when it is known', () async {
    await knowModels(['memory/model', 'title/model']);
    await hub.settings.write(SettingsRepository.keyMemoryModel, 'memory/model');
    await hub.settings.write(SettingsRepository.keyTitleModel, 'title/model');
    final chatId = await chatReadyForCompaction();
    llm.script.add([const LlmTextDelta('summary'), const LlmCompleted()]);

    await hub.session(chatId).compactNow(force: true);

    expect(llm.requests.last.model, 'memory/model');
  });

  test(
    'compaction falls back to the title model when memory is unknown',
    () async {
      await knowModels(['title/model']);
      await hub.settings.write(
        SettingsRepository.keyMemoryModel,
        'missing/model',
      );
      await hub.settings.write(SettingsRepository.keyTitleModel, 'title/model');
      final chatId = await chatReadyForCompaction();
      llm.script.add([const LlmTextDelta('summary'), const LlmCompleted()]);

      await hub.session(chatId).compactNow(force: true);

      expect(llm.requests.last.model, 'title/model');
    },
  );

  test('compaction keeps an explicit chat-model choice for memory', () async {
    await knowModels(['title/model']);
    await hub.settings.write(SettingsRepository.keyMemoryModel, 'fake/model');
    await hub.settings.write(SettingsRepository.keyTitleModel, 'title/model');
    final chatId = await chatReadyForCompaction();
    llm.script.add([const LlmTextDelta('summary'), const LlmCompleted()]);

    await hub.session(chatId).compactNow(force: true);

    expect(llm.requests.last.model, 'fake/model');
  });

  test(
    'compaction uses the chat model when utility models are unknown',
    () async {
      await knowModels(['title/model']);
      await hub.settings.write(
        SettingsRepository.keyMemoryModel,
        'missing/model',
      );
      await hub.settings.write(
        SettingsRepository.keyTitleModel,
        'missing/title',
      );
      final chatId = await chatReadyForCompaction();
      llm.script.add([const LlmTextDelta('summary'), const LlmCompleted()]);

      await hub.session(chatId).compactNow(force: true);

      expect(llm.requests.last.model, 'fake/model');
    },
  );

  Future<void> waitUntil(bool Function() ready) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (!ready() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(ready(), isTrue);
  }

  /// Ждёт, пока в ленте появятся результаты ровно этих вызовов, в этом порядке.
  Future<List<ChatMessage>> waitForToolIds(
    String chatId,
    List<String> ids,
  ) async {
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    var tools = <ChatMessage>[];
    while (DateTime.now().isBefore(deadline)) {
      tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      final got = [for (final message in tools) message.toolCallId];
      if (got.length == ids.length) {
        var same = true;
        for (var i = 0; i < ids.length; i++) {
          if (got[i] != ids[i]) same = false;
        }
        if (same) return tools;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect([for (final message in tools) message.toolCallId], ids);
    return tools;
  }

  test('a model removed from OpenRouter is not blocked: the send fails with a model-missing failure and the catalog is rechecked', () async {
    final chatId = await createChat();
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Fake', supportsTools: true),
    ];
    await hub.models.refresh();
    // Модель исчезла с сервера, но в кеше ещё есть: следующий запрос вернёт 404.
    llm
      ..models = const [
        LlmModelInfo(id: 'other/model', name: 'Other', supportsTools: true),
      ]
      ..nextFailure = const LlmFailure(
        'No endpoints found for fake/model.',
        statusCode: 404,
        modelNotFound: true,
      );
    final session = hub.session(chatId);
    final failures = <AppFailure>[];
    final sub = session.events.listen((e) {
      if (e is AgentFailureRaised) failures.add(e.failure);
    });

    await runTurn(session, 'hello');
    await sub.cancel();

    expect(llm.requests, hasLength(1));
    expect(failures.single, isA<LlmFailure>());
    expect((failures.single as LlmFailure).modelNotFound, isTrue);
    expect(llm.listCalls, 2);
    expect(hub.models.state.statusOf('fake/model'), ModelStatus.unavailable);
  });

  test(
    'a binary file goes to the model once, in the first request of its turn',
    () async {
      final chatId = await createChat();
      llm
        ..models = const [
          LlmModelInfo(
            id: 'fake/model',
            name: 'Fake',
            inputModalities: ['text', 'file'],
            supportsTools: true,
          ),
        ]
        ..script.addAll([
          [const LlmTextDelta('вижу PDF'), const LlmCompleted()],
          [const LlmTextDelta('и ещё раз'), const LlmCompleted()],
        ]);
      await hub.models.refresh();
      final session = hub.session(chatId);
      final pdf = AttachmentRef(
        name: 'scan.pdf',
        mode: AttachmentMode.file,
        mimeType: 'application/pdf',
        sizeBytes: 8,
        bytes: Uint8List.fromList(utf8.encode('%PDF-1.4')),
      );

      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      await session.submit('что в файле?', attachments: [pdf]);
      await finished;
      await runTurn(session, 'а теперь?');

      expect(llm.requests, hasLength(2));
      final first = llm.requests.first.messages.lastWhere(
        (m) => m.role == LlmRole.user,
      );
      expect(first.files.single.name, 'scan.pdf');
      expect(first.files.single.mimeType, 'application/pdf');
      expect(first.content, contains('content is attached to this message'));

      final second = llm.requests[1].messages;
      expect(second.every((m) => m.files.isEmpty), isTrue);
      final earlier = second.firstWhere(
        (m) => m.role == LlmRole.user && m.content.contains('scan.pdf'),
      );
      expect(earlier.content, contains('no longer in context'));

      final stored = await hub.chats.messages(chatId);
      final user = stored.firstWhere((m) => m.text == 'что в файле?');
      expect(user.attachments.single.bytes, isNull);
      expect(user.attachments.single.name, 'scan.pdf');
    },
  );

  test(
    'a model without file input is refused before any request is sent',
    () async {
      final chatId = await createChat();
      llm.models = const [
        LlmModelInfo(
          id: 'fake/model',
          name: 'Fake',
          inputModalities: ['text'],
          supportsTools: true,
        ),
      ];
      await hub.models.refresh();
      final session = hub.session(chatId);
      final failures = <AppFailure>[];
      final sub = session.events.listen((e) {
        if (e is AgentFailureRaised) failures.add(e.failure);
      });

      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      await session.submit(
        'посмотри',
        attachments: [
          AttachmentRef(
            name: 'scan.pdf',
            mode: AttachmentMode.file,
            mimeType: 'application/pdf',
            sizeBytes: 8,
            bytes: Uint8List.fromList(utf8.encode('%PDF-1.4')),
          ),
        ],
      );
      await finished;
      await sub.cancel();

      expect(llm.requests, isEmpty);
      expect(failures.single.message, contains('does not accept'));
    },
  );

  test('model calls run_command, result is stored, turn completes', () async {
    final chatId = await createChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [_call('c1', 'run_command', '{"command":"echo hello"}')],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'say hello');

    final messages = await hub.chats.messages(chatId);
    expect(
      [for (final m in messages) m.role],
      [
        MessageRole.user,
        MessageRole.assistant,
        MessageRole.tool,
        MessageRole.assistant,
      ],
    );
    final toolMessage = messages[2];
    expect(toolMessage.toolCallId, 'c1');
    expect(toolMessage.text, contains('status: done'));
    expect(toolMessage.text, contains('hello'));
    expect(messages.last.text, 'done');

    final runs = await hub.chats.toolRunsForChat(chatId);
    expect(runs, hasLength(1));
    expect(runs.single.status, ToolRunStatus.done);
    expect(runs.single.outputText, contains('hello'));
    expect(
      runs.single.logPath,
      isNull,
      reason: 'log must be compacted into the DB',
    );
    expect(
      llm.requests.last.messages.any((m) => m.role == LlmRole.tool),
      isTrue,
    );
  });

  test(
    'read_file: шаг хранит путь вместо скрипта, вывод разбирается видом',
    () async {
      final chatId = await createChat();
      final file = File('${tmp.path}/sample.txt')
        ..writeAsStringSync('alpha\nbeta');
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call('c1', 'read_file', jsonEncode({'path': file.path})),
            ],
          ),
        ])
        ..add([const LlmTextDelta('готово'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'прочитай файл');

      final runs = await hub.chats.toolRunsForChat(chatId);
      expect(runs, hasLength(1));
      expect(runs.single.toolName, 'read_file');
      expect(runs.single.command, 'read ${file.path}');
      final parsed = parseReadFileOutput(runs.single.outputText ?? '');
      expect(parsed, isA<ReadFileText>());
      expect(
        [for (final line in (parsed! as ReadFileText).lines) line.text],
        ['alpha', 'beta'],
      );
    },
  );

  test('reasoning is stored on its step, streamed, and kept out of the model context', () async {
    final chatId = await createChat();
    final session = hub.session(chatId);
    final streamed = <AgentReasoningDelta>[];
    final sub = session.events
        .where((e) => e is AgentReasoningDelta)
        .cast<AgentReasoningDelta>()
        .listen(streamed.add);
    llm.script
      ..add([
        const LlmReasoningDelta('Рассуждение первого шага'),
        LlmCompleted(
          toolCalls: [_call('c1', 'run_command', '{"command":"echo hello"}')],
        ),
      ])
      ..add([
        const LlmReasoningDelta('Рассуждение финального шага'),
        const LlmTextDelta('done'),
        const LlmCompleted(),
      ]);

    await runTurn(session, 'say hello');
    await sub.cancel();

    final assistants = [
      for (final m in await hub.chats.messages(chatId))
        if (m.role == MessageRole.assistant) m,
    ];
    expect(assistants.map((m) => m.reasoning), [
      'Рассуждение первого шага',
      'Рассуждение финального шага',
    ]);
    expect(assistants.last.text, 'done');
    expect(streamed.map((e) => e.text), [
      'Рассуждение первого шага',
      'Рассуждение финального шага',
    ]);
    for (final request in llm.requests) {
      for (final message in request.messages) {
        expect(message.content, isNot(contains('Рассуждение')));
      }
    }
  });

  test(
    'a step with only reasoning is kept, and not replayed to the model',
    () async {
      final chatId = await createChat();
      llm.script
        ..add([
          const LlmReasoningDelta('Только мысли без ответа'),
          const LlmCompleted(),
        ])
        ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'первый вопрос');
      await runTurn(hub.session(chatId), 'второй вопрос');

      final assistants = [
        for (final m in await hub.chats.messages(chatId))
          if (m.role == MessageRole.assistant) m,
      ];
      expect(assistants.first.reasoning, 'Только мысли без ответа');
      expect(assistants.first.text, isEmpty);
      final secondRequest = llm.requests.last.messages;
      expect(
        [
          for (final m in secondRequest)
            if (m.role == LlmRole.assistant) m,
        ],
        isEmpty,
        reason: 'empty assistant step must not be sent back',
      );
    },
  );

  test('sudo is denied by policy and the model receives the denial', () async {
    final chatId = await createChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [_call('c1', 'run_command', '{"command":"sudo ls"}')],
        ),
      ])
      ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'escalate');

    final tool = (await hub.chats.messages(chatId))
        .firstWhere((m) => m.role == MessageRole.tool);
    expect(tool.text, startsWith('denied by policy'));
  });

  test(
    'ask mode: rejected approval is returned to the model without running',
    () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final approvals = broker.approvalRequests.listen((request) {
        broker.resolveApproval(
          request.id,
          const ApprovalDecision.deny(reason: 'not this time'),
        );
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                'run_command',
                '{"command":"mkdir should_not_exist"}',
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('stopped'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'make dir');

      final tool = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.tool);
      expect(tool.text, contains('rejected'));
      expect(tool.text, contains('not this time'));
      final runs = await hub.chats.toolRunsForChat(chatId);
      expect(runs.single.status, ToolRunStatus.denied);
    },
  );

  test(
    'queue mutations address an item id and reject a stale revision',
    () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final session = hub.session(chatId);
      final requested = Completer<ApprovalRequest>();
      final approvals = broker.approvalRequests.listen((request) {
        if (!requested.isCompleted) requested.complete(request);
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                ToolNames.runCommand,
                jsonEncode({'command': 'printf held'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

      final turn = session.submit('hold');
      final approval = await requested.future;
      await session.submit('first');
      await session.submit('second');
      expect(
        [for (final item in session.queue) item.text],
        ['first', 'second'],
      );
      final firstId = session.queue.first.id;
      final revision = session.queueRevision;

      expect(
        await session.takeQueued(firstId, expectedRevision: revision - 1),
        isNull,
      );
      expect(session.queue, hasLength(2));
      expect(session.queue.first.id, firstId);

      final taken = await session.takeQueued(
        firstId,
        expectedRevision: revision,
      );
      expect(taken?.text, 'first');
      expect([for (final item in session.queue) item.text], ['second']);
      expect(session.queue.single.id, isNot(firstId));

      broker.resolveApproval(approval.id, const ApprovalDecision.allowOnce());
      await turn;
    },
  );

  test(
    'steering joins the current turn and queue waits for the final answer',
    () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final session = hub.session(chatId);
      final requested = Completer<ApprovalRequest>();
      final approvals = broker.approvalRequests.listen((request) {
        if (!requested.isCompleted) requested.complete(request);
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                ToolNames.runCommand,
                jsonEncode({'command': 'printf held'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('steered answer'), const LlmCompleted()])
        ..add([const LlmTextDelta('next turn answer'), const LlmCompleted()]);

      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await session.submit('start');
      final approval = await requested.future;

      await session.submit('steer now', kind: QueuedPromptKind.steer);
      await session.submit('later', kind: QueuedPromptKind.queue);
      expect(
        [for (final item in session.queue) item.kind],
        [QueuedPromptKind.steer, QueuedPromptKind.queue],
      );

      broker.resolveApproval(approval.id, const ApprovalDecision.allowOnce());
      await finished;

      List<String> usersOf(LlmRequest request) => [
        for (final message in request.messages)
          if (message.role == LlmRole.user) message.content.split('\n').first,
      ];
      // Steering попало в запрос текущего хода; сообщение «на следующий ход»
      // появилось только в отдельном запросе после финального ответа.
      final prompts = [
        for (final request in llm.requests)
          if (usersOf(request).isNotEmpty) usersOf(request),
      ];
      expect(prompts, [
        ['start'],
        ['start', 'steer now'],
        ['start', 'steer now', 'later'],
      ]);
      expect(
        [
          for (final message in await hub.chats.messages(chatId))
            if (message.role == MessageRole.user) message.text,
        ],
        ['start', 'steer now', 'later'],
      );
    },
  );

  test(
    'send now puts a promoted next-turn message into the next request',
    () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final session = hub.session(chatId);
      final requested = Completer<ApprovalRequest>();
      final approvals = broker.approvalRequests.listen((request) {
        if (!requested.isCompleted) requested.complete(request);
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                ToolNames.runCommand,
                jsonEncode({'command': 'printf held'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('promoted answer'), const LlmCompleted()]);

      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await session.submit('start');
      final approval = await requested.future;
      await session.submit('later', kind: QueuedPromptKind.queue);
      // «Отправить сейчас» на элементе следующего хода: шаг уже прерван ради
      // него, поэтому сообщение обязано попасть в ближайший запрос.
      final itemId = session.queue.single.id;
      final revision = session.queueRevision;
      expect(
        await session.promoteQueued(itemId, expectedRevision: revision),
        isTrue,
      );

      broker.resolveApproval(approval.id, const ApprovalDecision.allowOnce());
      await finished;

      List<String> usersOf(LlmRequest request) => [
        for (final message in request.messages)
          if (message.role == LlmRole.user) message.content.split('\n').first,
      ];
      expect(
        [
          for (final request in llm.requests)
            if (usersOf(request).isNotEmpty) usersOf(request),
        ],
        [
          ['start'],
          ['start', 'later'],
        ],
      );
    },
  );

  test('pause stops at a step boundary and resume keeps queued work', () async {
    final chatId = await createChat(mode: PolicyMode.ask);
    final session = hub.session(chatId);
    final requested = Completer<ApprovalRequest>();
    final approvals = broker.approvalRequests.listen((request) {
      if (!requested.isCompleted) requested.complete(request);
    });
    addTearDown(approvals.cancel);
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'c1',
              ToolNames.runCommand,
              jsonEncode({'command': 'printf held'}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('resumed answer'), const LlmCompleted()]);

    final paused = session.events.firstWhere(
      (event) => event is AgentTurnFinished,
    );
    await session.submit('start');
    final approval = await requested.future;
    await session.submit('later', kind: QueuedPromptKind.queue);

    final origin = ActionOrigin(
      actor: ActionActor.user,
      deviceName: 'Tablet',
      at: DateTime.utc(2026, 11, 30),
    );
    await session.pause(origin: origin);
    expect(session.turnSnapshot.pauseRequested, isTrue);

    broker.resolveApproval(approval.id, const ApprovalDecision.allowOnce());
    final pausedEnd = await paused as AgentTurnFinished;

    expect(pausedEnd.end, TurnEnd.paused);
    expect(pausedEnd.origin?.deviceName, 'Tablet');
    expect(session.isRunning, isFalse);
    expect(session.turnSnapshot.paused, isTrue);
    // Очередь следующего хода пережила паузу и не влилась в завершённый шаг.
    expect([for (final item in session.queue) item.text], ['later']);
    // Пауза записана в durable-чекпоинт: её можно показать после перезапуска.
    final pausedCheckpoint = await hub.chats.turnCheckpoint(chatId);
    expect(pausedCheckpoint?.status, TurnCheckpointStatus.paused);
    expect(pausedCheckpoint?.queue.map((item) => item.text), ['later']);

    final resumed = session.events.firstWhere(
      (event) => event is AgentTurnFinished,
    );
    await session.continueAfterStepLimit();
    final resumedEnd = await resumed as AgentTurnFinished;
    expect(resumedEnd.end, TurnEnd.completed);
    expect(session.turnSnapshot.paused, isFalse);
    expect(
      [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.user) message.text,
      ],
      ['start', 'later'],
    );
  });

  test(
    'a repeated client message id does not create a second message',
    () async {
      final chatId = await createChat();
      final session = hub.session(chatId);
      llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );

      await session.submit('hello', clientMessageId: 'client-1');
      await session.submit('hello', clientMessageId: 'client-1');
      await finished;
      // Повтор после того, как сообщение уже записано: сеть могла потерять
      // ответ на первую попытку.
      await session.submit('hello', clientMessageId: 'client-1');

      final messages = await hub.chats.messages(chatId);
      final user = messages
          .where((message) => message.role == MessageRole.user)
          .toList();
      expect(user, hasLength(1));
      expect(user.single.clientMessageId, 'client-1');
    },
  );

  test('a repeated client message id is not queued twice', () async {
    final chatId = await createChat(mode: PolicyMode.ask);
    final session = hub.session(chatId);
    final requested = Completer<ApprovalRequest>();
    final approvals = broker.approvalRequests.listen((request) {
      if (!requested.isCompleted) requested.complete(request);
    });
    addTearDown(approvals.cancel);
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'c1',
              ToolNames.runCommand,
              jsonEncode({'command': 'printf held'}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await session.submit('hold');
    final approval = await requested.future;
    await session.submit('first', clientMessageId: 'queued-1');
    await session.submit('first', clientMessageId: 'queued-1');

    expect(session.queue, hasLength(1));
    expect(session.queue.single.clientMessageId, 'queued-1');

    broker.resolveApproval(approval.id, const ApprovalDecision.allowOnce());
  });

  test('allowTurn grants the exact command for the rest of the turn', () async {
    final chatId = await createChat(mode: PolicyMode.ask);
    final requested = <String>[];
    final approvals = broker.approvalRequests.listen((request) {
      requested.add(request.id);
      broker.resolveApproval(request.id, const ApprovalDecision.allowTurn());
    });
    addTearDown(approvals.cancel);
    final command = 'mkdir -p ${tmp.path}/granted';
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call('c1', ToolNames.runCommand, jsonEncode({'command': command})),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call('c2', ToolNames.runCommand, jsonEncode({'command': command})),
          ],
        ),
      ])
      ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'run twice');

    final runs = await hub.chats.toolRunsForChat(chatId);
    expect(runs, hasLength(2));
    expect(runs.every((run) => run.status == ToolRunStatus.done), isTrue);
    expect(requested, hasLength(1), reason: 'second call uses the grant');
    expect(Directory('${tmp.path}/granted').existsSync(), isTrue);
  });

  test(
    'ask mode: approved command stays one run that moves from waiting to done',
    () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final requested = <String>[];
      final approvals = broker.approvalRequests.listen((request) {
        requested.add(request.id);
        broker.resolveApproval(request.id, const ApprovalDecision.allowOnce());
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call('c1', 'run_command', '{"command":"printf approved"}'),
            ],
          ),
        ])
        ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'say approved');

      final runs = await hub.chats.toolRunsForChat(chatId);
      expect(runs, hasLength(1), reason: 'approval must not duplicate the run');
      expect(runs.single.id, requested.single);
      expect(runs.single.status, ToolRunStatus.done);
      expect(runs.single.outputText, contains('approved'));
    },
  );

  test(
    'edit of a user message truncates later history and reruns the turn',
    () async {
      final chatId = await createChat();
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [_call('c1', 'run_command', '{"command":"echo first"}')],
          ),
        ])
        ..add([const LlmTextDelta('first done'), const LlmCompleted()]);
      final session = hub.session(chatId);
      await runTurn(session, 'first task');

      final userMessage = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.user);
      llm.script.add([const LlmTextDelta('second done'), const LlmCompleted()]);
      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      await session.editUserMessage(userMessage.id, 'edited task');
      await finished;

      final messages = await hub.chats.messages(chatId);
      expect(
        [for (final m in messages) m.role],
        [MessageRole.user, MessageRole.assistant],
      );
      expect(messages.first.text, 'edited task');
      expect(messages.last.text, 'second done');
      expect(await hub.chats.toolRunsForChat(chatId), isEmpty);
    },
  );

  /// Ждёт, пока фоновая генерация заголовка сохранит результат.
  Future<Chat> waitForGeneratedTitle(String chatId) async {
    for (var i = 0; i < 500; i++) {
      final chat = await hub.chats.chat(chatId);
      if (chat != null && chat.titleSource != ChatTitleSource.none) {
        return chat;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('title was not generated');
  }

  group('chat title', () {
    test('generated title replaces the fallback and is sanitized', () async {
      final chatId = await createChat(titleSource: ChatTitleSource.none);
      llm
        ..titleReply = '"Счётчик от 1 до 40".'
        ..script.add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'запусти счётчик от 1 до 40');

      final chat = await waitForGeneratedTitle(chatId);
      expect(chat.title, 'Счётчик от 1 до 40');
      expect(chat.titleSource, ChatTitleSource.generated);
      expect(llm.titleRequests.single.reasoning, ReasoningEffort.none);
      expect(llm.titleRequests.single.maxTokens, ChatTitle.maxTokens);
    });

    test('empty title model setting falls back to the default model', () async {
      final chatId = await createChat(titleSource: ChatTitleSource.none);
      await hub.settings.write(SettingsRepository.keyTitleModel, '');
      llm
        ..titleReply = 'Заголовок'
        ..script.add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'задача');

      await waitForGeneratedTitle(chatId);
      expect(llm.titleRequests.single.model, 'fake/model');
    });

    test('configured title model is used for the title request', () async {
      final chatId = await createChat(titleSource: ChatTitleSource.none);
      await hub.settings.write(SettingsRepository.keyTitleModel, 'title/model');
      llm
        ..titleReply = 'Заголовок'
        ..script.add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'задача');

      await waitForGeneratedTitle(chatId);
      expect(llm.titleRequests.single.model, 'title/model');
    });

    test('unusable reply keeps the fallback and is logged', () async {
      final chatId = await createChat(titleSource: ChatTitleSource.none);
      llm
        ..titleReply = 'The user wants a short chat title for their request'
        ..script.add([const LlmTextDelta('done'), const LlmCompleted()]);
      final logged = Logger.root.onRecord.firstWhere(
        (r) => r.message.contains('unusable model reply'),
      );

      await runTurn(hub.session(chatId), 'запусти счётчик');

      await logged;
      final chat = await hub.chats.chat(chatId);
      expect(chat!.titleSource, ChatTitleSource.none);
      expect(chat.title, 'запусти счётчик');
    });
  });

  test(
    'opening a chat shows its history after one state change, not a sequence',
    () async {
      final chatId = await createChat();
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: DateTime.now(),
          text: 'привет',
        ),
      );
      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);
      final states = <ChatState>[];
      final sub = bloc.stream.listen(states.add);
      addTearDown(sub.cancel);

      bloc.add(ChatOpened(chatId));
      final opened = await bloc.stream.firstWhere(
        (s) => !s.loading && s.chat != null,
      );

      expect(opened.messages.single.text, 'привет');
      // Спиннер и один итог: промежуточные перерисовки открытия не нужны.
      expect(states.where((s) => !s.loading).length, 1);
      expect(states.length, lessThanOrEqualTo(2));
    },
  );

  test('a card snapshot keeps the answer draft typed on this screen', () async {
    final chatId = await createChat();
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    final opened = bloc.stream.firstWhere((s) => !s.loading && s.chat != null);
    bloc.add(ChatOpened(chatId));
    await opened;

    broker.askUser(chatId, 'q1', 'continue?');
    await bloc.stream.firstWhere((s) => s.questions.isNotEmpty);

    // Вторая карточка перечитывает снимок из брокера, а он знает только
    // последнюю сохранённую версию. Пауза записи ещё не вышла, поэтому без
    // переноса текста из состояния поле откатилось бы прямо во время набора.
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'because the test covers it',
      ),
    );
    broker.askUser(chatId, 'q2', 'and then?');
    await bloc.stream.firstWhere((s) => s.questions.length == 2);

    expect(
      bloc.state.questions
          .firstWhere((question) => question.id == 'q1')
          .answerDraft
          .text,
      'because the test covers it',
    );
  });

  test('a card resolution keeps the draft typed on another card', () async {
    final chatId = await createChat();
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    final opened = bloc.stream.firstWhere((s) => !s.loading && s.chat != null);
    bloc.add(ChatOpened(chatId));
    await opened;

    broker
      ..askUser(chatId, 'q1', 'continue?')
      ..askUser(chatId, 'q2', 'and then?');
    await bloc.stream.firstWhere((s) => s.questions.length == 2);

    // Пауза записи ещё не вышла: в брокере черновик q1 остаётся пустым.
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'typed but not saved yet',
      ),
    );
    await bloc.stream.firstWhere(
      (s) =>
          s.questions
              .firstWhere((question) => question.id == 'q1')
              .answerDraft
              .text ==
          'typed but not saved yet',
    );

    // q2 закрывают с другого экрана: снимок карточек перечитывается, но
    // набранный текст q1 не должен откатиться к пустому серверному черновику.
    final refreshed = bloc.stream.firstWhere((s) => s.questions.length == 1);
    broker.answer('q2', 'yes');
    final state = await refreshed.timeout(const Duration(seconds: 1));
    expect(state.questions.single.answerDraft.text, 'typed but not saved yet');
  });

  test('a foreign resolution leaves one signed notice', () async {
    final chatId = await createChat();
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    final opened = bloc.stream.firstWhere((s) => !s.loading && s.chat != null);
    bloc.add(ChatOpened(chatId));
    await opened;

    final origin = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 'phone-session',
      deviceKey: 'phone',
      clientId: 'phone',
      deviceName: 'iPhone',
      at: DateTime.utc(2026, 11, 30, 14, 32),
    );
    unawaited(
      broker.requestApproval(
        ApprovalRequest(
          id: 'a1',
          chatId: chatId,
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      ),
    );
    await bloc.stream.firstWhere((s) => s.approvals.isNotEmpty);

    final signed = bloc.stream.firstWhere((s) => s.actionNotices.isNotEmpty);
    broker.resolveApproval('a1', const ApprovalDecision.deny(), origin: origin);
    final state = await signed.timeout(const Duration(seconds: 1));

    expect(state.approvals, isEmpty);
    expect(state.actionNotices.single.id, 'approvalDenied:a1');
    expect(state.actionNotices.single.origin, origin);
  });

  test(
    'read watermark follows a cursor rolled back by a history rewrite',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      Future<void> message(String id, int seq, MessageRole role) =>
          hub.chats.insertMessage(
            ChatMessage(
              id: id,
              chatId: chatId,
              seq: seq,
              role: role,
              createdAt: now,
              text: id,
            ),
          );
      await message('u1', 1, MessageRole.user);
      await message('a2', 2, MessageRole.assistant);
      await message('a3', 3, MessageRole.assistant);
      // Пользователь дочитал до второго ответа, но не до третьего.
      await hub.chats.markRead(chatId, seq: 2);

      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);
      final opened = bloc.stream.firstWhere(
        (s) => !s.loading && s.chat != null,
      );
      bloc.add(ChatOpened(chatId));
      await opened;

      // Лента у конца: водяной знак доходит до последнего сообщения.
      final read = bloc.stream.firstWhere((s) => s.chat?.lastReadSeq == 3);
      bloc.add(const ChatReadRequested(3));
      await read;

      // Перезапись истории: ответы с seq 2 удалены, курсор откатился до 1.
      await hub.chats.deleteMessagesFrom(chatId, 2);
      await message('a2-new', 2, MessageRole.assistant);
      expect((await hub.chats.chat(chatId))!.lastReadSeq, 1);

      // Открытие заново читает откатанный курсор и опускает водяной знак.
      final reopened = bloc.stream.firstWhere(
        (s) => !s.loading && s.chat?.lastReadSeq == 1,
      );
      bloc.add(ChatOpened(chatId));
      await reopened;

      // seq 2 меньше прежнего водяного знака 3, но его всё равно нужно
      // отправить: иначе новый ответ останется непрочитанным в списке чатов.
      final reread = bloc.stream.firstWhere((s) => s.chat?.lastReadSeq == 2);
      bloc.add(const ChatReadRequested(2));
      await reread;

      final chat = (await hub.chats.chat(chatId))!;
      expect(chat.lastReadSeq, 2);
      expect(chat.unreadCount, 0);
    },
  );

  test(
    'deleting an open chat closes it instead of reloading an empty record',
    () async {
      final chatId = await createChat();
      final api = LocalChatApi(hub);
      final bloc = ChatBloc(api, LiveOutputBus(), drafts);
      addTearDown(bloc.close);
      bloc.add(ChatOpened(chatId));
      await bloc.stream.firstWhere((s) => !s.loading && s.chatId == chatId);

      final deleted = bloc.stream.firstWhere((s) => s.chatDeleted);
      await api.deleteChat(chatId);
      final state = await deleted.timeout(const Duration(seconds: 3));

      expect(state.chatId, chatId);
      expect(state.loading, isFalse);
      expect(state.isRunning, isFalse);
      expect(state.messages, isEmpty);
    },
  );

  test(
    'opening a chat that no longer exists shows the deleted state',
    () async {
      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);

      bloc.add(const ChatOpened('missing-chat'));
      final state = await bloc.stream
          .firstWhere((s) => s.chatDeleted)
          .timeout(const Duration(seconds: 3));

      expect(state.chatId, 'missing-chat');
      expect(state.loading, isFalse);
    },
  );

  test('a chat from the list is in the first state, so its header and composer never blank out', () async {
    final chatId = await createChat();
    final chat = (await hub.chats.chat(chatId))!;
    final bloc = ChatBloc(
      LocalChatApi(hub),
      LiveOutputBus(),
      drafts,
      seedChat: chat,
    );
    addTearDown(bloc.close);

    // До любого события: шапка и композер уже есть, лента ждёт загрузки.
    expect(bloc.state.chat?.id, chatId);
    expect(bloc.state.loading, isTrue);

    final states = <ChatState>[];
    final sub = bloc.stream.listen(states.add);
    addTearDown(sub.cancel);
    bloc.add(ChatOpened(chatId));
    await bloc.stream.firstWhere((s) => !s.loading);

    // Ни одно промежуточное состояние не теряет чат: шапка не мигает.
    expect(states, isNotEmpty);
    expect(states.every((s) => s.chat?.id == chatId), isTrue);
  });

  test('switching to a chat not in the list keeps the previous chat settings until the new chat loads', () async {
    final first = await createChat();
    final second = await createChatWithId('chat-2');
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(first));
    await bloc.stream.firstWhere((s) => !s.loading && s.chatId == first);

    bloc.add(ChatOpened(second));
    final switching = await bloc.stream.firstWhere((s) => s.chatId == second);
    // Пока грузится второй чат: композер и шапка ещё от первого, лента пустая и в загрузке.
    expect(switching.loading, isTrue);
    expect(switching.chat?.id, first);
    expect(switching.messages, isEmpty);

    final loaded = await bloc.stream.firstWhere((s) => !s.loading);
    expect(loaded.chat?.id, second);
  });

  test(
    'switching to a seeded chat shows its header and composer at once',
    () async {
      final first = await createChat();
      final second = await createChatWithId('chat-2');
      final secondChat = (await hub.chats.chat(second))!;
      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);
      bloc.add(ChatOpened(first));
      await bloc.stream.firstWhere((s) => !s.loading && s.chatId == first);

      bloc.add(ChatOpened(second, seedChat: secondChat));
      final switching = await bloc.stream.firstWhere((s) => s.chatId == second);
      expect(switching.chat?.id, second);
      expect(switching.loading, isTrue);
      await bloc.stream.firstWhere((s) => !s.loading);
    },
  );

  test('a host added while the chat is open reaches the composer without switching chats', () async {
    final chatId = await createChat();
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(chatId));
    await bloc.stream.firstWhere((s) => !s.loading);
    expect(bloc.state.hosts.map((h) => h.id), ['local']);

    // Подписка до записи: изменение приходит в блок, а не теряется между записью и подпиской.
    final withNewHost = bloc.stream.firstWhere((s) => s.hosts.length == 2);
    final now = DateTime.now();
    await hub.hosts.save(
      Host(
        id: 'ssh-1',
        name: 'Prod',
        kind: HostKind.ssh,
        address: 'example.com',
        username: 'deploy',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final state = await withNewHost;
    expect(state.hosts.map((h) => h.id), ['local', 'ssh-1']);
    expect(state.chatId, chatId);
  });

  test('each chat keeps its own draft: switching away and back restores it and saves it to the database', () async {
    final first = await createChat();
    final second = await createChatWithId('chat-2');
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(first));
    await bloc.stream.firstWhere((s) => !s.loading && s.chatId == first);

    bloc
      ..add(const ChatDraftEdited('черновик первого'))
      ..add(ChatOpened(second));
    final other = await bloc.stream.firstWhere(
      (s) => !s.loading && s.chatId == second,
    );
    // Во втором чате черновика ещё нет: поле пустое.
    expect(other.draft, isEmpty);

    bloc
      ..add(const ChatDraftEdited('черновик второго'))
      ..add(ChatOpened(first));
    final back = await bloc.stream.firstWhere(
      (s) => !s.loading && s.chatId == first,
    );
    expect(back.draft, 'черновик первого');

    await drafts.flush();
    expect((await hub.chats.chat(first))!.draft.text, 'черновик первого');
    expect((await hub.chats.chat(second))!.draft.text, 'черновик второго');
  });

  test('attachments of a draft belong to their chat too', () async {
    final first = await createChat();
    final second = await createChatWithId('chat-2');
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(first));
    await bloc.stream.firstWhere((s) => !s.loading && s.chatId == first);

    bloc
      ..add(
        const ChatAttachmentsAdded([
          AttachmentRef(
            name: 'notes.txt',
            mode: AttachmentMode.attach,
            content: 'заметка',
            sizeBytes: 7,
          ),
        ]),
      )
      ..add(ChatOpened(second));
    final other = await bloc.stream.firstWhere(
      (s) => !s.loading && s.chatId == second,
    );
    expect(other.attachments, isEmpty);

    bloc.add(ChatOpened(first));
    final back = await bloc.stream.firstWhere(
      (s) => !s.loading && s.chatId == first,
    );
    expect(back.attachments.single.name, 'notes.txt');

    await drafts.flush();
    final saved = (await hub.chats.chat(first))!.draft;
    expect(saved.attachments.single.content, 'заметка');
  });

  test('sending clears the draft of the chat right away', () async {
    final chatId = await createChat();
    llm.script.add([const LlmTextDelta('ок'), const LlmCompleted()]);
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(chatId));
    await bloc.stream.firstWhere((s) => !s.loading);

    bloc.add(const ChatDraftEdited('вопрос'));
    final finished = hub.allEvents.firstWhere((e) => e is AgentTurnFinished);
    bloc.add(const ChatSubmitted('вопрос', clientMessageId: 'test-send-1'));
    await finished;

    expect(drafts.of(chatId).isEmpty, isTrue);
    await drafts.flush();
    expect((await hub.chats.chat(chatId))!.draft.isEmpty, isTrue);
  });

  test('a new chat opens ready: the default model is selected at once, without a loading state', () async {
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    final states = <ChatState>[];
    final sub = bloc.stream.listen(states.add);
    addTearDown(sub.cancel);

    bloc.add(const ChatDraftOpened());
    await bloc.stream.firstWhere((s) => s.unsaved);

    expect(bloc.state.effectiveModelId, 'fake/model');
    expect(bloc.state.hosts.map((h) => h.id), ['local']);
    // Ни одного состояния с загрузкой: композер и шапка сразу готовы, без спиннера и скелета.
    expect(states.any((s) => s.loading), isFalse);
  });

  test(
    'a new chat opens in Auto when automatic selection is configured',
    () async {
      llm.models = const [
        LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
        LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
      ];
      await hub.models.refresh();
      await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
      await hub.settings.write(
        SettingsRepository.keyAutoModelStrong,
        'strong/model',
      );
      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);

      bloc.add(const ChatDraftOpened());
      await bloc.stream.firstWhere((s) => s.unsaved);

      expect(bloc.state.isAutoModel, isTrue);
      expect(bloc.state.effectiveModelId, 'fake/model');
      expect(bloc.autoModelAvailable, isTrue);
    },
  );

  test('disabling Auto returns an auto chat to the default model', () async {
    llm.models = const [
      LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
      LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: true),
    ];
    await hub.models.refresh();
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
    await hub.settings.write(
      SettingsRepository.keyAutoModelStrong,
      'strong/model',
    );
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);

    bloc.add(const ChatDraftOpened());
    await bloc.stream.firstWhere((s) => s.unsaved);
    expect(bloc.state.isAutoModel, isTrue);

    final changed = bloc.stream.firstWhere((s) => !s.isAutoModel);
    await hub.settings.write(SettingsRepository.keyAutoModelSelection, null);
    await changed;

    // Сохранённый выбор не стирается: при включении режима чат снова станет
    // Auto, но пока настройка выключена, он ведёт себя как обычный.
    expect(bloc.state.chat?.model, autoModelId);
    expect(bloc.state.isAutoModel, isFalse);
    expect(bloc.state.effectiveModelId, 'fake/model');
    expect(bloc.autoModelAvailable, isFalse);
  });

  test(
    'a new chat stays on the default when the strong model has no tools',
    () async {
      llm.models = const [
        LlmModelInfo(id: 'fake/model', name: 'Default', supportsTools: true),
        LlmModelInfo(id: 'strong/model', name: 'Strong', supportsTools: false),
      ];
      await hub.models.refresh();
      await hub.settings.write(SettingsRepository.keyAutoModelSelection, 'yes');
      await hub.settings.write(
        SettingsRepository.keyAutoModelStrong,
        'strong/model',
      );
      final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
      addTearDown(bloc.close);

      bloc.add(const ChatDraftOpened());
      await bloc.stream.firstWhere((s) => s.unsaved);

      expect(bloc.state.isAutoModel, isFalse);
      expect(bloc.autoModelAvailable, isFalse);
    },
  );

  test('a new chat is ready in the very first state: no read is awaited before the body appears', () {
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);

    // Сразу после создания блока (без await): чат, модель и хосты уже в состоянии первого кадра.
    expect(bloc.state.chatId, isNotNull);
    expect(bloc.state.chat, isNotNull);
    expect(bloc.state.unsaved, isTrue);
    expect(bloc.state.effectiveModelId, 'fake/model');
  });

  test('a new chat stays out of the database until the first send, then is saved and reported', () async {
    final created = <String>[];
    final bloc = ChatBloc(
      LocalChatApi(hub),
      LiveOutputBus(),
      drafts,
      onChatCreated: created.add,
    );
    addTearDown(bloc.close);
    bloc.add(const ChatDraftOpened());
    await bloc.stream.firstWhere((s) => s.unsaved);
    final id = bloc.state.chatId!;

    expect(await hub.chats.chat(id), isNull);
    expect(await hub.chats.watchChats().first, isEmpty);

    llm.script.add([const LlmTextDelta('ок'), const LlmCompleted()]);
    final finished = hub.allEvents.firstWhere((e) => e is AgentTurnFinished);
    bloc.add(const ChatSubmitted('вопрос', clientMessageId: 'test-send-2'));
    await finished;

    expect(bloc.state.unsaved, isFalse);
    expect(created, [id]);
    expect((await hub.chats.chat(id))!.id, id);
    expect((await hub.chats.messages(id)).first.text, 'вопрос');
  });

  test('a new chat takes the draft of the chat it was opened from and clears that chat', () async {
    final first = await createChat();
    final bloc = ChatBloc(LocalChatApi(hub), LiveOutputBus(), drafts);
    addTearDown(bloc.close);
    bloc.add(ChatOpened(first));
    await bloc.stream.firstWhere((s) => !s.loading);
    drafts.update(first, const ChatDraft(text: 'черновик'));

    bloc.add(const ChatDraftOpened());
    await bloc.stream.firstWhere((s) => s.unsaved);
    final fresh = bloc.state.chatId!;

    expect(fresh, isNot(first));
    expect(bloc.state.draft, 'черновик');
    expect(drafts.of(fresh).text, 'черновик');
    expect(drafts.of(first).isEmpty, isTrue);
    // Перенос сохраняется в БД сразу; новый чат в БД не появился.
    expect((await hub.chats.chat(first))!.draft.isEmpty, isTrue);
    expect(await hub.chats.chat(fresh), isNull);
  });

  /// Виртуальный Host с его ФС и чатом на нём. Политика yolo: подтверждения не мешают проверке.
  Future<String> createVirtualChat() async {
    final now = DateTime.now();
    final sandbox = Host(
      id: 'sandbox',
      name: 'Sandbox',
      kind: HostKind.virtual,
      createdAt: now,
      updatedAt: now,
    );
    await HostRepository(db, MemorySecretStore()).save(sandbox);
    await VirtualHostProvisioner(db).provision(sandbox);
    await hub.chats.saveChat(
      Chat(
        id: 'sandbox-chat',
        hostId: sandbox.id,
        title: 'sandbox',
        createdAt: now,
        updatedAt: now,
        policyMode: PolicyMode.yolo,
        model: 'fake/model',
      ),
    );
    return 'sandbox-chat';
  }

  test(
    'run_command on a virtual host writes and reads its own file system',
    () async {
      final chatId = await createVirtualChat();
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                'run_command',
                '{"command":"echo hi > note.txt && cat note.txt"}',
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'write a note');

      final tool = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.tool);
      expect(tool.text, contains('status: done'));
      expect(tool.text, contains('hi'));
    },
  );

  test(
    'non-zero command result is a result error, not a call failure',
    () async {
      final chatId = await createVirtualChat();
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [_call('c1', 'run_command', '{"command":"exit 3"}')],
          ),
        ])
        ..add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'fail with a code');

      final tool = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.tool);
      expect(tool.text, contains('status: done'));
      expect(tool.text, contains('result: error'));
      expect(tool.text, contains('exit_code: 3'));

      final run = (await hub.chats.toolRunsForChat(chatId)).single;
      expect(run.status, ToolRunStatus.done);
      expect(run.resultError, isTrue);
      expect(run.exitCode, 3);
    },
  );

  test('virtual host run_command receives stdin', () async {
    final chatId = await createVirtualChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'stdin',
              ToolNames.runCommand,
              jsonEncode({'command': 'cat', 'stdin': 'virtual stdin'}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'read stdin');

    final tool = (await hub.chats.messages(chatId))
        .firstWhere((message) => message.role == MessageRole.tool);
    expect(tool.text, contains('status: done'));
    expect(tool.text, contains('virtual stdin'));
  });

  test('background run_command on a virtual host is refused and the model is told why', () async {
    final chatId = await createVirtualChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'c1',
              'run_command',
              '{"command":"sleep 5","background":true}',
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('ok'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'wait in background');

    final tool = (await hub.chats.messages(chatId))
        .firstWhere((m) => m.role == MessageRole.tool);
    expect(tool.text, contains('background is not supported'));
    expect(await hub.chats.toolRunsForChat(chatId), isEmpty);
  });

  test(
    'write then read of the same file sees the write, in call order',
    () async {
      final chatId = await createVirtualChat();
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'w',
                'write_file',
                jsonEncode({
                  'path': '/home/agent/note.txt',
                  'content': 'hello from write',
                }),
              ),
              _call(
                'r',
                'read_file',
                jsonEncode({'path': '/home/agent/note.txt'}),
              ),
              _call(
                'o',
                'read_file',
                jsonEncode({'path': '/home/agent/other.txt'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('done'), const LlmCompleted()]);

      await runTurn(hub.session(chatId), 'write and check');

      final tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      expect(
        [for (final message in tools) message.toolCallId],
        ['w', 'r', 'o'],
      );
      expect(tools[1].text, contains('hello from write'));
    },
  );

  test('file tools create, copy, move, find, stat and delete a file', () async {
    final chatId = await createChat();
    final dir = '${tmp.path}/fileops';
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call('mkdir', ToolNames.makeDir, jsonEncode({'path': dir})),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'write',
              ToolNames.writeFile,
              jsonEncode({'path': '$dir/a.txt', 'content': 'alpha'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'patch',
              ToolNames.applyPatch,
              jsonEncode({
                'path': '$dir/a.txt',
                'patch': '@@ -1,1 +1,1 @@\n-alpha\n+beta',
              }),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'copy',
              ToolNames.copyPath,
              jsonEncode({'from': '$dir/a.txt', 'to': '$dir/b.txt'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'move',
              ToolNames.movePath,
              jsonEncode({'from': '$dir/b.txt', 'to': '$dir/c.txt'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'glob',
              ToolNames.glob,
              jsonEncode({'pattern': '*.txt', 'path': dir}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'stat',
              ToolNames.statPath,
              jsonEncode({'path': '$dir/c.txt'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'delete',
              ToolNames.deleteFile,
              jsonEncode({'path': '$dir/c.txt'}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'file operations');

    expect(File('$dir/a.txt').readAsStringSync(), 'beta');
    expect(File('$dir/b.txt').existsSync(), isFalse);
    expect(File('$dir/c.txt').existsSync(), isFalse);
    final messages = await hub.chats.messages(chatId);
    final tools = [
      for (final message in messages)
        if (message.role == MessageRole.tool) message,
    ];
    expect(
      [for (final message in tools) message.toolCallId],
      ['mkdir', 'write', 'patch', 'copy', 'move', 'glob', 'stat', 'delete'],
    );
    final runs = await hub.chats.toolRunsForMessages([
      for (final message in messages) message.id,
    ]);
    expect(runs.where((run) => run.status != ToolRunStatus.done), isEmpty);
  });

  test('run_command accepts stdin, timeout and pager defaults', () async {
    final chatId = await createChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'stdin',
              ToolNames.runCommand,
              jsonEncode({'command': 'cat', 'stdin': 'hello from stdin'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'pager',
              ToolNames.runCommand,
              jsonEncode({'command': r'printf "%s" "$PAGER"'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'timeout',
              ToolNames.runCommand,
              jsonEncode({'command': 'echo no', 'timeout': 99999}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'short-timeout',
              ToolNames.runCommand,
              jsonEncode({'command': 'sleep 2', 'timeout': 1}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'check run options');

    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(tools.first.text, contains('hello from stdin'));
    expect(tools[1].text, contains('cat'));
    expect(tools[2].text, contains('timeout'));
    expect(tools[3].text, contains('timedOut'));
  });

  test(
    'forkChat copies history and state without changing the source',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'u1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'original question',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'a1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
          text: 'original answer',
        ),
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'r1',
          chatId: chatId,
          messageId: 'a1',
          toolName: ToolNames.readFile,
          argsJson: '{"path":"a.txt"}',
          status: ToolRunStatus.done,
          startedAt: now,
          finishedAt: now,
          resultPreview: 'text',
        ),
      );
      final source = (await hub.chats.chat(chatId))!;
      await hub.state.mutate(source, (revision) {
        revision.goal = 'remembered goal';
      });

      final forked = await hub.forkChat(chatId, title: 'Copy of test');

      expect(forked.id, isNot(chatId));
      expect(forked.title, 'Copy of test');
      final copied = await hub.chats.messages(forked.id);
      expect(
        [for (final message in copied) message.text],
        ['original question', 'original answer'],
      );
      expect((await hub.state.current(forked)).goal, 'remembered goal');
      final copiedRuns = await hub.chats.toolRunsForChat(forked.id);
      expect(copiedRuns, hasLength(1));
      expect(copiedRuns.single.messageId, copied[1].id);

      expect((await hub.chats.messages(chatId)).length, 2);
      final sourceAfter = (await hub.chats.chat(chatId))!;
      expect((await hub.state.current(sourceAfter)).goal, 'remembered goal');
    },
  );

  test('forkChat can stop at a completed answer', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    final messages = [
      ('u1', MessageRole.user, 'first question'),
      ('a1', MessageRole.assistant, 'first answer'),
      ('u2', MessageRole.user, 'second question'),
      ('a2', MessageRole.assistant, 'second answer'),
    ];
    for (var i = 0; i < messages.length; i++) {
      final (id, role, text) = messages[i];
      await hub.chats.insertMessage(
        ChatMessage(
          id: id,
          chatId: chatId,
          seq: i + 1,
          role: role,
          createdAt: now,
          text: text,
        ),
      );
    }

    final forked = await hub.forkChat(
      chatId,
      untilMessageId: 'a1',
      title: 'First branch',
    );
    final copied = await hub.chats.messages(forked.id);

    expect(
      [for (final message in copied) message.text],
      ['first question', 'first answer'],
    );
    expect(copied.map((message) => message.role), [
      MessageRole.user,
      MessageRole.assistant,
    ]);
  });

  test('createSideChat branches from a message without changing the source', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    final messages = [
      ('u1', MessageRole.user, 'first question'),
      ('a1', MessageRole.assistant, 'first answer'),
      ('u2', MessageRole.user, 'second question'),
      ('a2', MessageRole.assistant, 'second answer'),
    ];
    for (var i = 0; i < messages.length; i++) {
      final (id, role, text) = messages[i];
      await hub.chats.insertMessage(
        ChatMessage(
          id: id,
          chatId: chatId,
          seq: i + 1,
          role: role,
          createdAt: now,
          text: text,
        ),
      );
    }
    final source = (await hub.chats.chat(chatId))!;

    final side = await hub.createSideChat(
      chatId,
      messageId: 'a1',
      title: 'Why this file?',
    );

    expect(side.kind, ChatKind.side);
    expect(side.parentChatId, chatId);
    expect(side.rootChatId, chatId);
    expect(side.depth, source.depth + 1);
    expect(side.originMessageId, 'a1');
    expect(side.title, 'Why this file?');
    final copied = await hub.chats.messages(side.id);
    expect(
      [for (final message in copied) message.text],
      ['first question', 'first answer'],
    );
    // Ветка не занимает место в основном списке, но доступна из исходного чата.
    expect([
      for (final chat in await hub.chats.watchChats().first) chat.id,
    ], isNot(contains(side.id)));
    expect(
      [for (final chat in await hub.chats.sideChats(chatId)) chat.id],
      [side.id],
    );
    expect((await hub.chats.messages(chatId)).length, 4);
  });

  test('createSideChat refuses to start from a tool step', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'u1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: now,
        text: 'question',
      ),
    );
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'step',
        chatId: chatId,
        seq: 2,
        role: MessageRole.assistant,
        createdAt: now,
        text: 'checking the file',
        toolCalls: const [
          ToolCallRef(id: 'call1', name: 'read_file', arguments: '{}'),
        ],
      ),
    );

    // Копия до этого шага закончилась бы вызовом без результата: после
    // перезапуска она считалась бы незавершённым ходом и продолжилась бы сама.
    await expectLater(
      hub.createSideChat(chatId, messageId: 'step'),
      throwsA(isA<ArgumentError>()),
    );
    expect(await hub.chats.sideChats(chatId), isEmpty);
  });

  test('forkChat keeps finished tasks and copies pending ones by choice', () async {
    final chatId = await createChat();
    // Секунды без долей: drift хранит время с точностью до секунды.
    final now = DateTime.utc(2026, 11, 20, 12);
    final tasks = ScheduledTaskRepository(db);
    final pending = await tasks.create(
      chatId: chatId,
      prompt: 'remind me',
      dueAt: now.toUtc().add(const Duration(minutes: 10)),
      now: now,
    );
    final finished = await tasks.create(
      chatId: chatId,
      prompt: 'already run',
      dueAt: now.toUtc(),
      now: now,
    );
    await tasks.markDispatched(finished.id);
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'a1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.assistant,
        createdAt: now,
      ),
    );
    // Шаг постановки ссылается на ожидающую задачу по id из своего вывода.
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'r1',
        chatId: chatId,
        messageId: 'a1',
        toolName: ToolNames.scheduleTask,
        argsJson: '{}',
        command: 'schedule in 10m · remind me',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText: 'scheduled task ${pending.id} at 2026-11-20 17:00',
      ),
    );

    // Отказ: ожидающая задача остаётся в исходном чате, её шаг в копию не идёт.
    final discarded = await hub.forkChat(chatId, title: 'discarded');
    final discardedTasks = await tasks.forChat(discarded.id);
    expect(discardedTasks.map((task) => task.status), [
      ScheduledTaskStatus.dispatched,
    ]);
    expect(await hub.chats.toolRunsForChat(discarded.id), isEmpty);

    // Перенос: у копии свои id, время и статус сохраняются, шаг копируется.
    final carried = await hub.forkChat(
      chatId,
      title: 'carried',
      copyPendingTasks: true,
    );
    final carriedTasks = await tasks.forChat(carried.id);
    expect(carriedTasks.map((task) => task.status).toSet(), {
      ScheduledTaskStatus.pending,
      ScheduledTaskStatus.dispatched,
    });
    expect(carriedTasks.every((task) => task.id != pending.id), isTrue);
    expect(
      carriedTasks
          .firstWhere((task) => task.status == ScheduledTaskStatus.pending)
          .dueAt
          .isAtSameMomentAs(pending.dueAt),
      isTrue,
    );
    final carriedRun = (await hub.chats.toolRunsForChat(carried.id)).single;
    final carriedPending = carriedTasks.firstWhere(
      (task) => task.status == ScheduledTaskStatus.pending,
    );
    // Шаг копии ссылается на задачу копии, а не на задачу исходного чата.
    expect(ScheduledTaskRepository.taskIdOfRun(carriedRun), carriedPending.id);
    expect(carriedRun.outputText, isNot(contains(pending.id)));

    // Исходный чат не тронут: обе задачи на месте.
    expect(await tasks.forChat(chatId), hasLength(2));
  });

  test('forkChat drops tasks whose step is below the fork line', () async {
    final chatId = await createChat();
    final now = DateTime.utc(2026, 11, 20, 12);
    final tasks = ScheduledTaskRepository(db);
    for (final (id, seq, role) in [
      ('u1', 1, MessageRole.user),
      ('a1', 2, MessageRole.assistant),
      ('u2', 3, MessageRole.user),
      ('a2', 4, MessageRole.assistant),
    ]) {
      await hub.chats.insertMessage(
        ChatMessage(
          id: id,
          chatId: chatId,
          seq: seq,
          role: role,
          createdAt: now,
          text: role == MessageRole.user ? id : '',
        ),
      );
    }
    final first = await tasks.create(
      chatId: chatId,
      prompt: 'first',
      dueAt: now.add(const Duration(minutes: 10)),
      now: now,
    );
    final second = await tasks.create(
      chatId: chatId,
      prompt: 'second',
      dueAt: now.add(const Duration(minutes: 20)),
      now: now,
    );
    for (final (runId, messageId, task) in [
      ('r1', 'a1', first),
      ('r2', 'a2', second),
    ]) {
      await hub.chats.saveToolRun(
        ToolRun(
          id: runId,
          chatId: chatId,
          messageId: messageId,
          toolName: ToolNames.scheduleTask,
          argsJson: '{}',
          command: 'schedule in 10m · ${task.prompt}',
          status: ToolRunStatus.done,
          startedAt: now,
          finishedAt: now,
          outputText: 'scheduled task ${task.id} at 2026-11-20 17:00',
        ),
      );
    }

    // Счётчик для диалога знает линию форка: ниже неё задачи не переносятся.
    expect(await hub.pendingScheduledTasks(chatId), 2);
    expect(await hub.pendingScheduledTasks(chatId, untilMessageId: 'a1'), 1);

    final forked = await hub.forkChat(
      chatId,
      title: 'branch',
      untilMessageId: 'a1',
      copyPendingTasks: true,
    );

    // Задача ниже линии форка отброшена сознательно.
    final copied = await tasks.forChat(forked.id);
    expect(copied.map((task) => task.prompt), ['first']);
    final copiedRuns = await hub.chats.toolRunsForChat(forked.id);
    expect(copiedRuns, hasLength(1));
    expect(
      ScheduledTaskRepository.taskIdOfRun(copiedRuns.single),
      copied.single.id,
    );
    // Исходный чат сохраняет обе задачи.
    expect(await tasks.forChat(chatId), hasLength(2));
  });

  test(
    'deleting messages deletes the scheduled tasks their steps created',
    () async {
      final chatId = await createChat();
      final now = DateTime.utc(2026, 11, 20, 12);
      final tasks = ScheduledTaskRepository(db);
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'u1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'remind me',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'a1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
        ),
      );
      final task = await tasks.create(
        chatId: chatId,
        prompt: 'remind me',
        dueAt: now.add(const Duration(minutes: 10)),
        now: now,
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'r1',
          chatId: chatId,
          messageId: 'a1',
          toolName: ToolNames.scheduleTask,
          argsJson: '{}',
          command: 'schedule in 10m · remind me',
          status: ToolRunStatus.done,
          startedAt: now,
          finishedAt: now,
          outputText: 'scheduled task ${task.id} at 2026-11-20 17:00',
        ),
      );

      // Правка истории сначала спрашивает: задачи в удаляемых сообщениях
      // исчезнут вместе с ними, и об этом нужно предупредить.
      final deleting = hub.session(chatId).deleteAfter('u1');
      final request = await hub.broker.editFileChangesRequests
          .where((item) => item.chatId == chatId)
          .first;
      expect(request.files, isEmpty);
      expect(request.scheduledTasks, 1);
      hub.broker.resolveEditFileChanges(
        request.id,
        EditFileChangesChoice.continueWithoutRollback,
      );
      await deleting;

      expect(await tasks.byId(task.id), isNull);
      expect(await hub.chats.toolRunsForChat(chatId), isEmpty);
    },
  );

  test('cancelling the task warning keeps messages and tasks', () async {
    final chatId = await createChat();
    final now = DateTime.utc(2026, 11, 20, 12);
    final tasks = ScheduledTaskRepository(db);
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'u1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: now,
        text: 'remind me',
      ),
    );
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'a1',
        chatId: chatId,
        seq: 2,
        role: MessageRole.assistant,
        createdAt: now,
      ),
    );
    final task = await tasks.create(
      chatId: chatId,
      prompt: 'remind me',
      dueAt: now.add(const Duration(minutes: 10)),
      now: now,
    );
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'r1',
        chatId: chatId,
        messageId: 'a1',
        toolName: ToolNames.scheduleTask,
        argsJson: '{}',
        command: 'schedule in 10m · remind me',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText: 'scheduled task ${task.id} at 2026-11-20 17:00',
      ),
    );

    // Правка сообщения пользователя тоже задевает задачи ниже него.
    final editing = hub.session(chatId).editUserMessage('u1', 'changed');
    final request = await hub.broker.editFileChangesRequests
        .where((item) => item.chatId == chatId)
        .first;
    expect(request.scheduledTasks, 1);
    hub.broker.resolveEditFileChanges(request.id, EditFileChangesChoice.cancel);

    expect(await editing, isFalse);
    expect(await tasks.byId(task.id), isNotNull);
    expect(await hub.chats.messages(chatId), hasLength(2));
    expect(await hub.chats.toolRunsForChat(chatId), hasLength(1));
  });

  test(
    'a task without a step is removed only if it was created after the anchor',
    () async {
      final chatId = await createChat();
      final anchorAt = DateTime.utc(2026, 11, 20, 12);
      final tasks = ScheduledTaskRepository(db);
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'u1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: anchorAt,
          text: 'anchor',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'a1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: anchorAt.add(const Duration(minutes: 1)),
        ),
      );
      // Строки без шага — записи, созданные до появления шагов в журнале.
      final before = await tasks.create(
        chatId: chatId,
        prompt: 'before',
        dueAt: anchorAt.add(const Duration(minutes: 10)),
        now: anchorAt.subtract(const Duration(minutes: 5)),
      );
      final after = await tasks.create(
        chatId: chatId,
        prompt: 'after',
        dueAt: anchorAt.add(const Duration(minutes: 20)),
        now: anchorAt.add(const Duration(minutes: 2)),
      );

      // Счётчик и форк пользуются одной линией; несуществующая линия не
      // обещает переноса.
      expect(await hub.pendingScheduledTasks(chatId), 2);
      expect(await hub.pendingScheduledTasks(chatId, untilMessageId: 'a1'), 1);
      expect(
        await hub.pendingScheduledTasks(chatId, untilMessageId: 'missing'),
        0,
      );

      // Полный форк переносит обе строки без шага.
      final full = await hub.forkChat(
        chatId,
        title: 'full',
        copyPendingTasks: true,
      );
      expect(
        (await tasks.forChat(full.id)).map((task) => task.prompt).toSet(),
        {'before', 'after'},
      );
      // Копия сохраняет время создания, поэтому частичный форк копии оставляет
      // только задачу не позже линии.
      final copiedAssistant = (await hub.chats.messages(full.id))
          .lastWhere((message) => message.role == MessageRole.assistant);
      final partial = await hub.forkChat(
        full.id,
        title: 'partial',
        untilMessageId: copiedAssistant.id,
        copyPendingTasks: true,
      );
      expect(
        [for (final task in await tasks.forChat(partial.id)) task.prompt],
        ['before'],
      );

      final deleting = hub.session(chatId).deleteAfter('u1');
      final request = await hub.broker.editFileChangesRequests
          .where((item) => item.chatId == chatId)
          .first;
      expect(request.files, isEmpty);
      expect(request.scheduledTasks, 1);
      hub.broker.resolveEditFileChanges(
        request.id,
        EditFileChangesChoice.continueWithoutRollback,
      );
      await deleting;

      expect(await tasks.byId(before.id), isNotNull);
      expect(await tasks.byId(after.id), isNull);
    },
  );

  test('fork from an answer copies tasks only when the choice says so', () async {
    final chatId = await createChat();
    final now = DateTime.utc(2026, 11, 20, 12);
    final tasks = ScheduledTaskRepository(db);
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'u1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: now,
        text: 'remind me',
      ),
    );
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'a1',
        chatId: chatId,
        seq: 2,
        role: MessageRole.assistant,
        createdAt: now,
        text: 'ok',
      ),
    );
    final task = await tasks.create(
      chatId: chatId,
      prompt: 'remind me',
      dueAt: now.add(const Duration(minutes: 10)),
      now: now,
    );
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'r1',
        chatId: chatId,
        messageId: 'a1',
        toolName: ToolNames.scheduleTask,
        argsJson: '{}',
        command: 'schedule in 10m · remind me',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText: 'scheduled task ${task.id} at 2026-11-20 17:00',
      ),
    );

    // Второй путь форка — из ответа в ленте — должен спрашивать про задачи так
    // же, как список чатов; здесь проверяется передача выбора в хаб.
    Future<String> forkFromAnswer({
      required String title,
      required bool copyPendingTasks,
    }) async {
      final created = Completer<String>();
      final bloc = ChatBloc(
        LocalChatApi(hub),
        LiveOutputBus(),
        drafts,
        onChatCreated: created.complete,
      );
      addTearDown(bloc.close);
      bloc.add(ChatOpened(chatId));
      await bloc.stream.firstWhere((s) => !s.loading && s.chat != null);
      bloc.add(
        ChatForkRequested(
          'a1',
          title: title,
          copyPendingTasks: copyPendingTasks,
        ),
      );
      return created.future;
    }

    final withoutTasks = await forkFromAnswer(
      title: 'no tasks',
      copyPendingTasks: false,
    );
    expect(await tasks.forChat(withoutTasks), isEmpty);
    expect(await hub.chats.toolRunsForChat(withoutTasks), isEmpty);

    final withTasks = await forkFromAnswer(
      title: 'with tasks',
      copyPendingTasks: true,
    );
    expect(
      (await tasks.forChat(withTasks)).single.status,
      ScheduledTaskStatus.pending,
    );
  });

  test('list_runs and read_run_output expose stored output by pages', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'seed',
        chatId: chatId,
        messageId: 'assistant',
        toolName: ToolNames.runCommand,
        argsJson: '{}',
        command: 'printf abcdef',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText: 'abcdefghij',
      ),
    );
    llm.script
      ..add([
        LlmCompleted(toolCalls: [_call('list', ToolNames.listRuns, '{}')]),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'read',
              ToolNames.readRunOutput,
              jsonEncode({'run_id': 'seed', 'mode': 'chunk', 'limit': 5}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'inspect runs');

    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(tools.first.text, contains('seed | done'));
    expect(tools[1].text, contains('total: 10 chars'));
    expect(tools[1].text, contains('offset=5'));
    expect(tools[1].text, contains('abcde'));
  });

  test('read_run_output defaults to the tail and greps with context', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'log',
        chatId: chatId,
        messageId: 'assistant',
        toolName: ToolNames.runCommand,
        argsJson: '{}',
        command: 'deploy',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText:
            'one\ntwo\nERROR: boom\n  at foo\nthree\nfour\nfive\n'
            'ERROR: again\nsix\n',
        outputTruncated: true,
      ),
    );
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'tail',
              ToolNames.readRunOutput,
              jsonEncode({'run_id': 'log', 'limit': 12}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'grep',
              ToolNames.readRunOutput,
              jsonEncode({
                'run_id': 'log',
                'mode': 'grep',
                'pattern': 'ERROR',
                'context': 1,
                'max_matches': 1,
              }),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'inspect the log');

    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(tools.first.text, contains('retention: tail only'));
    expect(tools.first.text, contains('start_offset: 50'));
    expect(tools.first.text, contains('again\nsix\n'));
    expect(tools.first.text, contains('mode=chunk offset=38'));

    expect(tools[1].text, contains('matches: 2'));
    expect(tools[1].text, contains('[line 3, offset 8] ERROR: boom'));
    expect(tools[1].text, contains('[line 2] two'));
    expect(tools[1].text, contains('[line 4]   at foo'));
    expect(tools[1].text, contains('match_offset=1'));
  });

  test('read_run_output and stop_run refuse runs from another chat', () async {
    final chatId = await createChat();
    await createChatWithId('chat-2');
    final now = DateTime.now();
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'foreign',
        chatId: 'chat-2',
        messageId: 'assistant-2',
        toolName: ToolNames.runCommand,
        argsJson: '{}',
        command: 'deploy',
        status: ToolRunStatus.done,
        startedAt: now,
        finishedAt: now,
        outputText: 'foreign secret output',
      ),
    );
    llm.script
      ..add([
        LlmCompleted(toolCalls: [_call('list', ToolNames.listRuns, '{}')]),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'read',
              ToolNames.readRunOutput,
              jsonEncode({'run_id': 'foreign'}),
            ),
          ],
        ),
      ])
      ..add([
        LlmCompleted(
          toolCalls: [
            _call('stop', ToolNames.stopRun, jsonEncode({'run_id': 'foreign'})),
          ],
        ),
      ])
      ..add([const LlmTextDelta('done'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'try a foreign run');

    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(tools, hasLength(3));
    expect(tools.first.text, 'no tool runs in this chat');
    expect(tools[1].text, contains('run not found in this chat'));
    expect(tools[1].text, isNot(contains('foreign secret output')));
    expect(tools[2].text, contains('run not found in this chat'));
  });

  Future<void> seedWaiting({
    required String chatId,
    required ToolRunStatus status,
    required String toolName,
    required String args,
    required String callId,
    String? command,
    String? pendingCard,
    String? eventText,
  }) async {
    final now = DateTime.now();
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'user-1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: now,
        text: 'do it',
      ),
    );
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'assistant-1',
        chatId: chatId,
        seq: 2,
        role: MessageRole.assistant,
        createdAt: now,
        toolCalls: [ToolCallRef(id: callId, name: toolName, arguments: args)],
      ),
    );
    if (eventText != null) {
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'event-1',
          chatId: chatId,
          seq: 3,
          role: MessageRole.event,
          createdAt: now,
          text: eventText,
        ),
      );
    }
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'run-1',
        chatId: chatId,
        messageId: 'assistant-1',
        toolName: toolName,
        argsJson: args,
        command: command,
        status: status,
        startedAt: now,
        toolCallId: callId,
        pendingCard: pendingCard,
      ),
    );
  }

  test(
    'an unanswered question is shown again when the chat is opened',
    () async {
      final chatId = await createChat();
      const args = '{"question":"Which color?"}';
      await seedWaiting(
        chatId: chatId,
        status: ToolRunStatus.waitingUser,
        toolName: 'ask_user',
        args: args,
        callId: 'call-1',
        eventText: 'a command was interrupted',
      );
      final session = hub.session(chatId);

      await session.restoreUnanswered();
      expect(session.turnSnapshot.recovery?.isInterrupted, isTrue);
      expect(broker.pendingQuestions(chatId), isEmpty);

      await session.continueAfterStepLimit();
      await waitUntil(() => broker.pendingQuestions(chatId).isNotEmpty);
      final question = broker.pendingQuestions(chatId).single;
      expect(question.text, 'Which color?');
      expect(session.isRunning, isTrue);

      llm.script.add([const LlmTextDelta('thanks'), const LlmCompleted()]);
      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      broker.answer(question.id, 'blue');
      await finished;

      expect(broker.pendingQuestions(chatId), hasLength(0));
      final runs = await hub.chats.toolRunsForChat(chatId);
      expect(runs.single.status, ToolRunStatus.done);
      final tool = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.tool);
      expect(tool.text, 'User answered: blue');
      expect(tool.toolCallId, 'call-1');
      final sent = llm.requests.single.messages;
      final assistant = sent.indexWhere(
        (m) => m.role == LlmRole.assistant && m.toolCalls.isNotEmpty,
      );
      expect(sent[assistant + 1].role, LlmRole.tool);
      expect(sent[assistant + 1].content, contains('blue'));
      expect(
        sent.indexWhere((m) => m.content.contains('a command was interrupted')),
        greaterThan(assistant + 1),
      );

      await session.restoreUnanswered();
      expect(await hub.chats.waitingRuns(chatId), isEmpty);
      expect(session.isRunning, isFalse);
    },
  );

  test(
    'stopping a restored question records the answer and does not ask again',
    () async {
      final chatId = await createChat();
      await seedWaiting(
        chatId: chatId,
        status: ToolRunStatus.waitingUser,
        toolName: 'ask_user',
        args: '{"question":"Still there?"}',
        callId: 'call-1',
      );
      final session = hub.session(chatId);
      await session.restoreUnanswered();
      expect(broker.pendingQuestions(chatId), isEmpty);
      await session.continueAfterStepLimit();
      await waitUntil(() => broker.pendingQuestions(chatId).isNotEmpty);
      expect(broker.pendingQuestions(chatId), hasLength(1));

      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      await session.stop();
      await finished;

      expect(broker.pendingQuestions(chatId), hasLength(0));
      expect(llm.requests, isEmpty);
      final runs = await hub.chats.toolRunsForChat(chatId);
      expect(runs.single.status, ToolRunStatus.done);
      final tool = (await hub.chats.messages(chatId))
          .firstWhere((m) => m.role == MessageRole.tool);
      expect(tool.text, contains('did not answer'));

      await session.restoreUnanswered();
      expect(await hub.chats.waitingRuns(chatId), isEmpty);
    },
  );

  test('a restored approval card runs only after the user allows it', () async {
    final chatId = await createChat();
    const args = '{"command":"printf approved"}';
    await seedWaiting(
      chatId: chatId,
      status: ToolRunStatus.waitingApproval,
      toolName: 'run_command',
      args: args,
      callId: 'call-1',
      command: 'printf approved',
      pendingCard: const PendingCard(
        summary: 'printf approved',
        reason: 'needs approval',
      ).encode(),
    );
    final session = hub.session(chatId);
    await session.restoreUnanswered();
    expect(broker.pendingApprovals(chatId), isEmpty);
    await session.continueAfterStepLimit();
    await waitUntil(() => broker.pendingApprovals(chatId).isNotEmpty);
    final request = broker.pendingApprovals(chatId).single;
    expect(request.summary, 'printf approved');
    expect(request.reason, 'needs approval');
    // Карточка без сохранённого уровня: команда считается опасной по имени
    // инструмента, поэтому с несопряжённого устройства её не подтвердить.
    expect(request.risk, ApprovalRisk.destructive);

    llm.script.add([const LlmTextDelta('ran'), const LlmCompleted()]);
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    broker.resolveApproval(request.id, const ApprovalDecision.allowOnce());
    await finished;

    expect(broker.pendingApprovals(chatId), hasLength(0));
    final runs = await hub.chats.toolRunsForChat(chatId);
    expect(runs, hasLength(1));
    expect(runs.single.status, ToolRunStatus.done);
    expect(runs.single.outputText, contains('approved'));
    expect(runs.single.pendingCard, isNull);
  });

  test('approval cards carry the risk the server uses', () async {
    final chatId = await createChat(mode: PolicyMode.ask);
    final deletable = File('${tmp.path}/keep.txt')..writeAsStringSync('keep');
    final movable = File('${tmp.path}/move.txt')..writeAsStringSync('move');
    final risks = <(String, ApprovalRisk)>[];
    final approvals = broker.approvalRequests.listen((request) {
      risks.add((request.toolName, request.risk));
      // Отказ: файлы должны остаться, а ход — продолжиться следующим вызовом.
      broker.resolveApproval(request.id, const ApprovalDecision.deny());
    });
    addTearDown(approvals.cancel);
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call(
              'd1',
              ToolNames.deleteFile,
              jsonEncode({'path': deletable.path}),
            ),
            _call(
              'm1',
              ToolNames.movePath,
              jsonEncode({'from': movable.path, 'to': '${movable.path}.moved'}),
            ),
            _call(
              'w1',
              ToolNames.writeFile,
              jsonEncode({'path': '${tmp.path}/new.txt', 'content': 'new'}),
            ),
          ],
        ),
      ])
      ..add([const LlmTextDelta('stopped'), const LlmCompleted()]);

    await runTurn(hub.session(chatId), 'touch files');

    // Уровень назначает агент: сервер по нему решает, хватает ли прав
    // устройству. Запись обратима, удаление и перенос — нет.
    expect(risks, [
      (ToolNames.deleteFile, ApprovalRisk.destructive),
      (ToolNames.movePath, ApprovalRisk.destructive),
      (ToolNames.writeFile, ApprovalRisk.write),
    ]);
    expect(deletable.existsSync(), isTrue);
    expect(movable.existsSync(), isTrue);
    expect(File('${tmp.path}/new.txt').existsSync(), isFalse);
  });

  test('denying a restored approval is a final answer', () async {
    final chatId = await createChat();
    const args = '{"command":"printf should-not-run"}';
    await seedWaiting(
      chatId: chatId,
      status: ToolRunStatus.waitingApproval,
      toolName: 'run_command',
      args: args,
      callId: 'call-1',
      command: 'printf should-not-run',
      pendingCard: const PendingCard(
        summary: 'printf should-not-run',
        reason: 'needs approval',
      ).encode(),
    );
    final session = hub.session(chatId);
    await session.restoreUnanswered();
    expect(broker.pendingApprovals(chatId), isEmpty);
    await session.continueAfterStepLimit();
    await waitUntil(() => broker.pendingApprovals(chatId).isNotEmpty);
    final request = broker.pendingApprovals(chatId).single;

    llm.script.add([const LlmTextDelta('stopped'), const LlmCompleted()]);
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    broker.resolveApproval(request.id, const ApprovalDecision.deny());
    await finished;

    expect(broker.pendingApprovals(chatId), hasLength(0));
    final tool = (await hub.chats.messages(chatId))
        .firstWhere((m) => m.role == MessageRole.tool);
    expect(tool.text, contains('rejected'));
    final runs = await hub.chats.toolRunsForChat(chatId);
    expect(runs.single.status, ToolRunStatus.denied);
    expect(runs.single.outputText, isNull);

    await session.restoreUnanswered();
    expect(await hub.chats.waitingRuns(chatId), isEmpty);
    expect(session.isRunning, isFalse);
  });

  test('several questions in one step are asked together', () async {
    final chatId = await createChat();
    llm.script
      ..add([
        LlmCompleted(
          toolCalls: [
            _call('c1', 'ask_user', '{"question":"first?"}'),
            _call('c2', 'ask_user', '{"question":"second?"}'),
            _call('c3', 'ask_user', '{"question":"third?"}'),
          ],
        ),
      ])
      ..add([const LlmTextDelta('all three'), const LlmCompleted()]);
    final session = hub.session(chatId);
    final seen = <UserQuestion>[];
    final questions = broker.questions.listen(seen.add);
    addTearDown(questions.cancel);
    final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
    await session.submit('ask three');
    await waitUntil(() => seen.length == 3);

    expect(seen.map((question) => question.text).toSet(), {
      'first?',
      'second?',
      'third?',
    });
    expect(broker.pendingQuestions(chatId), hasLength(3));

    // Ответы приходят не в порядке вызовов: в ленту результаты всё равно ложатся по нему.
    String idOf(String text) =>
        seen.firstWhere((question) => question.text == text).id;
    broker
      ..answer(idOf('third?'), 'three')
      ..answer(idOf('second?'), 'two')
      ..answer(idOf('first?'), 'one');
    await finished;

    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(
      [for (final message in tools) message.toolCallId],
      ['c1', 'c2', 'c3'],
    );
    expect(tools.map((message) => message.text), [
      'User answered: one',
      'User answered: two',
      'User answered: three',
    ]);
  });

  test(
    'restart on the second question also asks the third without waiting',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      const firstArgs = '{"question":"first?"}';
      const secondArgs = '{"question":"second?"}';
      const thirdArgs = '{"question":"third?"}';
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'user-1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'ask three',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'assistant-1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: [
            const ToolCallRef(id: 'c1', name: 'ask_user', arguments: firstArgs),
            const ToolCallRef(
              id: 'c2',
              name: 'ask_user',
              arguments: secondArgs,
            ),
            const ToolCallRef(id: 'c3', name: 'ask_user', arguments: thirdArgs),
          ],
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'tool-1',
          chatId: chatId,
          seq: 3,
          role: MessageRole.tool,
          createdAt: now,
          text: 'User answered: one',
          toolCallId: 'c1',
        ),
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'run-1',
          chatId: chatId,
          messageId: 'assistant-1',
          toolName: 'ask_user',
          argsJson: firstArgs,
          status: ToolRunStatus.done,
          startedAt: now,
          finishedAt: now,
          toolCallId: 'c1',
          resultPreview: 'User answered: one',
        ),
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'run-2',
          chatId: chatId,
          messageId: 'assistant-1',
          toolName: 'ask_user',
          argsJson: secondArgs,
          status: ToolRunStatus.waitingUser,
          startedAt: now.add(const Duration(seconds: 1)),
          toolCallId: 'c2',
        ),
      );

      final seen = <String>[];
      final questions = broker.questions.listen(
        (question) => seen.add(question.text),
      );
      addTearDown(questions.cancel);
      final session = hub.session(chatId);
      await session.restoreUnanswered();
      await session.continueAfterStepLimit();
      await waitUntil(() => seen.contains('third?'));
      expect(broker.pendingQuestions(chatId).map((q) => q.text).toSet(), {
        'second?',
        'third?',
      });
      final waiting = await hub.chats.waitingRuns(chatId);
      expect(waiting.map((run) => run.toolCallId).toSet(), {'c2', 'c3'});

      llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);
      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      final pending = broker.pendingQuestions(chatId);
      broker
        ..answer(
          pending.firstWhere((question) => question.text == 'third?').id,
          'three',
        )
        ..answer(
          pending.firstWhere((question) => question.text == 'second?').id,
          'two',
        );
      await finished;

      final tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      expect(
        [for (final message in tools) message.toolCallId],
        ['c1', 'c2', 'c3'],
      );
      expect(tools.map((message) => message.text), [
        'User answered: one',
        'User answered: two',
        'User answered: three',
      ]);
      expect(await hub.chats.waitingRuns(chatId), isEmpty);
      final sent = llm.requests.single.messages;
      final assistant = sent.indexWhere(
        (m) => m.role == LlmRole.assistant && m.toolCalls.length == 3,
      );
      expect(
        [for (var i = 1; i <= 3; i++) sent[assistant + i].toolCallId],
        ['c1', 'c2', 'c3'],
      );
    },
  );

  test('after restart independent work continues and the card appears only when the chat opens', () async {
    final chatId = await createVirtualChat();
    final chat = (await hub.chats.chat(chatId))!;
    await hub.chats.saveChat(
      chat.copyWith(
        policyMode: PolicyMode.ask,
        // Файлы теста лежат в домашней папке виртуального Host: без явного
        // workspace чтение вне проекта теперь спрашивает подтверждение.
        workspace: '/home/agent',
      ),
    );
    final now = DateTime.now();
    await hub.chats.saveChat(
      Chat(
        id: 'idle',
        hostId: 'local',
        title: 'idle',
        createdAt: now,
        updatedAt: now,
      ),
    );
    final host = (await hub.hosts.byId('sandbox'))!;
    final seeded = await captureOp(
      hub.runtimes.forHost(host),
      const WriteFileOp(
        '/home/agent/other.txt',
        backupPath: '/home/agent/other.txt.pw-bak-seed',
      ),
      stdin: Uint8List.fromList(utf8.encode('present\n')),
    );
    expect(seeded.ok, isTrue);
    const otherArgs = '{"path":"/home/agent/other.txt"}';
    const commandArgs = '{"command":"ls"}';
    const writeArgs =
        '{"path":"/home/agent/note.txt","content":"hello from write"}';
    const noteArgs = '{"path":"/home/agent/note.txt"}';
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'm',
        chatId: chatId,
        seq: 1,
        role: MessageRole.assistant,
        createdAt: now,
        toolCalls: const [
          ToolCallRef(id: 'other', name: 'read_file', arguments: otherArgs),
          ToolCallRef(id: 'cmd', name: 'run_command', arguments: commandArgs),
          ToolCallRef(id: 'write', name: 'write_file', arguments: writeArgs),
          ToolCallRef(id: 'note', name: 'read_file', arguments: noteArgs),
        ],
      ),
    );
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'run-cmd',
        chatId: chatId,
        messageId: 'm',
        toolName: 'run_command',
        argsJson: commandArgs,
        command: 'ls',
        status: ToolRunStatus.running,
        startedAt: now,
        toolCallId: 'cmd',
      ),
    );
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'run-write',
        chatId: chatId,
        messageId: 'm',
        toolName: 'write_file',
        argsJson: writeArgs,
        command: 'write /home/agent/note.txt',
        status: ToolRunStatus.waitingApproval,
        startedAt: now,
        toolCallId: 'write',
        pendingCard: const PendingCard(
          summary: 'write /home/agent/note.txt',
          reason: 'write operation',
        ).encode(),
      ),
    );

    final recovered = await StartupRecovery(
      hub.chats,
      hub.logs,
      hub.settings,
    ).run(closedText: 'closed');
    expect(recovered, 1);

    await hub.resumeAfterRestart();

    // Старт не запускает работу сам: ход предложен, но модель и инструменты
    // ждут явного продолжения.
    expect(broker.pendingApprovals(chatId), isEmpty);
    expect(broker.pendingQuestions(chatId), isEmpty);
    expect(hub.runningChatIds, isEmpty);
    expect(llm.requests, isEmpty);
    final restoredSession = hub.session(chatId);
    expect(restoredSession.turnSnapshot.recovery?.isInterrupted, isTrue);

    await restoredSession.continueAfterStepLimit();
    await waitUntil(() => broker.pendingApprovals(chatId).isNotEmpty);
    expect(broker.pendingApprovals(chatId).map((card) => card.id), [
      'run-write',
    ]);

    final early = await waitForToolIds(chatId, ['other', 'cmd']);
    expect(early.first.text, contains('present'));
    expect(early[1].text, contains('interrupted'));
    final runs = await hub.chats.toolRunsForChat(chatId);
    expect(runs.where((run) => run.toolName == 'run_command'), hasLength(1));
    expect(
      runs.singleWhere((run) => run.id == 'run-cmd').status,
      ToolRunStatus.interrupted,
    );
    expect(
      runs.singleWhere((run) => run.id == 'run-write').status,
      ToolRunStatus.waitingApproval,
    );
    expect(runs.where((run) => run.toolCallId == 'note'), isEmpty);
    expect(
      runs.singleWhere((run) => run.toolCallId == 'other').status,
      ToolRunStatus.done,
    );

    expect(
      (await hub.chats.toolRunsForChat(chatId))
          .where((run) => run.toolCallId == 'note'),
      isEmpty,
    );

    llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);
    final finished = hub
        .session(chatId)
        .events
        .firstWhere((event) => event is AgentTurnFinished);
    broker.resolveApproval('run-write', const ApprovalDecision.allowOnce());
    final event = await finished;

    expect((event as AgentTurnFinished).end, TurnEnd.completed);
    final tools = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.tool) message,
    ];
    expect(
      [for (final message in tools) message.toolCallId],
      ['other', 'cmd', 'write', 'note'],
    );
    expect(tools.last.text, contains('hello from write'));
    expect(
      (await hub.chats.toolRunsForChat(chatId))
          .singleWhere((run) => run.id == 'run-write')
          .status,
      ToolRunStatus.done,
    );
    expect(await hub.chats.waitingRuns(chatId), isEmpty);
    expect(llm.requests, hasLength(1));
    expect(hub.runningChatIds, hasLength(0));
  });

  test('a card alone is not resumed until the chat opens', () async {
    final chatId = await createChat(mode: PolicyMode.ask);
    final now = DateTime.now();
    const askArgs = '{"question":"color?"}';
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'm',
        chatId: chatId,
        seq: 1,
        role: MessageRole.assistant,
        createdAt: now,
        toolCalls: const [
          ToolCallRef(id: 'ask', name: 'ask_user', arguments: askArgs),
        ],
      ),
    );
    await hub.chats.saveToolRun(
      ToolRun(
        id: 'run-ask',
        chatId: chatId,
        messageId: 'm',
        toolName: 'ask_user',
        argsJson: askArgs,
        status: ToolRunStatus.waitingUser,
        startedAt: now,
        toolCallId: 'ask',
      ),
    );

    await hub.resumeAfterRestart();

    expect(broker.pendingQuestions(chatId), isEmpty);
    expect(hub.runningChatIds, isEmpty);
    expect(llm.requests, isEmpty);

    final session = hub.session(chatId);
    await session.restoreUnanswered();
    expect(broker.pendingQuestions(chatId), hasLength(0));
    expect(session.turnSnapshot.recovery?.isInterrupted, isTrue);
    await session.continueAfterStepLimit();
    await waitUntil(() => broker.pendingQuestions(chatId).isNotEmpty);
    expect(broker.pendingQuestions(chatId).map((question) => question.id), [
      'run-ask',
    ]);

    final finished = session.events.firstWhere(
      (event) => event is AgentTurnFinished,
    );
    await session.stop();
    final event = await finished;
    expect((event as AgentTurnFinished).end, TurnEnd.stopped);
    expect(
      (await hub.chats.toolRunsForChat(chatId))
          .singleWhere((run) => run.id == 'run-ask')
          .status,
      ToolRunStatus.done,
    );
  });

  test(
    'durable turn reuses completed results and does not repeat a started write',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'user-1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'do two things',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'assistant-1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: const [
            ToolCallRef(
              id: 'done',
              name: 'read_file',
              arguments: '{"path":"/srv/done.txt"}',
            ),
            ToolCallRef(
              id: 'maybe-ran',
              name: 'write_file',
              arguments: '{"path":"/srv/maybe.txt","content":"x"}',
            ),
          ],
        ),
      );
      await hub.chats.saveTurnCheckpoint(
        TurnCheckpoint(
          chatId: chatId,
          turnId: 'user-1',
          status: TurnCheckpointStatus.running,
          step: 1,
          currentToolName: 'write_file',
          queue: const [
            QueuedPrompt.user(
              'queued after restart',
              id: 'q1',
              clientMessageId: 'client-q1',
              kind: QueuedPromptKind.queue,
            ),
          ],
          startedAt: now,
          updatedAt: now,
        ),
      );
      await hub.chats.saveToolIntent(
        TurnToolIntent(
          chatId: chatId,
          turnId: 'user-1',
          callId: 'done',
          toolName: 'read_file',
          status: TurnToolIntentStatus.done,
          destructive: false,
          resultText: 'saved read output',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await hub.chats.saveToolIntent(
        TurnToolIntent(
          chatId: chatId,
          turnId: 'user-1',
          callId: 'maybe-ran',
          toolName: 'write_file',
          status: TurnToolIntentStatus.running,
          destructive: true,
          createdAt: now,
          updatedAt: now,
        ),
      );

      await hub.resumeAfterRestart();

      // Старт только предлагает продолжение: модель не вызывается, очередь
      // видна, а прерванный ход попал во входящие.
      expect(hub.runningChatIds, isEmpty);
      expect(llm.requests, isEmpty);
      final session = hub.session(chatId);
      final recovery = session.turnSnapshot.recovery;
      expect(recovery?.isInterrupted, isTrue);
      expect(recovery?.queueLength, 1);
      expect(
        hub.attentionSnapshot.items
            .singleWhere((item) => item.chatId == chatId)
            .reasons,
        contains(ChatAttentionReason.interrupted),
      );
      expect(
        (await hub.chats.turnCheckpoint(chatId))?.status,
        TurnCheckpointStatus.interrupted,
      );

      llm.script.add([const LlmTextDelta('finished'), const LlmCompleted()]);
      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await session.continueAfterStepLimit();
      await finished;

      final messages = await hub.chats.messages(chatId);
      final tools = {
        for (final message in messages)
          if (message.role == MessageRole.tool)
            message.toolCallId: message.text,
      };
      expect(tools['done'], 'saved read output');
      expect(tools['maybe-ran'], contains('not executed again after restart'));
      expect(
        [
          for (final message in messages)
            if (message.role == MessageRole.user) message.text,
        ],
        ['do two things', 'queued after restart'],
      );
      // Завершённый результат не выполнялся заново: модель получила его из
      // журнала намерений, а не из нового чтения файла.
      final sent = llm.requests.single.messages;
      expect(
        sent.any((message) => message.content.contains('saved read output')),
        isTrue,
      );
      expect(
        sent.any(
          (message) =>
              message.content.contains('not executed again after restart'),
        ),
        isTrue,
      );
      expect(await hub.chats.turnCheckpoint(chatId), isNull);
    },
  );

  test(
    'dismissing a recovered turn closes calls and clears the inbox',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'user-1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'start',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'assistant-1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: const [
            ToolCallRef(
              id: 'cmd',
              name: 'run_command',
              arguments: '{"command":"printf x"}',
            ),
          ],
        ),
      );
      await hub.chats.saveTurnCheckpoint(
        TurnCheckpoint(
          chatId: chatId,
          turnId: 'user-1',
          status: TurnCheckpointStatus.running,
          startedAt: now,
          updatedAt: now,
        ),
      );
      await hub.resumeAfterRestart();
      final session = hub.session(chatId);
      expect(session.turnSnapshot.recovery?.isInterrupted, isTrue);

      await session.dismissRecovery();

      expect(session.turnSnapshot.recovery, isNull);
      expect(await hub.chats.turnCheckpoint(chatId), isNull);
      await waitUntil(
        () => hub.attentionSnapshot.items
            .where((item) => item.chatId == chatId)
            .every(
              (item) => !item.reasons.contains(ChatAttentionReason.interrupted),
            ),
      );
      expect(llm.requests, isEmpty);
      final tool = (await hub.chats.messages(chatId))
          .singleWhere((message) => message.role == MessageRole.tool);
      expect(tool.text, contains('dismissed'));
    },
  );

  test(
    'recovered finish does not duplicate an already written result',
    () async {
      final chatId = await createChat();
      final now = DateTime.now();
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'user-1',
          chatId: chatId,
          seq: 1,
          role: MessageRole.user,
          createdAt: now,
          text: 'do two things',
        ),
      );
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'assistant-1',
          chatId: chatId,
          seq: 2,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: const [
            ToolCallRef(
              id: 'read',
              name: ToolNames.readFile,
              arguments: '{"path":"/srv/a.txt"}',
            ),
            ToolCallRef(
              id: 'finish',
              name: ToolNames.finish,
              arguments: '{"summary":"done"}',
            ),
          ],
        ),
      );
      await hub.chats.saveTurnCheckpoint(
        TurnCheckpoint(
          chatId: chatId,
          turnId: 'user-1',
          status: TurnCheckpointStatus.running,
          step: 1,
          startedAt: now,
          updatedAt: now,
        ),
      );
      await hub.chats.saveToolIntent(
        TurnToolIntent(
          chatId: chatId,
          turnId: 'user-1',
          callId: 'read',
          toolName: ToolNames.readFile,
          status: TurnToolIntentStatus.done,
          destructive: false,
          resultText: 'saved read output',
          createdAt: now,
          updatedAt: now,
        ),
      );
      await hub.chats.saveToolIntent(
        TurnToolIntent(
          chatId: chatId,
          turnId: 'user-1',
          callId: 'finish',
          toolName: ToolNames.finish,
          status: TurnToolIntentStatus.done,
          destructive: false,
          resultText: 'done',
          resultFinish: true,
          createdAt: now,
          updatedAt: now,
        ),
      );

      await hub.resumeAfterRestart();
      final session = hub.session(chatId);
      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await session.continueAfterStepLimit();
      await finished;

      final tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      expect(
        tools.where((message) => message.toolCallId == 'read'),
        hasLength(1),
      );
      expect(
        tools.where((message) => message.toolCallId == 'finish'),
        hasLength(1),
      );
      expect(await hub.chats.turnCheckpoint(chatId), isNull);
    },
  );

  test('restored queue does not insert the same message twice', () async {
    final chatId = await createChat();
    final now = DateTime.now();
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'user-1',
        chatId: chatId,
        seq: 1,
        role: MessageRole.user,
        createdAt: now,
        text: 'start',
      ),
    );
    // Сообщение из очереди уже успело записаться до падения.
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'user-2',
        chatId: chatId,
        seq: 2,
        role: MessageRole.user,
        createdAt: now,
        text: 'queued once',
        clientMessageId: 'client-q1',
      ),
    );
    await hub.chats.saveTurnCheckpoint(
      TurnCheckpoint(
        chatId: chatId,
        turnId: 'user-1',
        status: TurnCheckpointStatus.interrupted,
        queue: const [
          QueuedPrompt.user(
            'queued once',
            id: 'q1',
            clientMessageId: 'client-q1',
            kind: QueuedPromptKind.queue,
          ),
        ],
        interruptedAt: now,
        interruption: 'test',
        startedAt: now,
        updatedAt: now,
      ),
    );

    final session = hub.session(chatId);
    await session.restoreUnanswered();
    llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
    final finished = session.events.firstWhere(
      (event) => event is AgentTurnFinished,
    );
    await session.continueAfterStepLimit();
    await finished;

    final users = [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.user &&
            message.clientMessageId == 'client-q1')
          message,
    ];
    expect(users, hasLength(1));
  });

  test(
    'stop before the chat opens closes a parked card without showing it',
    () async {
      final chatId = await createVirtualChat();
      final now = DateTime.now();
      final host = (await hub.hosts.byId('sandbox'))!;
      final seeded = await captureOp(
        hub.runtimes.forHost(host),
        const WriteFileOp(
          '/home/agent/other.txt',
          backupPath: '/home/agent/other.txt.pw-bak-seed',
        ),
        stdin: Uint8List.fromList(utf8.encode('present\n')),
      );
      expect(seeded.ok, isTrue);
      const otherArgs = '{"path":"/home/agent/other.txt"}';
      const askArgs = '{"question":"color?"}';
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm',
          chatId: chatId,
          seq: 1,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: const [
            ToolCallRef(id: 'other', name: 'read_file', arguments: otherArgs),
            ToolCallRef(id: 'ask', name: 'ask_user', arguments: askArgs),
          ],
        ),
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'run-ask',
          chatId: chatId,
          messageId: 'm',
          toolName: 'ask_user',
          argsJson: askArgs,
          status: ToolRunStatus.waitingUser,
          startedAt: now,
          toolCallId: 'ask',
        ),
      );

      await StartupRecovery(
        hub.chats,
        hub.logs,
        hub.settings,
      ).run(closedText: 'closed');
      await hub.resumeAfterRestart();
      expect(hub.runningChatIds, isEmpty);
      expect(broker.pendingQuestions(chatId), isEmpty);

      final session = hub.session(chatId);
      await session.continueAfterStepLimit();
      await waitForToolIds(chatId, ['other']);
      await waitUntil(() => broker.pendingQuestions(chatId).isNotEmpty);
      expect(broker.pendingQuestions(chatId), hasLength(1));

      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await session.stop();
      final event = await finished;

      expect((event as AgentTurnFinished).end, TurnEnd.stopped);
      final ask = (await hub.chats.toolRunsForChat(chatId))
          .singleWhere((run) => run.id == 'run-ask');
      expect(ask.status, ToolRunStatus.done);
      final tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      expect(
        [for (final message in tools) message.toolCallId],
        ['other', 'ask'],
      );
      expect(tools.last.text, contains('did not answer'));
      expect(llm.requests, isEmpty);
    },
  );

  test(
    'resumed turn uses the project profile and runs a confirmed action',
    () async {
      final now = DateTime.now();
      const profileId = 'strict';
      await PolicyProfileRepository(db).save(
        PolicyProfile(
          id: profileId,
          name: 'strict',
          profile: const SecurityProfile().withCommand(
            'echo',
            CommandRisk.deny,
          ),
          createdAt: now,
          updatedAt: now,
        ),
      );
      final project = await hub.projects.ensureProject(
        hostId: 'local',
        workspace: '/srv/resume-app',
      );
      await hub.projectStore.save(project.copyWith(policyProfileId: profileId));
      const chatId = 'resume-project';
      await hub.chats.saveChat(
        Chat(
          id: chatId,
          hostId: 'local',
          projectId: project.id,
          workspace: '/srv/resume-app',
          title: 'resume',
          titleSource: ChatTitleSource.user,
          model: 'fake/model',
          policyMode: PolicyMode.yolo,
          createdAt: now,
          updatedAt: now,
        ),
      );
      const echoArgs = '{"command":"echo hi"}';
      const settingsArgs = '{"key":"titleModel","value":"from-resume"}';
      await hub.chats.insertMessage(
        ChatMessage(
          id: 'm',
          chatId: chatId,
          seq: 1,
          role: MessageRole.assistant,
          createdAt: now,
          toolCalls: const [
            ToolCallRef(id: 'echo', name: 'run_command', arguments: echoArgs),
            ToolCallRef(
              id: 'settings',
              name: 'settings_update',
              arguments: settingsArgs,
            ),
          ],
        ),
      );
      await hub.chats.saveToolRun(
        ToolRun(
          id: 'run-settings',
          chatId: chatId,
          messageId: 'm',
          toolName: 'settings_update',
          argsJson: settingsArgs,
          command: 'app settings change',
          status: ToolRunStatus.waitingApproval,
          startedAt: now,
          toolCallId: 'settings',
          pendingCard: const PendingCard(
            summary: 'app settings change',
            reason: 'app settings change',
          ).encode(),
        ),
      );

      llm.script.add([const LlmTextDelta('done'), const LlmCompleted()]);
      final session = hub.session(chatId);
      final finished = session.events.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      await hub.resumeAfterRestart();
      expect(hub.runningChatIds, isEmpty);

      await session.continueAfterStepLimit();
      await waitUntil(() => broker.pendingApprovals(chatId).isNotEmpty);
      // Старая лента не знает, успела ли команда выполниться. Опасный вызов
      // не повторяется автоматически, даже если политика его бы отклонила.
      final skipped = await waitForToolIds(chatId, ['echo']);
      expect(skipped.single.text, contains('not executed again after restart'));

      expect(broker.pendingApprovals(chatId).map((card) => card.id), [
        'run-settings',
      ]);
      broker.resolveApproval(
        'run-settings',
        const ApprovalDecision.allowOnce(),
      );
      await finished;

      final tools = [
        for (final message in await hub.chats.messages(chatId))
          if (message.role == MessageRole.tool) message,
      ];
      expect(
        [for (final message in tools) message.toolCallId],
        ['echo', 'settings'],
      );
      expect(
        await hub.settings.read(SettingsRepository.keyTitleModel),
        'from-resume',
      );
    },
  );

  group('changeset only records successful writes', () {
    test(
      'denied write_file is not stored and does not prompt rollback later',
      () async {
        final chatId = await createChat(mode: PolicyMode.ask);
        final path = '${tmp.path}/denied_create.txt';
        final session = hub.session(chatId);
        final approvals = broker.approvalRequests.listen((request) {
          broker.resolveApproval(request.id, const ApprovalDecision.deny());
        });
        addTearDown(approvals.cancel);

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'w',
                  'write_file',
                  jsonEncode({'path': path, 'content': 'agent'}),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('no'), const LlmCompleted()]);
        await runTurn(session, 'try create');

        final turnId = (await hub.chats.messages(chatId))
            .firstWhere((m) => m.role == MessageRole.user)
            .id;
        expect(await hub.turnChangesets.get(chatId, turnId), isNull);
        File(path).writeAsStringSync('user content');

        var prompted = false;
        final sub = broker.editFileChangesRequests.listen(
          (_) => prompted = true,
        );
        addTearDown(sub.cancel);
        llm.script.add([const LlmTextDelta('again'), const LlmCompleted()]);
        await session.editUserMessage(turnId, 'retry');
        expect(prompted, isFalse);
        expect(File(path).readAsStringSync(), 'user content');
      },
    );
  });

  group('edit message file rollback', () {
    Future<List<ChatMessage>> userMessages(String chatId) async => [
      for (final message in await hub.chats.messages(chatId))
        if (message.role == MessageRole.user) message,
    ];

    Future<void> resolveNextEditFileChanges(
      String chatId,
      EditFileChangesChoice choice,
    ) async {
      final request = await broker.editFileChangesRequests
          .where((item) => item.chatId == chatId)
          .first;
      broker.resolveEditFileChanges(request.id, choice);
    }

    test('regenerate uses the same implicit rollback prompt', () async {
      final chatId = await createChat();
      final path = '${tmp.path}/regenerate_rollback.txt';
      final session = hub.session(chatId);

      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'w',
                ToolNames.writeFile,
                jsonEncode({'path': path, 'content': 'created'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('first answer'), const LlmCompleted()]);
      await runTurn(session, 'create the file');

      final before = (await hub.chats.messages(chatId))
          .where((message) => message.role == MessageRole.user);
      expect(before, hasLength(1));

      unawaited(
        resolveNextEditFileChanges(
          chatId,
          EditFileChangesChoice.rollbackAndContinue,
        ),
      );
      final finished = session.events.firstWhere((e) => e is AgentTurnFinished);
      llm.script.add([
        const LlmTextDelta('second answer'),
        const LlmCompleted(),
      ]);

      expect(await session.regenerateLast(), isTrue);
      await finished;

      expect(File(path).existsSync(), isFalse);
      final messages = await hub.chats.messages(chatId);
      expect(
        messages.where((message) => message.role == MessageRole.user),
        hasLength(1),
      );
      expect(messages.last.text, 'second answer');
    });

    test('editing after apply_patch restores the pre-turn file', () async {
      final chatId = await createChat();
      final path = '${tmp.path}/patch_rollback.txt';
      final session = hub.session(chatId);

      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'w',
                ToolNames.writeFile,
                jsonEncode({'path': path, 'content': 'one\n'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('created'), const LlmCompleted()]);
      await runTurn(session, 'create the file');

      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'p',
                ToolNames.applyPatch,
                jsonEncode({
                  'path': path,
                  'patch': '@@ -1,1 +1,1 @@\n-one\n+two',
                }),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('patched'), const LlmCompleted()]);
      await runTurn(session, 'patch the file');

      final users = await userMessages(chatId);
      unawaited(
        resolveNextEditFileChanges(
          chatId,
          EditFileChangesChoice.rollbackAndContinue,
        ),
      );
      llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
      await session.editUserMessage(users.last.id, 'rephrase patch');

      expect(File(path).readAsStringSync(), 'one\n');
    });

    test(
      'editing a later message restores files to state after the first write',
      () async {
        final chatId = await createChat();
        final path = '${tmp.path}/edit_msg_two.txt';
        final session = hub.session(chatId);

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'w',
                  'write_file',
                  jsonEncode({'path': path, 'content': 'after-create'}),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('created'), const LlmCompleted()]);
        await runTurn(session, 'create the file');

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'e',
                  'edit_file',
                  jsonEncode({
                    'path': path,
                    'old_string': 'after-create',
                    'new_string': 'after-edit',
                  }),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('edited'), const LlmCompleted()]);
        await runTurn(session, 'edit the file');

        final users = await userMessages(chatId);
        final secondId = users.last.id;
        unawaited(
          resolveNextEditFileChanges(
            chatId,
            EditFileChangesChoice.rollbackAndContinue,
          ),
        );
        llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
        await session.editUserMessage(secondId, 'rephrase edit');

        expect(File(path).existsSync(), isTrue);
        final onDisk = await File(path).readAsString();
        expect(onDisk, 'after-create');
        expect(
          (await hub.turnChangesets.get(chatId, secondId))!.rolledBack,
          isTrue,
        );
      },
    );

    test(
      'editing the first message chains rollback and removes a created file',
      () async {
        final chatId = await createChat();
        final path = '${tmp.path}/edit_msg_chain.txt';
        final session = hub.session(chatId);

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'w',
                  'write_file',
                  jsonEncode({'path': path, 'content': 'v1'}),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('1'), const LlmCompleted()]);
        await runTurn(session, 'write');

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'e',
                  'edit_file',
                  jsonEncode({
                    'path': path,
                    'old_string': 'v1',
                    'new_string': 'v2',
                  }),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('2'), const LlmCompleted()]);
        await runTurn(session, 'edit more');

        final firstId = (await userMessages(chatId)).first.id;
        unawaited(
          resolveNextEditFileChanges(
            chatId,
            EditFileChangesChoice.rollbackAndContinue,
          ),
        );
        llm.script.add([const LlmTextDelta('ok'), const LlmCompleted()]);
        await session.editUserMessage(firstId, 'rephrase first');

        expect(File(path).existsSync(), isFalse);
      },
    );

    test(
      'edit without rollback keeps files and marks changesets kept',
      () async {
        final chatId = await createChat();
        final path = '${tmp.path}/edit_msg_keep.txt';
        final session = hub.session(chatId);

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'w',
                  'write_file',
                  jsonEncode({'path': path, 'content': 'keep-me'}),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('ok'), const LlmCompleted()]);
        await runTurn(session, 'write once');

        final userId = (await userMessages(chatId)).single.id;
        unawaited(
          resolveNextEditFileChanges(
            chatId,
            EditFileChangesChoice.continueWithoutRollback,
          ),
        );
        llm.script.add([const LlmTextDelta('again'), const LlmCompleted()]);
        await session.editUserMessage(userId, 'rephrase');

        expect(await File(path).readAsString(), 'keep-me');
        final kept = await hub.turnChangesets.get(chatId, userId);
        expect(kept!.keptOnEdit, isTrue);

        var prompted = false;
        final sub = broker.editFileChangesRequests.listen(
          (_) => prompted = true,
        );
        llm.script.add([const LlmTextDelta('third'), const LlmCompleted()]);
        await session.editUserMessage(userId, 'once more');
        await sub.cancel();
        expect(prompted, isFalse);
      },
    );

    test(
      'shell mutation sets nonRecoverable on the edit-file prompt',
      () async {
        final chatId = await createChat();
        final path = '${tmp.path}/edit_msg_shell.txt';
        final session = hub.session(chatId);

        llm.script
          ..add([
            LlmCompleted(
              toolCalls: [
                _call(
                  'sh',
                  'run_command',
                  jsonEncode({'command': 'echo hi > /tmp/x'}),
                ),
                _call(
                  'w',
                  'write_file',
                  jsonEncode({'path': path, 'content': 'body'}),
                ),
              ],
            ),
          ])
          ..add([const LlmTextDelta('done'), const LlmCompleted()]);
        await runTurn(session, 'shell and write');

        final userId = (await userMessages(chatId)).single.id;
        Future<void> answerPrompt() async {
          final request = await broker.editFileChangesRequests
              .where((item) => item.chatId == chatId)
              .first;
          expect(request.shellMayHaveChangedFiles, isTrue);
          broker.resolveEditFileChanges(
            request.id,
            EditFileChangesChoice.cancel,
          );
        }

        await Future.wait([
          answerPrompt(),
          session.editUserMessage(userId, 'edit'),
        ]);
      },
    );

    test('staging copy is removed after a successful edit', () async {
      final chatId = await createChat();
      final path = '${tmp.path}/turn_cs_staging_cleanup.txt';
      final session = hub.session(chatId);
      final store = TurnChangesetStore(tmp);

      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'w',
                'write_file',
                jsonEncode({'path': path, 'content': 'x'}),
              ),
              _call(
                'ed',
                'edit_file',
                jsonEncode({
                  'path': path,
                  'old_string': 'x',
                  'new_string': 'y',
                }),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('ok'), const LlmCompleted()]);
      await runTurn(session, 'write then edit');

      final turnId = (await userMessages(chatId)).single.id;
      final staging = store.stagingDir(chatId, turnId);
      final leftovers = staging.existsSync()
          ? staging
                .listSync()
                .whereType<File>()
                .where((file) => file.path.endsWith('.stg'))
                .toList()
          : <File>[];
      expect(leftovers, isEmpty);
    });
  });

  test('local search finds chat titles and messages by scope', () async {
    final first = await createChatWithId('search-first');
    final second = await createChatWithId('search-second');
    await hub.chats.saveChat(
      (await hub.chats.chat(first))!.copyWith(title: 'Alpha chat'),
    );
    await hub.chats.saveChat(
      (await hub.chats.chat(second))!.copyWith(title: 'Beta chat'),
    );
    final now = DateTime.now();
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'search-message-1',
        chatId: first,
        seq: 1,
        role: MessageRole.user,
        text: 'alpha first',
        createdAt: now,
      ),
    );
    await hub.chats.insertMessage(
      ChatMessage(
        id: 'search-message-2',
        chatId: second,
        seq: 1,
        role: MessageRole.user,
        text: 'alpha second',
        createdAt: now,
      ),
    );

    final api = LocalChatApi(hub);
    final all = await api.search(
      const SearchQuery(text: 'alpha', scope: SearchScope.all),
    );
    expect(
      all
          .where((hit) => hit.kind == SearchHitKind.chat)
          .map((hit) => hit.title),
      contains('Alpha chat'),
    );
    expect(all.where((hit) => hit.kind == SearchHitKind.message), hasLength(2));

    final scoped = await api.search(
      SearchQuery(text: 'alpha', scope: SearchScope.chat, chatId: first),
    );
    expect(scoped, isNotEmpty);
    expect(scoped.every((hit) => hit.chatId == first), isTrue);
  });

  test('idle sessions are evicted but an observed session is kept', () async {
    await createChatWithId('session-a');
    await createChatWithId('session-b');
    await createChatWithId('session-c');

    final observed = hub.session('session-a');
    final events = <AgentEvent>[];
    final sub = observed.events.listen(events.add);
    hub
      ..session('session-b')
      ..session('session-c');
    expect(hub.cachedSessionCount, 3);

    final removed = await hub.pruneSessions(idleAfter: Duration.zero, keep: 1);
    expect(removed, 2);
    expect(hub.cachedSessionCount, 1);
    expect(identical(hub.session('session-a'), observed), isTrue);

    await sub.cancel();
    await hub.pruneSessions(idleAfter: Duration.zero, keep: 0);
    expect(hub.cachedSessionCount, 0);
  });

  group('system notices', () {
    const approvalId = 'approval-1';

    ApprovalRequest pendingApproval() => const ApprovalRequest(
      id: approvalId,
      chatId: 'chat-1',
      toolName: ToolNames.runCommand,
      summary: 'ls',
      reason: 'ask',
    );

    test('a closed card cancels its system notice', () async {
      await createChat();
      hub.session('chat-1');

      final decision = broker.requestApproval(pendingApproval());
      await pumpEventQueue();
      expect(notifier.notices, ['local:approvalNeeded:$approvalId']);

      broker.resolveApproval(approvalId, const ApprovalDecision.allowOnce());
      expect((await decision).allowed, isTrue);
      await pumpEventQueue();

      expect(notifier.cancelled, ['local:approvalNeeded:$approvalId']);
    });

    test('a card resolved before the show is not shown', () async {
      await createChat();
      hub.session('chat-1');

      final decision = broker.requestApproval(pendingApproval());
      broker.resolveApproval(approvalId, const ApprovalDecision.deny());
      await decision;
      await pumpEventQueue();

      expect(notifier.notices, isEmpty);
      expect(notifier.cancelled, ['local:approvalNeeded:$approvalId']);
    });

    test('a card closed during the show is cancelled again', () async {
      await createChat();
      hub.session('chat-1');
      final gate = Completer<void>();
      notifier.gate = gate;

      final decision = broker.requestApproval(pendingApproval());
      await pumpEventQueue();

      broker.resolveApproval(approvalId, const ApprovalDecision.allowOnce());
      await pumpEventQueue();
      gate.complete();
      await decision;
      await pumpEventQueue();

      expect(
        notifier.events.where(
          (event) => event == 'cancel:local:approvalNeeded:$approvalId',
        ),
        hasLength(2),
      );
      expect(notifier.events.last, 'cancel:local:approvalNeeded:$approvalId');
    });
  });
  group('offline outbox', () {
    test('an offline send is delivered exactly once after reconnect', () async {
      final chatId = await createChat();
      final outbox = ChatOutbox(MemoryClientSettings());
      final api = _OfflineChatApi(hub);
      final bloc = ChatBloc(
        api,
        LiveOutputBus(),
        drafts,
        outbox: outbox,
        outboxProfile: 'p1',
      );
      addTearDown(bloc.close);
      bloc.add(ChatOpened(chatId));
      await bloc.stream.firstWhere((state) => !state.loading);

      final queued = bloc.stream.firstWhere(
        (state) => state.pendingActions.isNotEmpty,
      );
      bloc.add(
        const ChatSubmitted('офлайн-вопрос', clientMessageId: 'offline-1'),
      );
      final state = await queued;
      final action = state.pendingActions.single;
      expect(action.kind, PendingActionKind.message);
      expect(action.state, PendingActionState.pending);
      expect(action.clientMessageId, 'offline-1');
      expect(await hub.chats.messages(chatId), isEmpty);
      // Текст ушёл в очередь устройства, а не остался в черновике.
      expect(drafts.of(chatId).isEmpty, isTrue);

      llm.script.add([const LlmTextDelta('ок'), const LlmCompleted()]);
      final finished = hub.allEvents.firstWhere(
        (event) => event is AgentTurnFinished,
      );
      api.offline = false;
      await outbox.flush(api, profileId: 'p1');
      await finished;
      // Повторный проход не создаёт второе сообщение: id тот же.
      await outbox.flush(api, profileId: 'p1');

      final messages = await hub.chats.messages(chatId);
      expect(
        messages.where((message) => message.text == 'офлайн-вопрос'),
        hasLength(1),
      );
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a queued item removed offline stays hidden until cancelled', () async {
      final chatId = await createChat(mode: PolicyMode.ask);
      final session = hub.session(chatId);
      final requested = Completer<ApprovalRequest>();
      final approvals = broker.approvalRequests.listen((request) {
        if (!requested.isCompleted) requested.complete(request);
      });
      addTearDown(approvals.cancel);
      llm.script
        ..add([
          LlmCompleted(
            toolCalls: [
              _call(
                'c1',
                ToolNames.runCommand,
                jsonEncode({'command': 'printf held'}),
              ),
            ],
          ),
        ])
        ..add([const LlmTextDelta('ok'), const LlmCompleted()]);
      final turn = session.submit('hold');
      final approval = await requested.future;
      await session.submit('queued');
      final itemId = session.queue.single.id;

      final outbox = ChatOutbox(MemoryClientSettings());
      final api = _OfflineChatApi(hub);
      final bloc = ChatBloc(
        api,
        LiveOutputBus(),
        drafts,
        outbox: outbox,
        outboxProfile: 'p1',
      );
      addTearDown(bloc.close);
      bloc.add(ChatOpened(chatId));
      final opened = await bloc.stream.firstWhere(
        (state) => !state.loading && state.chatId == chatId,
      );
      expect([for (final item in opened.queue) item.id], [itemId]);

      bloc.add(ChatQueueRemoved(itemId));
      final removed = await bloc.stream.firstWhere(
        (state) => state.pendingActions.isNotEmpty && state.queue.isEmpty,
      );
      final action = removed.pendingActions.single;
      expect(action.kind, PendingActionKind.queueRemove);
      expect(action.itemId, itemId);

      // Снимок очереди из сессии не должен возвращать скрытый элемент.
      final other = await createChat();
      bloc.add(ChatOpened(other));
      await bloc.stream.firstWhere(
        (state) => !state.loading && state.chatId == other,
      );
      bloc.add(ChatOpened(chatId));
      final back = await bloc.stream.firstWhere(
        (state) => !state.loading && state.chatId == chatId,
      );
      expect(back.queue, isEmpty);

      // Отмена действия возвращает элемент: он всё ещё стоит в очереди агента.
      bloc.add(ChatPendingActionCancelled(action.id));
      final cancelled = await bloc.stream.firstWhere(
        (state) => state.pendingActions.isEmpty,
      );
      expect([for (final item in cancelled.queue) item.id], [itemId]);

      broker.resolveApproval(approval.id, const ApprovalDecision.deny());
      await turn;
    });
  });
}

/// Локальный API с выключаемой сетью: submit падает до сервера, как при
/// пропавшем соединении. Остальные методы работают по-настоящему.
final class _OfflineChatApi extends LocalChatApi {
  _OfflineChatApi(super.hub);

  var offline = true;

  @override
  ChatSessionApi session(String chatId) =>
      _OfflineSession(super.session(chatId), this);
}

final class _OfflineSession implements ChatSessionApi {
  _OfflineSession(this._inner, this._api);

  final ChatSessionApi _inner;
  final _OfflineChatApi _api;

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) {
    if (_api.offline) throw http.ClientException('offline');
    return _inner.submit(
      text,
      attachments: attachments,
      mentions: mentions,
      sendNow: sendNow,
      kind: kind,
      clientMessageId: clientMessageId,
    );
  }

  @override
  Future<void> pause({ActionOrigin? origin}) => _inner.pause(origin: origin);

  @override
  bool get isRunning => _inner.isRunning;

  @override
  List<QueuedPrompt> get queue => _inner.queue;

  @override
  int get queueRevision => _inner.queueRevision;

  @override
  TurnSnapshot get turnSnapshot => _inner.turnSnapshot;

  @override
  Stream<AgentEvent> get events => _inner.events;

  @override
  Future<void> restoreUnanswered() => _inner.restoreUnanswered();

  @override
  Future<bool> promoteQueued(String itemId, {required int expectedRevision}) {
    if (_api.offline) throw http.ClientException('offline');
    return _inner.promoteQueued(itemId, expectedRevision: expectedRevision);
  }

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) {
    if (_api.offline) throw http.ClientException('offline');
    return _inner.takeQueued(
      itemId,
      expectedRevision: expectedRevision,
      undoable: undoable,
      origin: origin,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatSessionApi is not used in this test');
}
