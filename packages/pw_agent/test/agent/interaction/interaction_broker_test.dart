import 'dart:async';

import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:test/test.dart';

void main() {
  late InteractionBroker broker;

  setUp(() => broker = InteractionBroker());

  ApprovalRequest approval(String id) => ApprovalRequest(
    id: id,
    chatId: 'chat',
    toolName: 'run_command',
    summary: 'ls',
    reason: 'ask',
  );

  test('publishes a resolved approval once', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);

    final pending = broker.requestApproval(approval('a1'));
    broker.resolveApproval('a1', const ApprovalDecision.allowOnce());
    await pending;
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(1));
    expect(resolutions.single, isA<ApprovalResolved>());
    expect((resolutions.single as ApprovalResolved).requestId, 'a1');

    broker.resolveApproval('a1', const ApprovalDecision.allowOnce());
    await Future<void>.delayed(Duration.zero);
    expect(resolutions.length, 1);
  });

  test('publishes a resolved question and edit choice', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);

    final question = broker.askUser('chat', 'q1', 'continue?');
    broker.answer('q1', 'yes');
    await question;
    await Future<void>.delayed(Duration.zero);

    final request = EditFileChangesRequest(
      id: 'e1',
      chatId: 'chat',
      files: const [],
      shellMayHaveChangedFiles: false,
    );
    final edit = broker.requestEditFileChanges(request);
    broker.resolveEditFileChanges('e1', EditFileChangesChoice.cancel);
    await edit;
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(2));
    expect(resolutions.first, isA<QuestionResolved>());
    expect(resolutions[1], isA<EditFileChangesResolved>());
  });

  test('a repeated answer does not resolve or publish twice', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);

    final question = broker.askUser('chat', 'q1', 'continue?');
    broker.answer('q1', 'yes', answerId: 'inline:q1');
    expect(await question, 'yes');
    await Future<void>.delayed(Duration.zero);

    broker
      ..answer('q1', 'yes', answerId: 'inline:q1')
      ..answer('q1', 'no');
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(1));
    expect(resolutions.single, isA<QuestionResolved>());
  });

  test('a different action key does not answer a closed question', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);

    final question = broker.askUser('chat', 'q1', 'continue?');
    broker.answer('q1', 'yes', answerId: 'inline:q1');
    expect(await question, 'yes');
    await Future<void>.delayed(Duration.zero);

    broker.answer('q1', 'no', answerId: 'inline:q1-other');
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(1));
  });

  test('reopening a question allows a new answer', () async {
    final first = broker.askUser('chat', 'q1', 'continue?');
    broker.answer('q1', 'yes');
    expect(await first, 'yes');

    // Карточку показали снова (перезапуск или повторное открытие чата):
    // старый ответ не должен блокировать новый.
    final second = broker.askUser('chat', 'q1', 'continue?');
    broker.answer('q1', 'no');
    expect(await second, 'no');
  });

  test('cancelChat emits a resolution for every pending card', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);

    final a = broker.requestApproval(approval('a1'));
    final q = broker.askUser('chat', 'q1', 'continue?');
    broker.cancelChat('chat');
    await Future.wait([a, q]);
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(2));
    expect(broker.waitingChatIds, isEmpty);
  });

  test('pending approval keeps its risk for the server decision', () {
    broker.requestApproval(
      const ApprovalRequest(
        id: 'a-risk',
        chatId: 'chat',
        toolName: 'run_command',
        summary: 'rm -rf build',
        reason: 'ask',
        risk: ApprovalRisk.destructive,
      ),
    );

    expect(broker.pendingApproval('a-risk')?.risk, ApprovalRisk.destructive);
    expect(broker.pendingApproval('closed'), isNull);
  });

  test('pending card stores a destructive risk and reads the old format', () {
    const card = PendingCard(
      summary: 'rm -rf build',
      reason: 'ask',
      risk: ApprovalRisk.destructive,
    );
    expect(
      PendingCard.tryDecode(card.encode())?.risk,
      ApprovalRisk.destructive,
    );

    // Карточка до появления поля: уровень не выдумывается, его выведет
    // вызывающий код по имени инструмента.
    final legacy = PendingCard.tryDecode(
      '{"summary":"file.txt","reason":"ask"}',
    );
    expect(legacy?.risk, isNull);
    expect(ApprovalRisk.forTool('run_command'), ApprovalRisk.destructive);
    expect(ApprovalRisk.forTool('write_file'), ApprovalRisk.write);
  });
}
