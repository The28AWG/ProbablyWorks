import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/voice/domain/voice_remote_actions.dart';
import 'package:probably_works/features/voice/presentation/bloc/voice_remote_cubit.dart';
import 'package:probably_works/features/voice/presentation/voice_capture.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';

void main() {
  group('VoiceRemoteCubit', () {
    late _Harness harness;

    setUp(() {
      harness = _Harness();
    });

    tearDown(() async {
      await harness.close();
    });

    test('refuses to record while the agent is offline', () async {
      harness.statusController.add(AgentStatus.offline);
      await harness.ready();
      await harness.cubit.startListening();
      await pumpEventQueue();

      expect(harness.capture.started, isFalse);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.offline);
    });

    test('does not execute a phrase without the wake word', () async {
      await harness.ready();
      await harness.say('останови');

      expect(harness.actions.stopped, isEmpty);
      expect(
        harness.cubit.state.lastReply?.kind,
        VoiceReplyKind.missingWakeWord,
      );
    });

    test('stops the only active chat', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.say('Пульт, останови');

      expect(harness.actions.stopped, ['c1']);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.stopped);
    });

    test('asks to choose a chat when several are active', () async {
      await harness.withChats([
        _item('c1', running: true),
        _item('c2', running: true),
      ]);
      await harness.say('Пульт, останови');

      expect(harness.actions.stopped, isEmpty);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.chooseChat);
    });

    test('uses the explicitly selected chat', () async {
      await harness.withChats([
        _item('c1', running: true),
        _item('c2', running: true),
      ]);
      harness.cubit.selectChat('c2');
      await harness.say('Пульт, стоп');

      expect(harness.actions.stopped, ['c2']);
    });

    test('pauses and resumes the selected chat', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.say('Пульт, пауза');
      expect(harness.actions.paused, ['c1']);

      await harness.say('Пульт, продолжи');
      expect(harness.actions.resumed, ['c1']);
    });

    test('dictates only into the draft and keeps the text', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.say('Пульт, продиктуй Однажды в зимнюю пору');

      expect(harness.actions.appended, [('c1', 'Однажды в зимнюю пору')]);
      final reply = harness.cubit.state.lastReply;
      expect(reply?.kind, VoiceReplyKind.dictated);
      expect(reply?.detail, 'Однажды в зимнюю пору');
    });

    test('asks for text when dictation is empty', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.say('Пульт, продиктуй');

      expect(harness.actions.appended, isEmpty);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.dictateEmpty);
    });

    test('voice approval only raises the on-screen confirmation', () async {
      await harness.withChats([_item('c1', waiting: 1)]);
      final approval = _approval('a1', 'c1');
      harness.actions.approvals = [approval];
      await harness.say('Пульт, подтверди');

      expect(harness.actions.approved, isEmpty);
      expect(harness.cubit.state.confirmation?.id, 'a1');
      expect(
        harness.cubit.state.lastReply?.kind,
        VoiceReplyKind.approvalPending,
      );

      await harness.cubit.confirmApproval();
      expect(harness.actions.approved, ['a1']);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.approved);
    });

    test('a forbidden approval cannot be confirmed from this device', () async {
      await harness.withChats([_item('c1', waiting: 1)]);
      harness.actions.approvals = [_approval('a1', 'c1', requiresPolicy: true)];
      await harness.say('Пульт, подтверди');

      expect(
        harness.cubit.state.lastReply?.kind,
        VoiceReplyKind.approvalForbidden,
      );
      await harness.cubit.confirmApproval();
      expect(harness.actions.approved, isEmpty);
    });

    test('declines a single approval without the screen', () async {
      await harness.withChats([_item('c1', waiting: 1)]);
      harness.actions.approvals = [_approval('a1', 'c1')];
      await harness.say('Пульт, отклони');

      expect(harness.actions.declined, ['a1']);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.declined);
    });

    test('does not guess between several approvals', () async {
      await harness.withChats([_item('c1', waiting: 2)]);
      harness.actions.approvals = [
        _approval('a1', 'c1'),
        _approval('a2', 'c1'),
      ];
      await harness.say('Пульт, подтверди');

      expect(harness.actions.approved, isEmpty);
      expect(harness.cubit.state.confirmation, isNull);
      expect(
        harness.cubit.state.lastReply?.kind,
        VoiceReplyKind.ambiguousApproval,
      );
    });

    test('clears a confirmation when its chat leaves the overview', () async {
      await harness.withChats([
        _item('c1', waiting: 1),
        _item('c2', running: true),
        _item('c3', running: true),
      ]);
      harness.cubit.selectChat('c1');
      harness.actions.approvals = [_approval('a1', 'c1')];
      await harness.say('Пульт, подтверди');
      expect(harness.cubit.state.confirmation?.id, 'a1');

      await harness.withChats([
        _item('c2', running: true),
        _item('c3', running: true),
      ]);

      expect(harness.cubit.state.confirmation, isNull);
    });

    test('refreshes the snapshot after a reconnect', () async {
      await harness.ready();
      harness.overview.value = AgentOverview(
        revision: 7,
        items: [_item('c1', running: true)],
      );

      harness.reconnects.add(null);
      await pumpEventQueue();

      expect(harness.cubit.state.overview.revision, 7);
      expect(harness.cubit.state.overview.items.single.chatId, 'c1');
    });

    test('reports counts and the selected chat in status', () async {
      await harness.withChats([
        _item('c1', running: true),
        _item('c2', paused: true),
      ]);
      harness.cubit.selectChat('c1');
      await harness.say('Пульт, что делаешь');

      final reply = harness.cubit.state.lastReply;
      expect(reply?.kind, VoiceReplyKind.status);
      expect(reply?.running, 1);
      expect(reply?.topChat?.chatId, 'c1');
    });

    test('sees a background tool even when no turn is running', () async {
      await harness.withChats([
        _item(
          'c1',
          activeTool: AgentOverviewTool(
            runId: 'r1',
            name: 'run_command',
            status: ToolRunStatus.running,
            startedAt: DateTime(2026),
          ),
        ),
      ]);
      await harness.say('Пульт, статус');

      final reply = harness.cubit.state.lastReply;
      expect(reply?.kind, VoiceReplyKind.status);
      expect(reply?.running, 1);
      expect(reply?.topChat?.chatId, 'c1');
    });

    test('passes partial recognition to the state', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.cubit.startListening();
      await pumpEventQueue();
      harness.capture.partial('пульт оста');
      await pumpEventQueue();

      expect(harness.cubit.state.partialText, 'пульт оста');
    });

    test('reports a capture problem without executing a command', () async {
      await harness.withChats([_item('c1', running: true)]);
      await harness.cubit.startListening();
      await pumpEventQueue();
      harness.capture.fail(VoiceCaptureProblem.permission);
      await pumpEventQueue();

      expect(harness.actions.stopped, isEmpty);
      expect(
        harness.cubit.state.lastReply?.captureProblem,
        VoiceCaptureProblem.permission,
      );
    });

    test('offline during execution does not replay the intent', () async {
      await harness.withChats([_item('c1', running: true)]);
      harness.status = AgentStatus.offline;
      harness.statusController.add(AgentStatus.offline);
      await pumpEventQueue();
      await harness.say('Пульт, останови');

      expect(harness.actions.stopped, isEmpty);
      expect(harness.cubit.state.lastReply?.kind, VoiceReplyKind.offline);
    });
  });
}

