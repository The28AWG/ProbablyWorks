import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Хранилище реестра устройств, доступное HTTP-серверу.
///
/// Сессии и их fingerprint остаются в памяти сервера, а имя, платформа и
/// последняя активность устройства переживают перезапуск. Интерфейс отделён
/// от БД, чтобы сервер можно было тестировать без SQLite.
abstract interface class ClientDeviceStore {
  /// Все известные устройства, включая давно не подключённые.
  Future<List<ClientDevice>> list();

  /// Записывает факт подключения или обновляет описание устройства.
  ///
  /// [name] — подсказка из `X-Client-Name`. Она не затирает имя, которое
  /// пользователь изменил вручную. [lastSeenAt] не откатывается назад.
  ///
  /// [capabilities] — манифест из рукопожатия. `null` означает старого клиента:
  /// последний известный манифест при этом сохраняется, а не стирается.
  Future<ClientDevice> recordSeen({
    required String id,
    required String name,
    required String platform,
    required String app,
    required String appVersion,
    required DateTime lastSeenAt,
    DeviceCapabilities? capabilities,
  });

  /// Переименовывает устройство.
  ///
  /// Возвращает `null`, если устройства в реестре нет. Пустое или слишком
  /// длинное имя — ошибка вызывающего кода (`ArgumentError`): устройство без
  /// подписи не должно появляться в списке, а молчаливая обрезка скрывала бы
  /// от пользователя, что имя не сохранилось целиком.
  Future<ClientDevice?> rename(String id, String name);

  /// Обновляет последнюю активность устройства, не откатывая её назад.
  Future<void> touch(String id, DateTime lastSeenAt);
}
