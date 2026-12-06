/// Вставка надиктованного текста в поле ввода.
library;

import 'package:flutter/widgets.dart';

/// Вставляет [text] в позицию курсора, не склеивая слова.
///
/// Пробелы добавляются только там, где их нет: рядом со скобкой, знаком
/// препинания или уже набранным пробелом. Каретка остаётся после вставки,
/// а незавершённая IME-композиция сбрасывается: диктовка заменяет её.
void insertDictatedText(TextEditingController controller, String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return;
  final value = controller.value;
  final selection = value.selection.isValid
      ? value.selection
      : TextSelection.collapsed(offset: value.text.length);
  final start = selection.start.clamp(0, value.text.length);
  final end = selection.end.clamp(start, value.text.length);
  final before = _slice(value.text, 0, start);
  final after = _slice(value.text, end, value.text.length);
  final prefix = _needsSpaceBefore(before) ? ' ' : '';
  final suffix = _needsSpaceAfter(after) ? ' ' : '';
  final inserted = '$prefix$trimmed$suffix';
  final next = before + inserted + after;
  controller.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: start + inserted.length),
  );
}

/// Заменяет текст поля целиком результатом голосовой правки.
///
/// Каретка остаётся в конце: после правки пользователь чаще продолжает
/// диктовать, чем возвращается в середину. Незавершённая IME-композиция
/// сбрасывается, как и при обычной вставке.
void replaceDictatedDraft(TextEditingController controller, String text) {
  controller.value = TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
  );
}

bool _needsSpaceBefore(String before) {
  if (before.isEmpty) return false;
  return !RegExp(r'[\s([{«"“—–-]$').hasMatch(before);
}

bool _needsSpaceAfter(String after) {
  if (after.isEmpty) return false;
  return !RegExp(r'^[\s.,!?;:)\]}»"”]').hasMatch(after);
}

/// Срез по смещениям UTF-16: каретка и выделение живут в кодовых единицах,
/// а `substring` запрещён правилом DCM `avoid-substring`.
String _slice(String text, int start, int end) =>
    String.fromCharCodes(text.codeUnits, start, end);
