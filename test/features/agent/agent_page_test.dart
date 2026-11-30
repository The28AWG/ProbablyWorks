import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/agent/presentation/bloc/agent_overview_cubit.dart';
import 'package:probably_works/features/agent/presentation/pages/agent_page.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';

void main() {
  testWidgets('shows running work, the queue and a pending decision', (
    tester,
  ) async {
    final api = _FakeOverviewApi(
      AgentOverview(
        revision: 3,
        items: [
          AgentOverviewItem(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            running: true,
            paused: false,
            pauseRequested: false,
            queue: const [
              AgentOverviewQueueItem(
                id: 'q1',
                text: 'run the tests afterwards',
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
            promptTokens: 1200,
            contextLength: 128000,
            dailyCostUsd: 0.42,
            dailyBudgetUsd: 5,
            updatedAt: DateTime.utc(2026, 11, 30),
          ),
        ],
      ),
    );
    await _pump(tester, api);

    expect(find.text('Agent'), findsOneWidget);
    expect(find.text('Fix the build'), findsOneWidget);
    expect(find.text('Waiting for you'), findsWidgets);
    expect(find.text('Now: run_command'), findsOneWidget);
    expect(find.text('flutter test'), findsOneWidget);
    expect(find.text('run the tests afterwards'), findsOneWidget);
    expect(find.text('1 decision'), findsOneWidget);
    expect(find.text('1 running'), findsOneWidget);
    expect(find.text('1 message in queue'), findsWidgets);
    expect(find.textContaining('\$0.42 of \$5.00'), findsOneWidget);
  });

  testWidgets('stops a running turn from the panel', (tester) async {
    final api = _FakeOverviewApi(
      AgentOverview(
        revision: 1,
        items: [
          AgentOverviewItem(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            running: true,
            paused: false,
            pauseRequested: false,
            queue: const [],
            pendingApprovals: 0,
            pendingQuestions: 0,
            pendingEditFileChanges: 0,
            updatedAt: DateTime.utc(2026, 11, 30),
          ),
        ],
      ),
    );
    await _pump(tester, api);

    await tester.tap(find.text('Stop'));
    await tester.pump();

    expect(api.stopped, ['c1']);
  });

  testWidgets('shows the empty state when nothing is running', (tester) async {
    await _pump(tester, _FakeOverviewApi(AgentOverview.empty));

    expect(find.text('Nothing is running'), findsOneWidget);
  });
}

Future<void> _pump(WidgetTester tester, _FakeOverviewApi api) async {
  final chats = ChatListCubit(api, ChatDraftStore.unbound());
  final overview = AgentOverviewCubit(api, null);
  addTearDown(() async {
    await overview.close();
    await chats.close();
    await api.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: MultiBlocProvider(
        providers: [
          BlocProvider.value(value: chats),
          BlocProvider.value(value: overview),
        ],
        child: const AgentPage(),
      ),
    ),
  );
  // StatusDot активного хода пульсирует бесконечно, поэтому pumpAndSettle
  // здесь не завершится. Двух кадров достаточно для ответа кубита.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

final class _FakeOverviewApi implements AgentApi, AgentOverviewApi {
  _FakeOverviewApi(this.snapshot);

  AgentOverview snapshot;
  final stopped = <String>[];
  final paused = <String>[];
  final _overview = StreamController<AgentOverview>.broadcast();
  final _status = StreamController<AgentStatus>.broadcast();

  Future<void> dispose() async {
    await _overview.close();
    await _status.close();
  }

  @override
  Future<AgentOverview> agentOverview() async => snapshot;

  @override
  Stream<AgentOverview> get agentOverviewChanges => _overview.stream;

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => _status.stream;

  @override
  Future<bool> checkConnection() async => true;

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => {
    for (final item in snapshot.items)
      if (item.running) item.chatId,
  };

  @override
  Set<String> get waitingChatIds => {
    for (final item in snapshot.items)
      if (item.pendingDecisions > 0) item.chatId,
  };

  @override
  Stream<List<Chat>> watchChats() => Stream.value(const []);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(const []);

  @override
  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    stopped.add(chatId);
  }

  @override
  Future<void> pause(String chatId, {ActionOrigin? origin}) async {
    paused.add(chatId);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
