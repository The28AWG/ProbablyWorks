import 'package:pw_agent/core/notify/app_notifier.dart';

/// Что устройство хочет получать во внешнем push-канале.
///
/// Политика живёт на агенте, а не на relay: relay — тупой транспорт и не
/// решает, кого будить. Значение относится к одному устройству, поэтому
/// телефон и рабочий десктоп могут иметь разные настройки.
enum DevicePushPolicy {
  /// Все события: завершения ходов, карточки, проблемы и дайджесты.
  all,

  /// Только то, что требует решения или сообщает о проблеме: подтверждения,
  /// вопросы, упавшие ходы, достигнутые лимиты и напоминания.
  decisions,

  /// Push на устройство выключен. Отзыв токена — отдельное действие: политика
  /// off оставляет регистрацию и позволяет включить уведомления позже.
  off;

  /// Разбирает значение из протокола. Неизвестное значение считается [off],
  /// чтобы опечатка не включала уведомления вопреки ожиданию.
  static DevicePushPolicy parse(Object? value) => switch (value) {
    'all' => DevicePushPolicy.all,
    'decisions' => DevicePushPolicy.decisions,
    _ => DevicePushPolicy.off,
  };

  /// Название значения в протоколе.
  String get wireName => name;

  /// Допускает ли политика событие [kind].
  ///
  /// Карточки и проблемы прерывают пользователя, а штатное завершение хода —
  /// нет. Поэтому «только решения» совпадает с высоким приоритетом события, а
  /// не с его типом чата.
  bool allows(AgentNoticeKind kind) => switch (this) {
    DevicePushPolicy.all => true,
    DevicePushPolicy.off => false,
    DevicePushPolicy.decisions => switch (kind) {
      AgentNoticeKind.approvalNeeded ||
      AgentNoticeKind.questionAsked ||
      AgentNoticeKind.turnFailed ||
      AgentNoticeKind.stepLimitReached ||
      AgentNoticeKind.turnBudgetReached ||
      AgentNoticeKind.progressStalled ||
      AgentNoticeKind.snoozeDue => true,
      AgentNoticeKind.turnFinished ||
      AgentNoticeKind.attentionDigest ||
      AgentNoticeKind.backgroundFinished => false,
    },
  };
}

/// Тихие часы одного устройства в его локальном времени.
///
/// Клиент присылает смещение часового пояса, потому что сервер не знает, где
/// находится устройство. Время суток хранится в минутах от полуночи: так
/// граница «22:00–08:00» однозначно переживает переход через полночь.
final class DeviceQuietHours {
  const DeviceQuietHours({
    this.enabled = false,
    this.startMinutes = 22 * 60,
    this.endMinutes = 8 * 60,
    this.utcOffsetMinutes = 0,
  });

  /// Включены ли тихие часы.
  final bool enabled;

  /// Начало окна в локальном времени устройства, минуты от полуночи.
  final int startMinutes;

  /// Конец окна в локальном времени устройства, минуты от полуночи.
  final int endMinutes;

  /// Смещение локального времени устройства от UTC в минутах.
  ///
  /// Ограничение — от UTC−14:00 до UTC+14:00: этого хватает всем часовым
  /// поясам, а абсурдное значение не должно сдвигать окно на произвольные
  /// сутки.
  final int utcOffsetMinutes;

  /// Предел смещения в минутах.
  static const maxOffsetMinutes = 14 * 60;

  /// Полное число минут в сутках.
  static const minutesPerDay = 24 * 60;

  /// Попадает ли момент [utcNow] в тихое окно устройства.
  ///
  /// Равные границы означают пустое окно: выключить уведомления на сутки
  /// можно политикой [DevicePushPolicy.off], а случайное «с 22:00 до 22:00»
  /// не должно неожиданно заглушать устройство навсегда.
  bool contains(DateTime utcNow) {
    if (!enabled || startMinutes == endMinutes) return false;
    final local = utcNow.toUtc().add(Duration(minutes: utcOffsetMinutes));
    final minute = local.hour * 60 + local.minute;
    if (startMinutes < endMinutes) {
      return minute >= startMinutes && minute < endMinutes;
    }
    return minute >= startMinutes || minute < endMinutes;
  }

  /// Проверяет значение из протокола.
  ///
  /// Возвращает код ошибки или `null`, если настройки допустимы. Отдельные
  /// коды нужны интерфейсу и API: молча подменять время нельзя, иначе
  /// пользователь не поймёт, почему окно сдвинулось.
  static String? validate({
    required int startMinutes,
    required int endMinutes,
    required int utcOffsetMinutes,
  }) {
    if (startMinutes < 0 || startMinutes >= minutesPerDay) {
      return 'quiet_start_out_of_range';
    }
    if (endMinutes < 0 || endMinutes >= minutesPerDay) {
      return 'quiet_end_out_of_range';
    }
    if (utcOffsetMinutes < -maxOffsetMinutes ||
        utcOffsetMinutes > maxOffsetMinutes) {
      return 'quiet_offset_out_of_range';
    }
    return null;
  }

