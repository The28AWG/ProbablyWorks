import 'package:pw_agent/agent/domain/host_directory.dart';
import 'package:pw_agent/core/domain/host.dart';

/// Управление хостами: список, сохранение с секретами, удаление и проверка.
///
/// Локальная реализация пишет в БД и secure storage напрямую, удалённая —
/// через API сервера. Секреты не попадают в таблицу хостов.
abstract interface class HostsApi {
  Future<List<Host>> hosts();
  Stream<List<Host>> watchHosts();

  /// Сохраняет Host и его секреты. `environment` — карта переменных хоста;
  /// null означает «не менять», пустая карта удаляет переменные.
  ///
  /// [expectedRevision] — `revision` снимка, с которого открыта форма. При
  /// несовпадении реализация бросает `409 host_conflict` до записи. Без него
  /// (служебная запись, старый клиент) ревизия не проверяется и просто растёт.
  Future<void> saveHost(
    Host host, {
    String? secret,
    String? privateKeyPem,
    Map<String, String>? environment,
    int? expectedRevision,
  });
  Future<void> deleteHost(String id);
  Future<void> testHost(Host host);

  /// Читает один каталог Host для файлового менеджера.
  ///
  /// [path] null или пустой — папка хоста по умолчанию, затем домашний каталог.
  /// Путь канонизируется на Host: клиент получает абсолютный [HostDirectory.path]
  /// и готовый [HostDirectory.parent]. Ошибки приходят как `AgentApiException`
  /// с кодами `permission_denied`, `path_not_found`, `not_a_directory`,
  /// `host_unavailable`, `host_timeout` и `browse_failed`.
  Future<HostDirectory> browseDirectory(String hostId, {String? path});
}