/// Миниатюрный harness: подменяет сеть, действия и микрофон.
final class _Harness {
  _Harness() {
    cubit = VoiceRemoteCubit(
      status: status,
      statusChanges: statusController.stream,
      overviewApi: overview,
      actions: actions,
      capture: capture,
      reconnects: reconnects.stream,
      resumes: resumes.stream,
    );
  }

  AgentStatus status = AgentStatus.online;
  final statusController = StreamController<AgentStatus>.broadcast();
  final overview = _FakeOverview();
  final actions = _FakeActions();
  final capture = _FakeCapture();
  final reconnects = StreamController<void>.broadcast();
  final resumes = StreamController<void>.broadcast();
  late final VoiceRemoteCubit cubit;

  Future<void> ready() async {
    await pumpEventQueue();
  }

  Future<void> withChats(List<AgentOverviewItem> items) async {
    overview.value = AgentOverview(revision: 1, items: items);
    overview.changes.add(overview.value);
    await pumpEventQueue();
  }

  /// Произносит фразу через захват: старт, стоп, готовый текст.
  Future<void> say(String text) async {
    await cubit.startListening();
    await pumpEventQueue();
    await cubit.stopListening();
    capture.finishWith(text);
    await pumpEventQueue();
    await pumpEventQueue();
  }

