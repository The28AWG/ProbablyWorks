import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/dictation/domain/dictation_command.dart';

void main() {
  test('recognizes short undo phrases', () {
    for (final text in [
      'отмени',
      'Отмени это.',
      'эээ отмени',
      'верни как было',
      'undo',
    ]) {
      expect(parseDictationCommand(text), DictationCommand.undo, reason: text);
    }
  });

  test('recognizes short redo phrases', () {
    for (final text in ['верни обратно', 'повтори правку', 'redo']) {
      expect(parseDictationCommand(text), DictationCommand.redo, reason: text);
    }
  });

  test('does not treat a sentence as a command', () {
    expect(
      parseDictationCommand('отмени подписку в настройках приложения'),
      isNull,
    );
    expect(parseDictationCommand('нет, это была летняя пора'), isNull);
  });
}
