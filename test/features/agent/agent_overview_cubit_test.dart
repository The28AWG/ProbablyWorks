import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/agent/presentation/bloc/agent_overview_cubit.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';

void main() {
  test('a forced refresh does not roll back a newer SSE snapshot', () async {
    final api = _ControllableOverviewApi(_snapshot(42));
    addTearDown(api.dispose);
    final cubit = AgentOverviewCubit(api, null);
    addTearDown(cubit.close);
    await _waitForRevision(cubit, 42);

    // Ответ искусственно задерживается, а SSE успевает принести свежий снимок.
    final pending = Completer<AgentOverview>();
    api.next = () => pending.future;
    final refresh = cubit.refresh(force: true);
    api.push(_snapshot(43));
    await _waitForRevision(cubit, 43);

    // Запоздавший ответ относится к моменту до события и не должен откатить ход.
    pending.complete(_snapshot(41));
    await refresh;

    expect(cubit.state.overview.revision, 43);
  });

  test(
    'a forced refresh accepts a restart when nothing newer arrived',
    () async {
      final api = _ControllableOverviewApi(_snapshot(42));
      addTearDown(api.dispose);
      final cubit = AgentOverviewCubit(api, null);
      addTearDown(cubit.close);
      await _waitForRevision(cubit, 42);

      // Сервер перезапустился и начал нумерацию заново: свежих SSE-событий нет,
      // поэтому явное перечитывание обязано принять меньшую ревизию.
      final pending = Completer<AgentOverview>();
      api.next = () => pending.future;
      final refresh = cubit.refresh(force: true);
      pending.complete(_snapshot(1));
      await refresh;

      expect(cubit.state.overview.revision, 1);
    },
  );
}

AgentOverview _snapshot(int revision) =>
    AgentOverview(revision: revision, items: const []);

/// Ждёт состояния с нужной ревизией: сам снимок приходит асинхронно.
Future<void> _waitForRevision(AgentOverviewCubit cubit, int revision) async {
  if (cubit.state.overview.revision == revision) return;
  await cubit.stream.firstWhere((state) => state.overview.revision == revision);
}

/// API, у которого следующий ответ на снимок можно задержать.
final class _ControllableOverviewApi implements AgentApi, AgentOverviewApi {
  _ControllableOverviewApi(this.snapshot);

  AgentOverview snapshot;
  Future<AgentOverview> Function()? next;
  final stopped = <String>[];
  final paused = <String>[];
  final _changes = StreamController<AgentOverview>.broadcast();
  final _status = StreamController<AgentStatus>.broadcast();

  Future<void> dispose() async {
    await _changes.close();
    await _status.close();
  }

  void push(AgentOverview value) {
    snapshot = value;
    _changes.add(value);
  }

  @override
  Future<AgentOverview> agentOverview() =>
      next?.call() ?? Future.value(snapshot);

  @override
  Stream<AgentOverview> get agentOverviewChanges => _changes.stream;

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
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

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