  Future<void> close() async {
    await cubit.close();
    await statusController.close();
    await overview.changes.close();
    await reconnects.close();
    await resumes.close();
  }
}

AgentOverviewItem _item(
  String id, {
  bool running = false,
  bool paused = false,
  int waiting = 0,
  AgentOverviewTool? activeTool,
}) => AgentOverviewItem(
  chatId: id,
  hostId: 'h1',
  title: 'Chat $id',
  running: running,
  paused: paused,
  pauseRequested: false,
  queue: const [],
  pendingApprovals: waiting,
  pendingQuestions: 0,
  pendingEditFileChanges: 0,
  activeTool: activeTool,
  updatedAt: DateTime(2026),
);

ApprovalRequest _approval(
  String id,
  String chatId, {
  bool requiresPolicy = false,
}) => ApprovalRequest(
  id: id,
  chatId: chatId,
  toolName: 'run_command',
  summary: 'rm -rf build',
  reason: 'ask',
  risk: ApprovalRisk.destructive,
  requiresApprovalPolicy: requiresPolicy,
);

final class _FakeOverview implements AgentOverviewApi {
  AgentOverview value = AgentOverview.empty;
  final changes = StreamController<AgentOverview>.broadcast();

  @override
  Future<AgentOverview> agentOverview() async => value;

  @override
  Stream<AgentOverview> get agentOverviewChanges => changes.stream;
}

final class _FakeCapture implements VoiceCommandCapture {
  final _events = StreamController<VoiceCaptureEvent>.broadcast();
  var started = false;
  var finished = false;
  var cancelled = false;
  var disposed = false;

  @override
  Stream<VoiceCaptureEvent> get events => _events.stream;

  @override
  Future<void> start() async {
    started = true;
    _events.add(const VoiceCaptureStarted());
  }

  @override
  Future<void> finish() async {
    finished = true;
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _events.close();
  }

  void partial(String text) => _events.add(VoiceCapturePartial(text));

  void finishWith(String text) => _events.add(VoiceCaptureFinished(text));

  void fail(VoiceCaptureProblem problem, [String? detail]) =>
      _events.add(VoiceCaptureFailed(problem, detail));
}

final class _FakeActions implements VoiceRemoteActions {
  final stopped = <String>[];
  final paused = <String>[];
  final resumed = <String>[];
  final approved = <String>[];
  final declined = <String>[];
  final appended = <(String, String)>[];
  List<ApprovalRequest> approvals = const [];

  @override
  Future<void> stop(String chatId) async => stopped.add(chatId);

  @override
  Future<void> pause(String chatId) async => paused.add(chatId);

  @override
  Future<void> resume(String chatId) async => resumed.add(chatId);

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async =>
      approvals;

  @override
  Future<void> approve(String requestId) async => approved.add(requestId);

  @override
  Future<void> decline(String requestId) async => declined.add(requestId);

  @override
  Future<void> appendDraft(String chatId, String text) async {
    appended.add((chatId, text));
  }
}
