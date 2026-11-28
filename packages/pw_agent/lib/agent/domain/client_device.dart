import 'package:characters/characters.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Долгоживущая запись устройства, известного агенту.
///
/// Это не сессия и не токен доступа: одна установка может открыть несколько
/// окон, а после перезапуска сервера сессии исчезают, тогда как устройство
/// остаётся в реестре с именем и последней активностью. Ключ — [id]:
/// стабильный `clientId`, а для старых клиентов без него — отпечаток
/// `deviceId`.
final class ClientDevice {
  const ClientDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.app,
    required this.appVersion,
    required this.firstSeenAt,
    required this.lastSeenAt,
    this.nameCustom = false,
    this.capabilities,
  });

  /// `clientId` установки или запасной `deviceId`.
  final String id;

  /// Имя, которое видит пользователь.
  final String name;

  /// Имя изменено пользователем и не должно затираться заголовком клиента.
  final bool nameCustom;

  final String platform;
  final String app;
  final String appVersion;

  /// Когда устройство впервые появилось в реестре.
  final DateTime firstSeenAt;

  /// Последняя известная активность. Для устройства в сети сервер берёт
  /// максимум из этой отметки и живых сессий.
  final DateTime lastSeenAt;

  /// Последний присланный манифест возможностей.
  ///
  /// `null` — старый клиент или запись, созданная до появления манифеста.
  /// Хранится, чтобы адресный push учитывал возможности даже тогда, когда у
  /// устройства нет живой сессии. Это описание интерфейса, а не доверие.
  final DeviceCapabilities? capabilities;

  /// Копия записи с изменёнными полями.
  ///
  /// [capabilities] нельзя сбросить в `null`: манифест обновляется только
  /// новым рукопожатием, а старый клиент не должен стирать последний известный
  /// набор.
  ClientDevice copyWith({
    String? id,
    String? name,
    bool? nameCustom,
    String? platform,
    String? app,
    String? appVersion,
    DateTime? firstSeenAt,
    DateTime? lastSeenAt,
    DeviceCapabilities? capabilities,
  }) => ClientDevice(
    id: id ?? this.id,
    name: name ?? this.name,
    nameCustom: nameCustom ?? this.nameCustom,
    platform: platform ?? this.platform,
    app: app ?? this.app,
    appVersion: appVersion ?? this.appVersion,
    firstSeenAt: firstSeenAt ?? this.firstSeenAt,
    lastSeenAt: lastSeenAt ?? this.lastSeenAt,
    capabilities: capabilities ?? this.capabilities,
  );

  /// Предел длины имени. Ограничение защищает заголовки, журнал и интерфейс
  /// от случайно огромного значения; человеку хватает заметно меньше.
  static const maxNameLength = 64;

  /// Подпись устройства, если пользователь имя не задал.
  ///
  /// Приложение и платформа дают узнаваемую строку даже у нового клиента.
  /// Пустая строка означает, что клиент не прислал вообще ничего.
  static String fallbackName({required String app, required String platform}) {
    final parts = [
      if (app.trim().isNotEmpty) app.trim(),
      if (platform.trim().isNotEmpty) platform.trim(),
    ];
    return parts.join(' · ');
  }

  /// Убирает управляющие символы и лишние пробелы, не ограничивая длину.
  ///
  /// Управляющие символы не должны попадать в заголовки, журнал и подписи:
  /// перевод строки ломает однострочную подпись, а NUL не переживает JSON и
  /// заголовки одинаково плохо. Длину проверяет вызывающая сторона: для
  /// пользовательского действия превышение — ошибка, для недоверенного
  /// заголовка — повод обрезать.
  static String normalizeName(String value) =>
      value.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim();

  /// Приводит недоверенное имя к безопасному виду с ограничением длины.
  ///
  /// Используется для `X-Client-Name`: клиент может прислать что угодно, а
  /// подпись устройства должна остаться короткой. Пользовательский ввод через
  /// `PATCH` проверяется строже и не обрезается молча.
  ///
  /// Пустая строка допустима только как «пользователь ещё не назвал
  /// устройство»: репозиторий подставит [fallbackName].
  static String sanitizeName(String value) {
    final normalized = normalizeName(value);
    final characters = normalized.characters;
    if (characters.length <= maxNameLength) return normalized;
    return characters.take(maxNameLength).toString().trim();
  }

  /// Проблема пользовательского имени или null, если имя допустимо.
  ///
  /// Пустое имя и превышение длины — разные ошибки: интерфейсу нужно
  /// объяснить, что именно исправить. Слишком длинное имя не обрезается
  /// молча, иначе человек не понимает, почему подпись изменилась.
  static ClientDeviceNameProblem? validateName(String value) {
    final normalized = normalizeName(value);
    if (normalized.isEmpty) return ClientDeviceNameProblem.empty;
    if (normalized.characters.length > maxNameLength) {
      return ClientDeviceNameProblem.tooLong;
    }
    return null;
  }
}

/// Причина, по которой имя устройства не принято.
enum ClientDeviceNameProblem {
  /// После удаления пробелов и управляющих символов имени не осталось.
  empty,

  /// Имя длиннее [ClientDevice.maxNameLength].
  tooLong,
}
