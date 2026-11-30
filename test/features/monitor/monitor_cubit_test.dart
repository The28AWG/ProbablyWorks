import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/monitor/presentation/bloc/monitor_cubit.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';

void main() {
  late _FakeOverview overview;
  late StreamController<AgentStatus> statuses;

  setUp(() {
    overview = _FakeOverview();
    statuses = StreamController<AgentStatus>.broadcast();
  });

  tearDown(() async {
    await overview.changes.close();
    await statuses.close();
  });

  test('remembers a turn that disappeared from the live overview', () async {
    overview.value = _snapshot(
      revision: 1,
      items: [_runningItem(chatId: 'c1', title: 'Tests')],
    );
    final cubit = MonitorCubit(
      overview,
      () => true,
      null,
      statusChanges: statuses.stream,
      status: AgentStatus.online,
    );
    addTearDown(cubit.close);
    await pumpEventQueue();

    expect(cubit.state.overview.items, hasLength(1));
    expect(cubit.state.recent, isEmpty);

    overview.value = _snapshot(revision: 2);
    overview.changes.add(overview.value);
    await pumpEventQueue();

    expect(cubit.state.overview.items, isEmpty);
    expect(cubit.state.recent, hasLength(1));
    expect(cubit.state.recent.single.chatId, 'c1');
    expect(cubit.state.recent.single.title, 'Tests');
  });

  test('does not duplicate a chat that finished twice', () async {
    overview.value = _snapshot(
      revision: 1,
      items: [_runningItem(chatId: 'c1', title: 'Tests')],
    );
    final cubit = MonitorCubit(
      overview,
      () => true,
      null,
      statusChanges: statuses.stream,
      status: AgentStatus.online,
    );
    addTearDown(cubit.close);
    await pumpEventQueue();

    for (final revision in [2, 4]) {
      overview.value = _snapshot(revision: revision);
      overview.changes.add(overview.value);
      await pumpEventQueue();
      overview.value = _snapshot(
        revision: revision + 1,
        items: [_runningItem(chatId: 'c1', title: 'Tests')],
      );
      overview.changes.add(overview.value);
      await pumpEventQueue();
    }

    expect(cubit.state.recent, hasLength(1));
    expect(cubit.state.recent.single.chatId, 'c1');
  });

  test(
    'reports unsupported when the server does not understand monitor',
    () async {
      final cubit = MonitorCubit(
        overview,
        () => false,
        null,
        statusChanges: statuses.stream,
        status: AgentStatus.online,
      );
      addTearDown(cubit.close);
      await pumpEventQueue();

      expect(cubit.state.supported, isFalse);
      expect(cubit.state.loading, isFalse);
    },
  );

  test('refreshes the snapshot after reconnect', () async {
    final reconnects = StreamController<void>.broadcast();
    addTearDown(reconnects.close);
    final cubit = MonitorCubit(
      overview,
      () => true,
      null,
      statusChanges: statuses.stream,
      status: AgentStatus.online,
      reconnects: reconnects.stream,
    );
    addTearDown(cubit.close);
    await pumpEventQueue();

    overview.value = _snapshot(
      revision: 3,
      items: [_runningItem(chatId: 'c2', title: 'Build')],
    );
    reconnects.add(null);
    await pumpEventQueue();

    expect(cubit.state.overview.revision, 3);
    expect(cubit.state.overview.items.single.chatId, 'c2');
  });
}

AgentOverview _snapshot({
  required int revision,
  List<AgentOverviewItem> items = const [],
}) => AgentOverview(revision: revision, items: items);

AgentOverviewItem _runningItem({
  required String chatId,
  required String title,
}) => AgentOverviewItem(
  chatId: chatId,
  hostId: 'local',
  title: title,
  running: true,
  paused: false,
  pauseRequested: false,
  queue: const [],
  pendingApprovals: 0,
  pendingQuestions: 0,
  pendingEditFileChanges: 0,
  updatedAt: DateTime.utc(2026, 11, 30, 12),
);

final class _FakeOverview implements AgentOverviewApi {
  AgentOverview value = AgentOverview.empty;
  final changes = StreamController<AgentOverview>.broadcast();

  @override
  Future<AgentOverview> agentOverview() async => value;

  @override
  Stream<AgentOverview> get agentOverviewChanges => changes.stream;
}
