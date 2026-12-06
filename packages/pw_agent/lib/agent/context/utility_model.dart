import 'package:pw_agent/core/data/settings_repository.dart';

/// Выбирает модель для служебных проходов: сжатие истории и память проекта.
///
/// Цепочка: модель памяти → модель заголовков → [fallback]. Явно выбранная
/// модель основной роли имеет приоритет: если [fallback] совпадает с
/// настроенной служебной моделью, возвращается именно она. Неизвестная
/// каталогу модель пропускается, если передан [isKnown]; иначе проверка
/// остаётся на вызывающей стороне.
///
/// Возвращает id модели или [fallback], если ничего не настроено.
Future<String?> resolveUtilityModel({
  required SettingsRepository settings,
  required String? fallback,
  bool Function(String model)? isKnown,
}) async {
  for (final key in const [
    SettingsRepository.keyMemoryModel,
    SettingsRepository.keyTitleModel,
  ]) {
    final configured = await settings.read(key);
    if (configured == null || configured.isEmpty) continue;
    if (configured == fallback) return configured;
    if (isKnown == null || isKnown(configured)) return configured;
  }
  return fallback;
}

/// Выбирает модель редактора диктовки без рук.
///
/// Сначала проверяется отдельная модель диктовки, чтобы редактор можно было
/// направить на дешёвую или локальную модель, не меняя выбор памяти и
/// заголовков. Если ключ пуст, используется та же служебная цепочка, что у
/// памяти: [resolveUtilityModel].
///
/// Возвращает id модели или [fallback], если ничего не настроено.
Future<String?> resolveDictationModel({
  required SettingsRepository settings,
  required String? fallback,
  bool Function(String model)? isKnown,
}) async {
  final configured = await settings.read(SettingsRepository.keyDictationModel);
  if (configured != null && configured.isNotEmpty) {
    if (configured == fallback || isKnown == null || isKnown(configured)) {
      return configured;
    }
  }
  return resolveUtilityModel(
    settings: settings,
    fallback: fallback,
    isKnown: isKnown,
  );
}
