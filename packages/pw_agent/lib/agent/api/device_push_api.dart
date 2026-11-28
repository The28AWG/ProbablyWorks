import 'package:pw_agent/agent/domain/device_push.dart';

/// Управление push-токенами и политиками отдельных устройств.
///
/// Это не настройка relay и не общий push профиля: URL и токен relay остаются
/// в [PushApi], а здесь живёт адресность. Токен принадлежит устройству и
/// регистрируется клиентом с платформы, а до интеграции платформенного
/// провайдера его можно ввести в настройках вручную; политику и тихие часы
/// выбирает пользователь на этом устройстве или в списке устройств.
abstract interface class DevicePushApi {
  /// Умеет ли подключённый агент адресные push-настройки.
  ///
  /// `false` — старый демон без маршрутов `/client/devices/{id}/push`. Тогда
  /// раздел настроек скрыт. Наличие хранилища не означает, что у устройства
  /// есть токен: это решает [DevicePushRegistration.hasToken].
  bool get supportsDevicePush;

  /// Настройки push одного устройства или `null`, если их ещё нет.
  Future<DevicePushRegistration?> devicePush(String deviceId);

  /// Регистрирует или заменяет push-токен устройства.
  ///
  /// Платформа выдаёт токен повторно при обновлении установки, поэтому повтор
  /// с тем же значением идемпотентен. Токен не возвращается наружу: после
  /// регистрации клиент видит только `hasToken`.
  ///
  /// [platform] — пустая строка сохраняет уже известную платформу устройства.
  /// [utcOffsetMinutes] — смещение зоны устройства; его присылает тот, кто
  /// знает свою зону, иначе тихие часы считались бы в чужом времени.
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  });

  /// Сохраняет политику и тихие часы устройства.
  ///
  /// [expectedRevision] защищает от гонки двух окон: устаревшая форма не
  /// затирает изменения, сделанные на другом устройстве.
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  });

  /// Немедленно отзывает push-токен устройства.
  ///
  /// Политика и тихие часы остаются: повторная регистрация токена вернёт
  /// устройство к прежним предпочтениям, а не сбросит их.
  Future<void> revokeDevicePushToken(String deviceId);

  /// Отправляет тестовое уведомление только этому устройству.
  ///
  /// Тест не обходит отсутствие токена: без него доставлять некуда.
  Future<void> testDevicePush(String deviceId);
}
