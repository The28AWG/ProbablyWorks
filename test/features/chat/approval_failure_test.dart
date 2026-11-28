import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Отклонённое решение не должно теряться в необработанном future: карточка
/// остаётся, а причина (например, недоверенное устройство) видна в чате.
void main() {
  test('a rejected approval keeps the card and reports the reason', () async {
    const request = ApprovalRequest(
      id: 'ap1',
      chatId: 'c1',
      toolName: 'run_command',
      summary: 'rm -rf build',
      reason: 'ask',
      risk: ApprovalRisk.destructive,
      requiresTrustedDevice: true,
    );
    final interactions = _FailingInteractions(request);
    final bloc = ChatBloc(
      _FakeHub(interactions),
      LiveOutputBus(),
      ChatDraftStore.unbound(),
      initialState: const ChatState(chatId: 'c1', approvals: [request]),
    );
    addTearDown(bloc.close);

    final updated = bloc.stream.firstWhere((state) => state.failure != null);
    bloc.add(const ChatApprovalAnswered('ap1', ApprovalDecision.allowOnce()));

    final state = await updated;
    expect(state.failure, contains('trusted device'));
    expect(state.approvals, [request]);
    expect(interactions.attempted, isTrue);
  });
}

/// Хаб, которому нужен только брокер: блок сообщает решение через него.
final class _FakeHub implements ChatApi {
  _FakeHub(this.broker);

  @override
  final InteractionsStore broker;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

/// Брокер, чьё решение сервер отклоняет, как на недоверенном устройстве.
final class _FailingInteractions implements InteractionsStore {
  _FailingInteractions(this.request);

  final ApprovalRequest request;
  var attempted = false;

  @override
  Future<void> resolveApproval(
    String requestId,
    ApprovalDecision decision,
  ) async {
    attempted = true;
    throw const AgentApiException(
      403,
      'approval_requires_trusted_device',
      'destructive actions can be approved from a trusted device only',
    );
  }

  @override
  List<ApprovalRequest> pendingApprovals(String chatId) => [request];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('InteractionsStore is not used in this test');
}
