/// Стратегия вызова отдельной decide-модели для маршрутизации Auto.
///
/// Решение принимает модель с поддержкой Decisions API. Без настроенной
/// decide-модели все режимы работают как [off]: остаётся детерминированная
/// оценка сложности.
enum AutoModelDecideMode {
  /// Decide-модель не вызывается.
  off,

  /// Decide-модель нужна только для пограничных запросов, где детерминированная
  /// оценка близка к порогу.
  balanced,

  /// Decide-модель спрашивается на каждом ходе Auto.
  generous;

  /// Разбор значения из настроек. Неизвестное значение — [off].
  static AutoModelDecideMode parse(String? raw) => switch (raw) {
    'balanced' => balanced,
    'generous' => generous,
    _ => off,
  };

  /// Значение для [SettingsRepository.keyAutoModelDecideMode].
  String get settingValue => name;
}
