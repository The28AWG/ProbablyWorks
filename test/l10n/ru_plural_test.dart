import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/l10n/generated/app_localizations_ru.dart';

/// Русские формы множественного числа: `one` — это не только 1, но и 21, 101, 181.
/// Заголовок журнала должен подставлять число, иначе группа из 181 шага выглядит как «1 шаг».
void main() {
  final l10n = AppLocalizationsRu();

  test('steps group header keeps the number in every plural form', () {
    expect(l10n.stepsGroupDone(1), '1 шаг');
    expect(l10n.stepsGroupDone(2), '2 шага');
    expect(l10n.stepsGroupDone(5), '5 шагов');
    expect(l10n.stepsGroupDone(11), '11 шагов');
    expect(l10n.stepsGroupDone(21), '21 шаг');
    expect(l10n.stepsGroupDone(101), '101 шаг');
    expect(l10n.stepsGroupDone(181), '181 шаг');
  });
}