  DeviceQuietHours copyWith({
    bool? enabled,
    int? startMinutes,
    int? endMinutes,
    int? utcOffsetMinutes,
  }) => DeviceQuietHours(
    enabled: enabled ?? this.enabled,
    startMinutes: startMinutes ?? this.startMinutes,
    endMinutes: endMinutes ?? this.endMinutes,
    utcOffsetMinutes: utcOffsetMinutes ?? this.utcOffsetMinutes,
  );
}

/// Постоянная запись push-настроек устройства.
///
/// Это не токен и не граница доступа: запись описывает, куда и когда агент
/// может отправить уведомление. Сам push-токен хранится отдельно, в
/// [SecretStore], и наружу отдаётся только признаком [hasToken].
final class DevicePushRegistration {
  const DevicePushRegistration({
    required this.deviceId,
    this.policy = DevicePushPolicy.all,
    this.quietHours = const DeviceQuietHours(),
    this.hasToken = false,
    this.revision = 0,
    this.platform = '',
    this.tokenUpdatedAt,
    this.revokedAt,
    this.updatedAt,
  });

  /// Стабильный `clientId` устройства или запасной `deviceId` старого клиента.
  final String deviceId;

  /// Что устройство хочет получать.
  final DevicePushPolicy policy;

  /// Тихие часы устройства.
  final DeviceQuietHours quietHours;

  /// Есть ли сохранённый push-токен. Сам токен не покидает агент.
  final bool hasToken;

  /// Ревизия настроек: устаревшее окно не затирает чужие изменения.
  final int revision;

  /// Платформа, с которой регистрировали токен.
  final String platform;

  /// Когда токен зарегистрировали или обновили.
  final DateTime? tokenUpdatedAt;

  /// Когда токен отозвали. `null` — отзыва не было.
  final DateTime? revokedAt;

  /// Когда запись последний раз менялась.
  final DateTime? updatedAt;

  /// Может ли устройство получить push сейчас.
  bool get active => hasToken && revokedAt == null;

  /// Может ли устройство получить событие [kind] в момент [utcNow].
  bool allows(AgentNoticeKind kind, DateTime utcNow) =>
      active && policy.allows(kind) && !quietHours.contains(utcNow);

  /// Копия записи с изменёнными полями.
  DevicePushRegistration copyWith({
    String? deviceId,
    DevicePushPolicy? policy,
    DeviceQuietHours? quietHours,
    bool? hasToken,
    int? revision,
    String? platform,
    DateTime? tokenUpdatedAt,
    DateTime? revokedAt,
    bool clearRevokedAt = false,
    DateTime? updatedAt,
  }) => DevicePushRegistration(
    deviceId: deviceId ?? this.deviceId,
    policy: policy ?? this.policy,
    quietHours: quietHours ?? this.quietHours,
    hasToken: hasToken ?? this.hasToken,
    revision: revision ?? this.revision,
    platform: platform ?? this.platform,
    tokenUpdatedAt: tokenUpdatedAt ?? this.tokenUpdatedAt,
    revokedAt: clearRevokedAt ? null : (revokedAt ?? this.revokedAt),
    updatedAt: updatedAt ?? this.updatedAt,
  );

  /// Проверяет push-токен из протокола.
  ///
  /// Токен — непрозрачная строка от платформы или relay. Мы не угадываем его
  /// формат, но не принимаем пустое значение, управляющие символы и строку
  /// неограниченной длины: такое значение не должно попасть в заголовок или
  /// журнал. Сам токен не обрезается по смыслу — только окружающие пробелы.
  static String? validateToken(String value) {
    final token = value.trim();
    if (token.isEmpty) return 'push_token_required';
    if (token.length > maxTokenLength) return 'push_token_too_long';
    if (RegExp(r'[\x00-\x1F\x7F]').hasMatch(token)) {
      return 'push_token_has_control_characters';
    }
    return null;
  }

  /// Предел длины push-токена.
  static const maxTokenLength = 4096;
}

/// Устройство и его токен, готовые к адресной доставке.
///
/// Токен — секрет транспорта: он не попадает в JSON снимка, журнал и
/// сообщения об ошибках. Тип существует только внутри агента и серверного
/// маршрутизатора уведомлений.
final class DevicePushTarget {
  const DevicePushTarget({required this.registration, required this.token});

  final DevicePushRegistration registration;
  final String token;
}
