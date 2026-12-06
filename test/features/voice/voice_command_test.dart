import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/voice/domain/voice_command.dart';

void main() {
  group('normalizeVoiceText', () {
    test('lowercases, folds ё and removes punctuation', () {
      expect(
        normalizeVoiceText('  Пульт, ОСТАНОВИ!  Ёлка  '),
        'пульт останови елка',
      );
    });

    test('keeps mention-like characters for dictation', () {
      expect(
        normalizeVoiceText('Пульт, продиктуй @lib/main.dart'),
        'пульт продиктуй @lib/main.dart',
      );
    });
  });

  group('parseVoiceCommand', () {
    VoiceCommand commandOf(String text) {
      final result = parseVoiceCommand(text);
      expect(result.command, isNotNull, reason: text);
      return result.command!;
    }

    VoiceCommandProblem problemOf(String text) {
      final result = parseVoiceCommand(text);
      expect(result.problem, isNotNull, reason: text);
      return result.problem!;
    }

    test('requires the wake word before any action', () {
      expect(problemOf('останови'), VoiceCommandProblem.missingWakeWord);
      expect(problemOf('стоп'), VoiceCommandProblem.missingWakeWord);
    });

    test('parses status in Russian and English', () {
      expect(commandOf('Пульт, что делаешь').kind, VoiceCommandKind.status);
      expect(
        commandOf('Голосовой пульт, статус').kind,
        VoiceCommandKind.status,
      );
      expect(
        commandOf("Remote, what's happening").kind,
        VoiceCommandKind.status,
      );
      expect(commandOf('voice remote status').kind, VoiceCommandKind.status);
    });

    test('parses safe control commands', () {
      expect(commandOf('Пульт, останови агента').kind, VoiceCommandKind.stop);
      expect(commandOf('Пульт, стоп').kind, VoiceCommandKind.stop);
      expect(commandOf('remote, stop').kind, VoiceCommandKind.stop);
      expect(commandOf('Пульт, поставь на паузу').kind, VoiceCommandKind.pause);
      expect(commandOf('remote pause').kind, VoiceCommandKind.pause);
      expect(commandOf('Пульт, продолжи').kind, VoiceCommandKind.resume);
      expect(commandOf('remote, continue').kind, VoiceCommandKind.resume);
    });

    test('parses approval and refusal without granting by itself', () {
      expect(commandOf('Пульт, подтверди').kind, VoiceCommandKind.approve);
      expect(commandOf('remote, approve').kind, VoiceCommandKind.approve);
      expect(commandOf('Пульт, отклони').kind, VoiceCommandKind.decline);
      expect(commandOf('remote, reject').kind, VoiceCommandKind.decline);
    });

    test('extracts dictated text and keeps it empty when missing', () {
      final command = commandOf('Пульт, продиктуй: Однажды в зимнюю пору');
      expect(command.kind, VoiceCommandKind.dictate);
      expect(command.text, 'Однажды в зимнюю пору');

      final empty = commandOf('Пульт, продиктуй');
      expect(empty.kind, VoiceCommandKind.dictate);
      expect(empty.text, isEmpty);
    });

    test('accepts polite fillers after the wake word', () {
      expect(
        commandOf('Пульт, пожалуйста, останови').kind,
        VoiceCommandKind.stop,
      );
      expect(commandOf('remote please stop').kind, VoiceCommandKind.stop);
    });

    test('does not turn a longer word into a command', () {
      expect(problemOf('Пульт, остановка'), VoiceCommandProblem.unknown);
      expect(problemOf('Пульт, подтверждение'), VoiceCommandProblem.unknown);
      expect(problemOf('Пульт, паузальный режим'), VoiceCommandProblem.unknown);
    });

    test('reports empty and unknown phrases separately', () {
      expect(problemOf('   '), VoiceCommandProblem.empty);
      expect(problemOf('Пульт'), VoiceCommandProblem.empty);
      expect(problemOf('Пульт, сделай кофе'), VoiceCommandProblem.unknown);
    });

    test('help works in both languages', () {
      expect(commandOf('Пульт, помощь').kind, VoiceCommandKind.help);
      expect(commandOf('remote, commands').kind, VoiceCommandKind.help);
    });
  });
}
