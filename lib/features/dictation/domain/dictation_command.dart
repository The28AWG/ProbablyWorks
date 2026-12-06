/// Распознавание коротких голосовых команд отмены и повтора.
///
/// Отмена должна работать при плохой связи и не ждать модель. Поэтому
/// короткие однозначные фразы перехватываются на клиенте, а всё остальное
/// уходит в редактор. Длинная фраза со словом «отмени» внутри — это уже
/// текст, а не команда.
library;

/// Что сделать с историей правок без обращения к модели.
enum DictationCommand { undo, redo }

const _undoPhrases = {
  'отмени',
  'отмена',
  'отмени это',
  'отмени последнее',
  'отмени правку',
  'верни как было',
  'верни назад',
  'верни предыдущее',
  'верни предыдущий вариант',
  'верни предыдущую версию',
  'назад',
  'undo',
  'undo that',
  'revert',
  'rollback',
  'go back',
};

const _redoPhrases = {
  'верни обратно',
  'верни правку',
  'повтори',
  'повтори правку',
  'повтори последнее',
  'redo',
  'restore',
};

/// Возвращает команду, если [text] — короткая однозначная фраза.
///
/// Пунктуация и регистр не важны. Фраза длиннее пяти слов командой не
/// считается: пользователь может надиктовать предложение, в котором слово
/// «отмени» — часть содержания.
DictationCommand? parseDictationCommand(String text) {
  final normalized = text
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (normalized.isEmpty) return null;
  final words = normalized.split(' ');
  if (words.length > 5) return null;
  if (_undoPhrases.contains(normalized)) return DictationCommand.undo;
  if (_redoPhrases.contains(normalized)) return DictationCommand.redo;
  // Разговорные добавки не должны мешать короткой команде.
  const fillers = {'эээ', 'эм', 'ну', 'пожалуйста', 'пжлст', 'please'};
  final meaningful = [
    for (final word in words)
      if (!fillers.contains(word)) word,
  ].join(' ');
  if (meaningful.isEmpty || meaningful == normalized) return null;
  if (_undoPhrases.contains(meaningful)) return DictationCommand.undo;
  if (_redoPhrases.contains(meaningful)) return DictationCommand.redo;
  return null;
}
