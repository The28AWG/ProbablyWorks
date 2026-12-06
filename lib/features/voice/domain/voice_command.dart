/// Разбор короткой голосовой команды для пульта с телефона.
///
/// Пульт — узкая поверхность, а не второй полноценный клиент. Поэтому набор
/// команд закрыт и разбирается локально, без модели: распознанный текст не
/// должен превращаться в скрытый канал подтверждения. Любая фраза без
/// ведущего слова «пульт» / «remote» не выполняется, чтобы случайная речь рядом
/// с микрофоном не остановила ход и не подтвердила действие.
library;

import 'package:characters/characters.dart';

/// Что пользователь попросил сделать голосом.
enum VoiceCommandKind {
  /// Короткий отчёт о том, что сейчас делает агент.
  status,

  /// Подсказка о доступных командах.
  help,

  /// Остановить ход в выбранном чате.
  stop,

  /// Поставить ход на паузу на границе шага.
  pause,

  /// Продолжить приостановленный ход.
  resume,

  /// Подготовить подтверждение карточки. Само решение принимает экран.
  approve,

  /// Отклонить ожидающую карточку.
  decline,

  /// Добавить текст в черновик выбранного чата.
  dictate,
}

/// Почему фразу не удалось превратить в команду.
enum VoiceCommandProblem {
  /// Фраза пустая или состоит из одного ведущего слова.
  empty,

  /// Нет ведущего слова: действие не выполняется.
  missingWakeWord,

  /// Ведущее слово есть, но команда не распознана.
  unknown,
}

/// Разобранная команда.
final class VoiceCommand {
  const VoiceCommand({required this.kind, this.text});

  final VoiceCommandKind kind;

  /// Текст для [VoiceCommandKind.dictate]. Для остальных команд `null`.
  final String? text;
}

/// Результат разбора: команда либо причина отказа.
final class VoiceCommandResult {
  const VoiceCommandResult.command(VoiceCommand this.command) : problem = null;

  const VoiceCommandResult.problem(VoiceCommandProblem this.problem)
    : command = null;

  final VoiceCommand? command;
  final VoiceCommandProblem? problem;

  bool get isCommand => command != null;
}

/// Ведущие слова пульта. Длинные формы проверяются первыми.
///
/// Это не полноценный wake word с отдельной моделью: клиент уже слушает только
/// после нажатия микрофона, а ведущее слово отделяет намеренную команду от
/// случайного «стоп» в комнате.
const _wakeWords = ['голосовой пульт', 'voice remote', 'пульт', 'remote'];

/// Вежливые вставки, которые не меняют смысл команды.
const _fillers = ['пожалуйста', 'please'];

/// Приводит распознанный текст к сравнимому виду.
///
/// Регистр, `ё`, пунктуация и лишние пробелы не должны влиять на команду:
/// распознаватель расставляет их сам и по-разному в разных моделях.
String normalizeVoiceText(String input) {
  var text = input.toLowerCase().replaceAll('ё', 'е');
  // Апостроф в английском пишется внутри слова: «what's» — это одно слово
  // «whats», а не два. Остальная пунктуация становится границей слов.
  text = text.replaceAll(RegExp("['’]"), '');
  // Оставляем буквы и цифры: дефис и подчёркивание нужны для имён файлов,
  // но команды от них не зависят. `@` сохраняем, если пользователь диктует
  // упоминание в черновик.
  text = text.replaceAll(RegExp(r'[^\p{L}\p{N}@._/-]+', unicode: true), ' ');
  return text.replaceAll(RegExp(r'\s+'), ' ').trim();
}

/// Разбирает распознанную фразу в команду.
///
/// Возвращает [VoiceCommandProblem.missingWakeWord], если фраза не начинается
/// с ведущего слова: пульт не должен реагировать на обрывок разговора.
VoiceCommandResult parseVoiceCommand(String transcript) {
  final original = transcript.trim();
  final normalized = normalizeVoiceText(original);
  if (normalized.isEmpty) {
    return const VoiceCommandResult.problem(VoiceCommandProblem.empty);
  }
  final withoutWake = _stripWakeWord(normalized);
  if (withoutWake == null) {
    return const VoiceCommandResult.problem(
      VoiceCommandProblem.missingWakeWord,
    );
  }
  final filler = _stripFillers(withoutWake.text);
  final body = filler.text;
  if (body.isEmpty) {
    return const VoiceCommandResult.problem(VoiceCommandProblem.empty);
  }

  if (_matchesPhrase(body, const [
    'что делаешь',
    'что делает',
    'что делает агент',
    'что происходит',
    'как дела',
    'статус',
    'what are you doing',
    'what is the agent doing',
    'whats happening',
    'what is happening',
    'status',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.status),
    );
  }
  if (_matchesPhrase(body, const [
    'помощь',
    'команды',
    'что ты умеешь',
    'help',
    'commands',
    'what can you do',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.help),
    );
  }
  if (_matchesPhrase(body, const [
    'стоп',
    'останови',
    'остановить',
    'остановись',
    'останови агента',
    'stop',
    'halt',
    'stop the agent',
    'stop agent',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.stop),
    );
  }
  if (_matchesPhrase(body, const [
    'пауза',
    'поставь на паузу',
    'приостанови',
    'pause',
    'hold',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.pause),
    );
  }
  if (_matchesPhrase(body, const [
    'продолжи',
    'продолжай',
    'возобнови',
    'сними с паузы',
    'resume',
    'continue',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.resume),
    );
  }
  if (_matchesPhrase(body, const [
    'подтверди',
    'подтверждаю',
    'разреши',
    'approve',
    'confirm',
    'allow',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.approve),
    );
  }
  if (_matchesPhrase(body, const [
    'отклони',
    'откажись',
    'откажи',
    'запрети',
    'decline',
    'reject',
    'deny',
  ])) {
    return const VoiceCommandResult.command(
      VoiceCommand(kind: VoiceCommandKind.decline),
    );
  }

  final dictated = _stripPrefix(body, const [
    'продиктуй',
    'надиктуй',
    'запиши в чат',
    'запиши',
    'добавь в черновик',
    'добавь в чат',
    'напиши в чат',
    'напиши',
    'скажи в чат',
    'dictate',
    'add to draft',
    'write in chat',
    'write',
    'type',
  ]);
  if (dictated != null) {
    // Текст для черновика берётся из исходной фразы, а не из нормализованной:
    // регистр, запятые и вопросительные знаки — часть диктовки. Пропускаем
    // ровно столько слов, сколько заняли ведущее слово, вежливая вставка и
    // команда.
    final skip = withoutWake.words + filler.words + dictated.words;
    return VoiceCommandResult.command(
      VoiceCommand(
        kind: VoiceCommandKind.dictate,
        text: _tailFromOriginal(original, skip),
      ),
    );
  }

  return const VoiceCommandResult.problem(VoiceCommandProblem.unknown);
}

