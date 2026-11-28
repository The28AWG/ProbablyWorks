import 'package:pw_agent/agent/domain/device_push.dart';

/// Хранилище push-настроек устройств.
///
/// Настройки переживают перезапуск сервера и обновление приложения. Сам токен
/// не отдаётся в [list] и [get]: его читает только [targets] и
/// [tokenFor] для адресной доставки.
abstract interface class DevicePushStore {
  /// Все записи, включая отозванные и выключенные устройства.
  ///
  /// Нужны интерфейсу и маршрутизатору уведомлений: по пустому списку он
  /// понимает, что адресной доставки ещё нет, и сохраняет прежнее поведение
  /// для старых клиентов.
  Future<List<DevicePushRegistration>> list();

  /// Запись устройства или `null`, если push-настройки не заводились.
  Future<DevicePushRegistration?> get(String deviceId);

  /// Регистрирует или обновляет токен устройства.
  ///
  /// [platform] — необязательная подпись, с которой пришёл токен: пустая
  /// строка сохраняет уже известную платформу, а не стирает её.
  /// [utcOffsetMinutes] — смещение зоны устройства, чтобы тихие часы считались
  /// в его локальном времени; `null` оставляет прежнее значение. Повтор с тем
  /// же токеном идемпотентен; смена токена считается изменением формы и
  /// увеличивает ревизию. Отзыв снимается. Смещение вне допустимого диапазона
  /// даёт `AgentApiException(400, ...)`.
  Future<DevicePushRegistration> registerToken({
    required String deviceId,
    required String token,
    required String platform,
    int? utcOffsetMinutes,
    required DateTime at,
  });

  /// Сохраняет политику и тихие часы.
  ///
  /// Если записи ещё нет, она создаётся без токена: пользователь может
  /// выбрать «только решения» до того, как платформа выдаст токен. Устаревшая
  /// [expectedRevision] даёт `AgentApiException(409, ...)` и не меняет запись.
  Future<DevicePushRegistration> savePreferences({
    required String deviceId,
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    required DateTime at,
    int? expectedRevision,
  });

  /// Отзывает токен устройства, не удаляя политику и тихие часы.
  Future<DevicePushRegistration?> revokeToken({
    required String deviceId,
    required DateTime at,
  });

  /// Устройства с активным токеном для адресной доставки.
  Future<List<DevicePushTarget>> targets();

  /// Токен одного устройства или `null`, если его нет или он отозван.
  Future<String?> tokenFor(String deviceId);
}
