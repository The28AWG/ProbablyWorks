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
    this.capabilitiesRevision = 0,
    this.approvalPolicy = DeviceApprovalPolicy.none,
    this.approvalPolicyRevision = 0,
    this.trusted = false,
    this.trustedAt,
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

  /// Монотонная ревизия манифеста устройства.
  ///
  /// Растёт при каждом принятом обновлении возможностей и переживает
  /// перезапуск вместе с записью. Ноль — манифест из старого рукопожатия или
  /// клиент без ревизий. По ней сервер отбрасывает запоздавшие обновления и
  /// сообщает клиенту, с какого значения продолжать после reload.
  final int capabilitiesRevision;

  /// Право устройства подтверждать решения по карточкам.
  ///
  /// Это серверная политика, а не манифест интерфейса и не производная от
  /// [trusted]: ключ устройства доказывает, что представление прошло
  /// сопряжение, но не даёт права на опасные действия. Ноль записей и старые
  /// клиенты получают [DeviceApprovalPolicy.none], пока сопряжение не выдаст
  /// `safe`.
  final DeviceApprovalPolicy approvalPolicy;

  /// Монотонная ревизия политики подтверждений.
  ///
  /// Отдельная от [capabilitiesRevision] и [trustedAt]: две формы настроек
  /// не должны затирать друг друга. Устаревшая ревизия в запросе на изменение
  /// не применяется, а сервер возвращает текущую.
  final int approvalPolicyRevision;

  /// Устройство прошло сопряжение и имеет собственный ключ-секрет.
  ///
  /// Сам секрет в реестре не хранится: только его SHA-256. Флаг означает, что
  /// устройство можно считать доверенным при рукопожатии и, в дальнейшем, при
  /// решениях по опасным действиям. Для старых записей — `false`.
  final bool trusted;

  /// Когда устройство последний раз успешно сопрягали. `null` — не сопряжено.
  final DateTime? trustedAt;

  /// Копия записи с изменёнными полями.
  ///
  /// [capabilities] нельзя сбросить в `null`: манифест приходит рукопожатием
  /// или отдельным обновлением, а старый клиент не должен стирать последний
  /// известный набор. [trustedAt] тоже не сбрасывается неявно: отзыв доверия
  /// выполняется отдельным методом репозитория. [approvalPolicy] меняется
  /// только явным методом, чтобы сопряжение или отзыв не оставляли старое
  /// право молча.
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
    int? capabilitiesRevision,
    DeviceApprovalPolicy? approvalPolicy,
    int? approvalPolicyRevision,
    bool? trusted,
    DateTime? trustedAt,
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
    capabilitiesRevision: capabilitiesRevision ?? this.capabilitiesRevision,
    approvalPolicy: approvalPolicy ?? this.approvalPolicy,
    approvalPolicyRevision:
        approvalPolicyRevision ?? this.approvalPolicyRevision,
    trusted: trusted ?? this.trusted,
    trustedAt: trustedAt ?? this.trustedAt,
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

/// Серверное право устройства подтверждать решения по карточкам.
///
/// Это не манифест интерфейса: `approvalActions` отвечает за то, умеет ли
/// экран показать кнопки, а политика — за то, что сервер разрешит. Устройство
/// с [none] видит статус и может отказать, но не подтверждает; [safe]
/// подтверждает `read`/`write`; [destructive] — ещё и команды, удаление и
/// перенос. Право нельзя вывести из [ClientDevice.trusted]: ключ доказывает
/// сопряжение, а не разрешение на опасные действия.
enum DeviceApprovalPolicy {
  /// Подтверждения недоступны: только просмотр статуса и отказ.
  none,

  /// Разрешены безопасные подтверждения: чтение и обычная запись.
  safe,

  /// Разрешены все подтверждения, включая destructive.
  destructive;

  /// Разбирает значение протокола. Неизвестное значение — [none], чтобы
  /// опечатка или старый клиент не получили больше прав.
  static DeviceApprovalPolicy parse(Object? value) => switch (value) {
    'safe' => DeviceApprovalPolicy.safe,
    'destructive' => DeviceApprovalPolicy.destructive,
    _ => DeviceApprovalPolicy.none,
  };

  /// Имя в JSON и поле снимка.
  String get wireName => name;

  /// Может ли устройство подтверждать обычные действия.
  bool get allowsApprovals => this != DeviceApprovalPolicy.none;

  /// Может ли устройство подтверждать destructive-действия.
  bool get allowsDestructiveApprovals =>
      this == DeviceApprovalPolicy.destructive;

  /// Сравнение прав: больше — шире.
  bool isAtLeast(DeviceApprovalPolicy other) => index >= other.index;
}

/// Политику подтверждений изменили из другого окна.
///
/// [currentRevision] — ревизия, которая уже лежит в хранилище. Сервер
/// возвращает её клиенту, чтобы тот перечитал снимок и повторил решение с
/// актуальным номером.
final class DeviceApprovalPolicyRevisionConflict implements Exception {
  const DeviceApprovalPolicyRevisionConflict(this.currentRevision);

  final int currentRevision;

  @override
  String toString() =>
      'DeviceApprovalPolicyRevisionConflict(currentRevision: $currentRevision)';
}

/// Общая настройка доверия устройств.
///
/// Когда [required] включено, рукопожатие без действующего ключа устройства
/// отклоняется. Ревизия растёт при каждом изменении, чтобы два окна не
/// перезаписывали решение друг друга молча.
final class DeviceTrustConfig {
  const DeviceTrustConfig({
    this.required = false,
    this.revision = 0,
    this.recoveryKeySet = false,
  });

  /// Требовать ли сопряжённое устройство для подключения.
  final bool required;

  /// Монотонная ревизия настройки.
  final int revision;

  /// Задан ли одноразовый ключ восстановления.
  ///
  /// Сам ключ в базе не хранится — только его хеш. Флаг нужен интерфейсу,
  /// чтобы предупредить, что калитка восстановления не настроена.
  final bool recoveryKeySet;

  /// Копия с изменёнными полями.
  DeviceTrustConfig copyWith({
    bool? required,
    int? revision,
    bool? recoveryKeySet,
  }) => DeviceTrustConfig(
    required: required ?? this.required,
    revision: revision ?? this.revision,
    recoveryKeySet: recoveryKeySet ?? this.recoveryKeySet,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeviceTrustConfig &&
          other.required == required &&
          other.revision == revision &&
          other.recoveryKeySet == recoveryKeySet;

  @override
  int get hashCode => Object.hash(required, revision, recoveryKeySet);
}

/// Настройку доверия изменили из другого окна.
///
/// [currentRevision] — ревизия, которая уже лежит в хранилище. Сервер
/// возвращает её клиенту, чтобы тот перечитал снимок и повторил решение с
/// актуальным номером.
final class DeviceTrustRevisionConflict implements Exception {
  const DeviceTrustRevisionConflict(this.currentRevision);

  final int currentRevision;

  @override
  String toString() =>
      'DeviceTrustRevisionConflict(currentRevision: $currentRevision)';
}