/// Убирает ведущее слово и возвращает остаток; `null` — слова нет.
({String text, int words})? _stripWakeWord(String text) {
  for (final wake in _wakeWords) {
    final words = _wordCount(wake);
    if (text == wake) return (text: '', words: words);
    if (text.startsWith('$wake ')) {
      return (text: _afterWordPrefix(text, wake), words: words);
    }
  }
  return null;
}

/// Убирает вежливые вставки в начале фразы.
({String text, int words}) _stripFillers(String text) {
  var body = text;
  var words = 0;
  var changed = true;
  while (changed) {
    changed = false;
    for (final filler in _fillers) {
      if (body == filler) {
        return (text: '', words: words + _wordCount(filler));
      }
      if (body.startsWith('$filler ')) {
        body = _afterWordPrefix(body, filler);
        words += _wordCount(filler);
        changed = true;
      }
    }
  }
  return (text: body, words: words);
}

/// Сколько слов в нормализованной фразе.
int _wordCount(String value) => value.split(' ').length;

/// Хвост исходной фразы после [skipWords] нормализованных слов.
///
/// Нормализация выбрасывает пунктуацию и меняет регистр, поэтому просто
/// отрезать префикс нельзя: в черновик попал бы текст без заглавных букв и
/// запятых. Ищем начало нужного слова в исходной строке, пропуская токены,
/// которые после нормализации исчезли (например, отдельное тире).
String _tailFromOriginal(String original, int skipWords) {
  var seen = 0;
  for (final match in RegExp(r'[^\s]+', unicode: true).allMatches(original)) {
    final token = match.group(0)!;
    final normalized = normalizeVoiceText(token);
    if (normalized.isEmpty) continue;
    for (final _ in normalized.split(' ')) {
      if (seen == skipWords) {
        return _fromCodeUnit(original, match.start).trim();
      }
      seen++;
    }
  }
  return '';
}

/// Остаток строки после известного префикса и пробела.
///
/// `characters` не даёт разрезать эмодзи или составной символ пополам, в
/// отличие от `substring` по код-юнитам.
String _afterWordPrefix(String text, String prefix) =>
    text.characters.skip(prefix.characters.length + 1).string.trim();

/// Часть строки, начинающаяся с код-юнита [offset].
///
/// Смещение приходит из регулярного выражения и всегда стоит на границе
/// слова, то есть на границе графем. Функция переводит код-юниты в индексы
/// `characters`, чтобы не разрезать составной символ.
String _fromCodeUnit(String text, int offset) {
  var units = 0;
  var index = 0;
  for (final char in text.characters) {
    if (units >= offset) break;
    units += char.length;
    index++;
  }
  return text.characters.skip(index).string;
}

/// Совпадает ли фраза с одним из вариантов целиком.
///
/// Сравнение по словам, а не по подстроке: «остановка» не должна превращаться
/// в «стоп», а «пауза» в конце длинного предложения — в команду.
bool _matchesPhrase(String text, List<String> phrases) {
  for (final phrase in phrases) {
    if (text == phrase || text.startsWith('$phrase ')) return true;
  }
  return false;
}

/// Отрезает один из префиксов и возвращает остаток.
///
/// Префикс обязан быть отдельным словом или фразой; иначе «напиши» совпало бы
/// с «напишичто-то». Хвост после префикса может быть пустым: пульт попросит
/// повторить текст, а не выполнит действие вслепую.
({String text, int words})? _stripPrefix(String text, List<String> prefixes) {
  for (final prefix in prefixes) {
    final words = _wordCount(prefix);
    if (text == prefix) return (text: '', words: words);
    if (text.startsWith('$prefix ')) {
      return (text: _afterWordPrefix(text, prefix), words: words);
    }
  }
  return null;
}
