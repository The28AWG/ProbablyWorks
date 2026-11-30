import 'dart:async';

import 'package:pw_agent/agent/domain/action_origin.dart';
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

  test('resolutions keep the action and its device origin', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);
    final origin = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 's1',
      deviceKey: 'mac',
      clientId: 'mac',
      deviceName: 'Work Mac',
      at: DateTime.utc(2026, 11, 30, 14, 32),
    );

    final pending = broker.requestApproval(approval('a1'));
    broker.resolveApproval(
      'a1',
      const ApprovalDecision.deny(reason: 'not now'),
      origin: origin,
    );
    await pending;
    await Future<void>.delayed(Duration.zero);

    final resolved = resolutions.single as ApprovalResolved;
    expect(resolved.action, ApprovalAction.deny);
    expect(resolved.origin, origin);
  });

  test('cancelChat signs every closed card with the stop origin', () async {
    final resolutions = <InteractionResolution>[];
    final sub = broker.resolutions.listen(resolutions.add);
    addTearDown(sub.cancel);
    final origin = ActionOrigin(
      actor: ActionActor.user,
      deviceKey: 'phone',
      deviceName: 'iPhone',
      at: DateTime.utc(2026, 11, 30, 14, 32),
    );

    broker
      ..requestApproval(approval('a1'))
      ..askUser('chat', 'q1', 'continue?')
      ..cancelChat('chat', origin: origin);
    await Future<void>.delayed(Duration.zero);

    expect(resolutions, hasLength(2));
    for (final resolution in resolutions) {
      expect(resolution.origin, origin);
    }
    expect(
      resolutions.whereType<ApprovalResolved>().single.action,
      ApprovalAction.deny,
    );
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

  test('saves an answer draft with revision and author', () async {
    final changes = <InteractionDraftChange>[];
    final sub = broker.draftChanges.listen(changes.add);
    addTearDown(sub.cancel);

    broker.askUser('chat', 'q1', 'continue?');
    final result = broker.saveQuestionDraft(
      'q1',
      'yes, but first',
      author: const InteractionDraftAuthor(
        sessionId: 's1',
        clientId: 'install-1',
        deviceName: 'iPhone',
      ),
    );

    expect(result, isA<InteractionDraftSaved>());
    final draft = (result as InteractionDraftSaved).draft;
    expect(draft.text, 'yes, but first');
    expect(draft.revision, 1);
    expect(draft.authorDeviceName, 'iPhone');
    expect(
      broker.pendingQuestion('q1')?.answerDraft.authorClientId,
      'install-1',
    );
    await Future<void>.delayed(Duration.zero);
    expect(changes, hasLength(1));
    expect(changes.single.kind, InteractionDraftKind.question);
    expect(changes.single.cardId, 'q1');
    expect(changes.single.draft.text, 'yes, but first');
  });

  test('a stale answer draft revision is rejected', () {
    broker
      ..askUser('chat', 'q1', 'continue?')
      ..saveQuestionDraft('q1', 'first');

    final stale = broker.saveQuestionDraft('q1', 'second', expectedRevision: 0);
    expect(stale, isA<InteractionDraftStale>());
    expect((stale as InteractionDraftStale).current.text, 'first');
    expect(broker.pendingQuestion('q1')?.answerDraft.text, 'first');
  });

  test('a draft for a closed card is missing, not an error', () {
    expect(
      broker.saveQuestionDraft('closed', 'text'),
      isA<InteractionDraftMissing>(),
    );
    expect(
      broker.saveApprovalDraft('closed', 'reason'),
      isA<InteractionDraftMissing>(),
    );
  });

  test('reopening a card keeps its answer draft', () {
    broker
      ..askUser('chat', 'q1', 'continue?')
      ..saveQuestionDraft('q1', 'in progress')
      ..askUser('chat', 'q1', 'continue?');

    expect(broker.pendingQuestion('q1')?.answerDraft.text, 'in progress');
  });

  test('saves an approval deny-reason draft', () {
    broker.requestApproval(approval('a1'));
    final result = broker.saveApprovalDraft('a1', 'not now');

    expect(result, isA<InteractionDraftSaved>());
    expect(broker.pendingApproval('a1')?.answerDraft.text, 'not now');
    expect((result as InteractionDraftSaved).draft.revision, 1);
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
