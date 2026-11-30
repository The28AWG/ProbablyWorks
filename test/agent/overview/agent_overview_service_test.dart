import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/overview/agent_overview_service.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';

void main() {
  late AppDatabase db;
  late ChatRepository chats;
  late SettingsRepository settings;
  late InteractionBroker broker;
  late _FakeTurns turns;
  late AgentOverviewService overview;
  final now = DateTime.utc(2026, 11, 30, 12);

  setUp(() async {
    db = openInMemoryDatabase();
    chats = ChatRepository(db);
    await HostRepository(db, MemorySecretStore()).ensureLocalHost(now);
    settings = SettingsRepository(db);
    broker = InteractionBroker();
    turns = _FakeTurns();
    overview = AgentOverviewService(
      chats,
      settings,
      broker,
      turns,
      events: const Stream<AgentEvent>.empty(),
      coalesce: Duration.zero,
    );
  });

  tearDown(() async {
    await overview.dispose();
    await db.close();
  });

  Future<void> saveChat(String id, {String title = 'Чат'}) => chats.saveChat(
    Chat(
      id: id,
      hostId: 'local',
      title: title,
      lastPromptTokens: 1200,
      lastCompletionTokens: 300,
      contextLength: 128000,
      createdAt: now,
      updatedAt: now,
    ),
  );

  test('collects a running turn, tool, queue and pending decision', () async {
    await saveChat('c1', title: 'Fix the build');
    turns
      ..active.add('c1')
      ..running.add('c1')
      ..queues['c1'] = [
        const QueuedPrompt.user('run the tests afterwards', id: 'q1'),
      ];
    await chats.insertMessage(
      ChatMessage(
        id: 'm1',
        chatId: 'c1',
        seq: 1,
        role: MessageRole.assistant,
        text: '',
        createdAt: now,
      ),
    );
    await chats.saveToolRun(
      ToolRun(
        id: 'r1',
        chatId: 'c1',
        messageId: 'm1',
        toolName: 'run_command',
        argsJson: '{"command":"flutter test"}',
        command: 'flutter test',
        status: ToolRunStatus.running,
        startedAt: now,
      ),
    );
    unawaited(
      broker.requestApproval(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'flutter test',
          reason: 'подтвердить команду',
        ),
      ),
    );

    final snapshot = await overview.read();

    expect(snapshot.revision, greaterThan(0));
    final item = snapshot.items.single;
    expect(item.chatId, 'c1');
    expect(item.title, 'Fix the build');
    expect(item.running, isTrue);
    expect(item.phase, AgentOverviewPhase.waiting);
    expect(item.activeTool?.name, 'run_command');
    expect(item.activeTool?.command, 'flutter test');
    expect(item.queue.single.text, 'run the tests afterwards');
    expect(item.pendingApprovals, 1);
    expect(item.promptTokens, 1200);
    expect(item.contextLength, 128000);
  });

  test(
    'drops a chat from the snapshot when the turn and decisions end',
    () async {
      await saveChat('c1');
      turns
        ..active.add('c1')
        ..running.add('c1');
      expect((await overview.read()).items, hasLength(1));

      turns
        ..active.remove('c1')
        ..running.remove('c1');
      final snapshot = await overview.read();

      expect(snapshot.items, isEmpty);
      // Снимок всё равно получил новую ревизию: окно должно убрать строку.
      expect(snapshot.revision, greaterThan(1));
    },
  );

  test('orders decisions before a plain running turn', () async {
    await saveChat('c1', title: 'Running');
    await saveChat('c2', title: 'Waiting');
    turns
      ..active.addAll(['c1', 'c2'])
      ..running.addAll(['c1', 'c2']);
    unawaited(
      broker.requestApproval(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c2',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'подтвердить',
        ),
      ),
    );

    final snapshot = await overview.read();

    expect(snapshot.items.map((item) => item.chatId), ['c2', 'c1']);
    expect(snapshot.waitingCount, 1);
    expect(snapshot.runningCount, 2);
  });
}

final class _FakeTurns implements AgentOverviewLiveTurns {
  final active = <String>{};
  final running = <String>{};
  final paused = <String>{};
  final pauseRequested = <String>{};
  final queues = <String, List<QueuedPrompt>>{};

  @override
  Iterable<String> get activeChatIds => active;

  @override
  bool isRunning(String chatId) => running.contains(chatId);

  @override
  bool isPaused(String chatId) => paused.contains(chatId);

  @override
  bool isPauseRequested(String chatId) => pauseRequested.contains(chatId);

  @override
  List<QueuedPrompt> queueOf(String chatId) => queues[chatId] ?? const [];
}
