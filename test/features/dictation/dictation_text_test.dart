import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/dictation/presentation/dictation_text.dart';

void main() {
  test('inserts at the cursor and separates words', () {
    final controller = TextEditingController(text: 'hello')
      ..selection = const TextSelection.collapsed(offset: 5);

    insertDictatedText(controller, ' world ');

    expect(controller.text, 'hello world');
    expect(controller.selection.baseOffset, 'hello world'.length);
  });

  test('replaces the selected text', () {
    final controller = TextEditingController(text: 'hello old friend')
      ..selection = const TextSelection(baseOffset: 6, extentOffset: 9);

    insertDictatedText(controller, 'new');

    expect(controller.text, 'hello new friend');
  });

  test(
    'does not add spaces before punctuation or after an opening bracket',
    () {
      final first = TextEditingController(text: '(say')
        ..selection = const TextSelection.collapsed(offset: 4);
      insertDictatedText(first, 'hello');
      expect(first.text, '(say hello');

      final second = TextEditingController(text: 'hello ')
        ..selection = const TextSelection.collapsed(offset: 6);
      insertDictatedText(second, 'world');
      expect(second.text, 'hello world');
    },
  );

  test('ignores empty transcripts', () {
    final controller = TextEditingController(text: 'text')
      ..selection = const TextSelection.collapsed(offset: 4);

    insertDictatedText(controller, '   ');

    expect(controller.text, 'text');
  });
}
