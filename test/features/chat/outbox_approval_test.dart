import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Решение, которое не дошло до сервера, остаётся на устройстве: после
/// восстановления связи оно будет повторно проверено по карточке. Опасное
/// подтверждение вместо этого сразу объясняет, что нужна сеть.
void main() {
  test('a non-destructive approval is queued while offline', () async {
    const request = ApprovalRequest(
      id: 'ap1',
      chatId: 'c1',
      toolName: 'write_file',
      summary: 'a.txt',
      reason: 'ask',
    );
    final interactions = _OfflineInteractions([request]);
    final outbox = ChatOutbox(MemoryClientSettings());
    final bloc = ChatBloc(
      _FakeHub(interactions),
      LiveOutputBus(),
      ChatDraftStore.unbound(),
      initialState: const ChatState(chatId: 'c1', approvals: [request]),
      outbox: outbox,
      outboxProfile: 'p1',
    );
    addTearDown(bloc.close);

    final queued = bloc.stream.firstWhere(
      (state) => state.pendingActions.isNotEmpty,
    );
    bloc.add(const ChatApprovalAnswered('ap1', ApprovalDecision.allowOnce()));

    final action = (await queued).pendingActions.single;
    expect(action.state, PendingActionState.pending);
    expect(action.kind, PendingActionKind.approval);
    expect(action.itemId, 'ap1');
    expect(interactions.attempted, isTrue);
    expect(outbox.actionsFor('p1', chatId: 'c1'), hasLength(1));
  });

  test('a destructive approval is not queued as pending offline', () async {
    const request = ApprovalRequest(
      id: 'ap1',
      chatId: 'c1',
      toolName: 'run_command',
      summary: 'rm -rf build',
      reason: 'ask',
      risk: ApprovalRisk.destructive,
    );
    final interactions = _OfflineInteractions([request]);
    final outbox = ChatOutbox(MemoryClientSettings());
    final bloc = ChatBloc(
      _FakeHub(interactions),
      LiveOutputBus(),
      ChatDraftStore.unbound(),
      initialState: const ChatState(chatId: 'c1', approvals: [request]),
      outbox: outbox,
      outboxProfile: 'p1',
    );
    addTearDown(bloc.close);

    final queued = bloc.stream.firstWhere(
      (state) => state.pendingActions.isNotEmpty,
    );
    bloc.add(const ChatApprovalAnswered('ap1', ApprovalDecision.allowOnce()));

    final action = (await queued).pendingActions.single;
    expect(action.state, PendingActionState.cancelled);
    expect(action.cancelReason, PendingCancelReason.requiresNetwork);
    expect(interactions.attempted, isTrue);
  });
}

final class _FakeHub implements ChatApi {
  _FakeHub(this.interactions);

  final InteractionsStore interactions;

  @override
  InteractionsStore get broker => interactions;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

/// Брокер, чей запрос падает до сервера, как при пропавшей сети.
final class _OfflineInteractions implements InteractionsStore {
  _OfflineInteractions(this.cards);

  final List<ApprovalRequest> cards;
  var attempted = false;

  @override
  List<ApprovalRequest> pendingApprovals(String chatId) => cards;

  @override
  Future<void> resolveApproval(
    String requestId,
    ApprovalDecision decision,
  ) async {
    attempted = true;
    throw http.ClientException('offline');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('InteractionsStore is not used in this test');
}
