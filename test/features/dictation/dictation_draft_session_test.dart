import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/dictation/domain/dictation_draft_session.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';

DictationEditResult _result(
  String text, {
  String id = 'd1',
  bool changed = true,
}) => DictationEditResult(
  text: text,
  changed: changed,
  decision: DictationDecision(
    id: id,
    rawText: 'raw',
    kind: changed ? DictationEditKind.edit : DictationEditKind.noop,
    status: DictationEditStatus.applied,
    createdAt: DateTime.utc(2026, 12, 6),
  ),
);

void main() {
  test('records edits and returns the previous draft', () {
    final session = DictationDraftSession.start('Привет')
        .record(_result('Привет, мир'));

    expect(session.text, 'Привет, мир');
    expect(session.previousText, 'Привет');
    expect(session.canUndo, isTrue);
    expect(session.canRedo, isFalse);
    expect(session.decisions.single.id, 'd1');
  });

  test('undo marks the edit as undone and keeps it in history', () {
    final edited = DictationDraftSession.start('Привет')
        .record(_result('Привет, мир'));

    final undone = edited.undo('отмени');

    expect(undone, isNotNull);
    expect(undone!.text, 'Привет');
    expect(undone.decisions.first.status, DictationEditStatus.undone);
    expect(undone.decisions.last.kind, DictationEditKind.undo);
    expect(undone.canUndo, isFalse);
    expect(undone.canRedo, isTrue);
  });

  test('redo restores the undone edit', () {
    final undone = DictationDraftSession.start('Привет')
        .record(_result('Привет, мир'))
        .undo('отмени');

    final redone = undone!.redo('верни обратно');

    expect(redone, isNotNull);
    expect(redone!.text, 'Привет, мир');
    expect(redone.decisions.first.status, DictationEditStatus.applied);
    expect(redone.decisions.last.kind, DictationEditKind.redo);
    expect(redone.canUndo, isTrue);
    expect(redone.canRedo, isFalse);
  });

  test('a no-op decision does not create an undo step', () {
    final session = DictationDraftSession.start('Привет')
        .record(_result('Привет', id: 'n1', changed: false));

    expect(session.text, 'Привет');
    expect(session.canUndo, isFalse);
    expect(session.decisions.single.id, 'n1');
  });

  test('a new edit clears redo', () {
    final session = DictationDraftSession.start('Привет')
        .record(_result('Привет, мир'))
        .undo('отмени')!
        .record(_result('Привет, лето', id: 'd2'));

    expect(session.text, 'Привет, лето');
    expect(session.canRedo, isFalse);
  });

  test(
    'rebasing on an external draft clears undo/redo but keeps decisions',
    () {
      final edited = DictationDraftSession.start('Привет')
          .record(_result('Привет, мир'));

      final rebased = edited.rebased('Привет, мир!');

      expect(rebased.text, 'Привет, мир!');
      expect(rebased.canUndo, isFalse);
      expect(rebased.canRedo, isFalse);
      expect(rebased.decisions.single.id, 'd1');
    },
  );
}
