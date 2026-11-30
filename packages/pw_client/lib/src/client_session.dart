/// Хранилище выданного сервером `sessionId` между перезагрузками клиента.
///
/// На desktop и mobile это обычная память процесса: после запуска приложения
/// выдаётся новая сессия. На web реализация использует `sessionStorage`,
/// потому что перезагрузка вкладки не должна выглядеть как новое устройство.
/// Рядом с id клиент хранит секрет продолжения: он не попадает в список
/// сессий и уходит только в рукопожатии. Там же лежит ревизия манифеста
/// возможностей: после перезагрузки клиент продолжает нумерацию, а не шлёт
/// ноль и не выглядит запоздавшим.
abstract interface class ClientSessionStore {
  /// Читает сохранённый id или null, если его нет.
  String? read(String key);

  /// Сохраняет id, выданный сервером.
  void write(String key, String value);

  /// Удаляет id профиля, например при удалении профиля.
  void delete(String key);
}

/// Хранилище в памяти. Значения живут столько же, сколько процесс клиента.
final class MemoryClientSessionStore implements ClientSessionStore {
  final Map<String, String> _values = {};

  @override
  String? read(String key) => _values[key];

  @override
  void write(String key, String value) => _values[key] = value;

  @override
  void delete(String key) => _values.remove(key);
}

/// Проверка, не занят ли `sessionId` другой вкладкой.
///
/// Нужен только web: `sessionStorage` может скопироваться при дублировании
/// вкладки, а две вкладки должны оставаться двумя клиентами. На нативных
/// платформах используется [NoopClientSessionChannel].
abstract interface class ClientSessionChannel {
  /// `true`, если другая живая вкладка уже держит этот id.
  Future<bool> isActive(String id);

  /// Освобождает ресурсы канала. Идемпотентен.
  void close();
}

/// Заглушка для платформ, где вкладок нет.
final class NoopClientSessionChannel implements ClientSessionChannel {
  const NoopClientSessionChannel();

  @override
  Future<bool> isActive(String id) async => false;

  /// Закрывать нечего: у заглушки нет ресурсов.
  @override
  // ignore: no-empty-block, у заглушки нет ресурсов для закрытия
  void close() {}
}

/// Хранилище секрета сопряжённого устройства.
///
/// Секрет живёт дольше сессии и переживает перезапуск приложения: именно им
/// устройство подтверждает доверие при следующем рукопожатии. Абстракция
/// отделяет `pw_client` от конкретного хранилища секретов приложения.
abstract interface class DeviceCredentialStore {
  /// Читает секрет профиля или null, если устройство не сопряжено.
  Future<String?> read(String key);

  /// Сохраняет секрет профиля.
  Future<void> write(String key, String value);

  /// Удаляет секрет профиля.
  Future<void> delete(String key);
}

/// Хранилище секретов устройств в памяти: для тестов и профилей без
/// защищённого хранилища. После перезапуска процессы сопряжение теряется.
final class MemoryDeviceCredentialStore implements DeviceCredentialStore {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async => _values[key] = value;

  @override
  Future<void> delete(String key) async => _values.remove(key);
}
