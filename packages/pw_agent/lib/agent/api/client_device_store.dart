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
  ///
  /// [capabilitiesRevision] — ревизия манифеста. Запись не откатывает её назад:
  /// клиент мог обновить возможности, а рукопожатие прийти с опозданием. Номер
  /// растёт только вместе с манифестом: ревизия без `capabilities` не меняет
  /// сохранённое значение и не блокирует будущие обновления.
  Future<ClientDevice> recordSeen({
    required String id,
    required String name,
    required String platform,
    required String app,
    required String appVersion,
    required DateTime lastSeenAt,
    DeviceCapabilities? capabilities,
    int? capabilitiesRevision,
  });

  /// Сохраняет обновлённый манифест без нового рукопожатия.
  ///
  /// [revision] строго больше сохранённой: устаревшее обновление не должно
  /// вернуть отозванную возможность. Возвращает `null`, если устройства нет;
  /// при устаревшей ревизии возвращает текущую запись без изменений.
  Future<ClientDevice?> updateCapabilities({
    required String id,
    required DeviceCapabilities capabilities,
    required int revision,
    required DateTime at,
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

  /// Помечает устройство доверенным и сохраняет хеш его секрета.
  ///
  /// [credentialHash] — SHA-256 от секрета в hex; сам секрет в реестр не
  /// попадает. Повторное сопряжение заменяет хеш и увеличивает поколение.
  /// Сопряжение всегда начинает политику подтверждений с `safe` и поднимает
  /// её ревизию: даже если раньше устройство было полным, новый ключ не должен
  /// молча унаследовать право на опасные действия. Возвращает `null`, если
  /// устройства нет.
  Future<ClientDevice?> setTrust({
    required String id,
    required String credentialHash,
    required DateTime at,
  });

  /// Меняет серверную политику подтверждений устройства.
  ///
  /// [expectedRevision] — ревизия, которую видел клиент. Если она уже
  /// устарела, бросает [DeviceApprovalPolicyRevisionConflict]. Возвращает
  /// `null`, если устройства нет.
  Future<ClientDevice?> setApprovalPolicy({
    required String id,
    required DeviceApprovalPolicy policy,
    required int expectedRevision,
  });

  /// Снимает доверие и удаляет хеш секрета.
  ///
  /// Политика подтверждений сбрасывается в `none`: отозванное устройство не
  /// должно сохранять право на действия. Возвращает `null`, если устройства
  /// нет. Повторный отзыв безопасен.
  Future<ClientDevice?> revokeTrust(String id);

  /// Совпадает ли секрет с сохранённым хешем.
  ///
  /// Сравнение постоянного времени не даёт подбирать хеш по задержке. Для
  /// несопряжённого устройства всегда `false`.
  Future<bool> verifyTrust(String id, String credentialHash);

  /// Прошло ли устройство сопряжение.
  ///
  /// Смотрит на доверие записи в реестре, а не на конкретное представление.
  /// Сервер проверяет им право выдавать коды сопряжения: ключ есть у
  /// устройства, а его окна делят одну запись.
  Future<bool> isTrusted(String id);

  /// Есть ли хотя бы одно доверенное устройство.
  ///
  /// [exceptId] исключает одно устройство: перед отзывом последнего
  /// доверенного серверу нужно знать, останется ли хоть кто-то.
  Future<bool> hasTrustedDevices({String? exceptId});

  /// Текущая общая настройка доверия.
  Future<DeviceTrustConfig> trustConfig();

  /// Сохраняет настройку доверия.
  ///
  /// [expectedRevision] — ревизия, которую видел клиент. Если она уже
  /// устарела, бросает [DeviceTrustRevisionConflict], чтобы два окна не
  /// перезаписывали решение друг друга молча.
  Future<DeviceTrustConfig> setTrustRequired({
    required bool required,
    int? expectedRevision,
    String? recoveryHash,
    bool clearRecovery = false,
  });

  /// Задан ли одноразовый ключ восстановления.
  Future<bool> hasRecoveryKey();

  /// Проверяет ключ восстановления постоянным по времени сравнением.
  Future<bool> verifyRecoveryKey(String recoveryHash);
}
