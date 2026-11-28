import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_client/pw_client.dart';

/// Секрет сопряжённого устройства в защищённом хранилище ОС.
///
/// Сессия живёт в памяти, а ключ устройства должен переживать перезапуск
/// приложения и обновление: именно им устройство подтверждает доверие. Ключ в
/// [SecretStore] уходит под отдельным именем, чтобы не смешиваться с токенами
/// профилей.
final class SecretDeviceCredentialStore implements DeviceCredentialStore {
  SecretDeviceCredentialStore(this._secrets);

  final SecretStore _secrets;

  @override
  Future<String?> read(String key) =>
      _secrets.read(deviceCredentialSecretKey(key));

  @override
  Future<void> write(String key, String value) =>
      _secrets.write(deviceCredentialSecretKey(key), value);

  @override
  Future<void> delete(String key) =>
      _secrets.delete(deviceCredentialSecretKey(key));
}

/// Имя секрета устройства в [SecretStore].
///
/// Профиль удаляется вместе с ключом: иначе секрет оставался бы в хранилище
/// без владельца, и его пришлось бы искать по всему списку при уборке.
String deviceCredentialSecretKey(String sessionKey) =>
    'client.deviceCredential.$sessionKey';
