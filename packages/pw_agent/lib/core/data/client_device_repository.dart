import 'package:drift/drift.dart';
import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/core/db/app_database.dart';

/// Реестр устройств поверх SQLite.
///
/// Записи переживают перезапуск сервера и обновление приложения: сессии
/// остаются runtime-состоянием, а имя и последняя активность устройства
/// принадлежат пользователю. Все записи идут в транзакции: два окна могут
/// одновременно обновить одно устройство, и последняя активность не должна
/// откатиться назад.
@lazySingleton
final class ClientDeviceRepository implements ClientDeviceStore {
  ClientDeviceRepository(this._db);

  final AppDatabase _db;

  @override
  Future<List<ClientDevice>> list() async {
    final table = _db.clientDevices;
    final rows =
        await (_db.select(table)..orderBy([
              (table) => OrderingTerm(
                expression: table.lastSeenAt,
                mode: OrderingMode.desc,
              ),
            ]))
            .get();
    return rows.map(_toDomain).toList(growable: false);
  }

  @override
  Future<ClientDevice> recordSeen({
    required String id,
    required String name,
    required String platform,
    required String app,
    required String appVersion,
    required DateTime lastSeenAt,
    DeviceCapabilities? capabilities,
  }) {
    final key = id.trim();
    if (key.isEmpty) {
      throw ArgumentError.value(id, 'id', 'device id must not be empty');
    }
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      final headerName = ClientDevice.sanitizeName(name);
      final nextPlatform = platform.trim().isEmpty
          ? existing?.platform ?? ''
          : platform.trim();
      final nextApp = app.trim().isEmpty ? existing?.app ?? '' : app.trim();
      final nextVersion = appVersion.trim().isEmpty
          ? existing?.appVersion ?? ''
          : appVersion.trim();
      final fallback = ClientDevice.fallbackName(
        app: nextApp,
        platform: nextPlatform,
      );
      final String nextName;
      // Пользователь уже назвал устройство: заголовок клиента его не
      // перетирает, иначе переименование жило бы до перезапуска вкладки.
      if (existing != null && existing.nameCustom) {
        nextName = existing.name;
      } else if (headerName.isNotEmpty) {
        nextName = headerName;
      } else if (existing != null && existing.name.isNotEmpty) {
        nextName = existing.name;
      } else {
        nextName = fallback;
      }
      final nextLastSeen = switch (existing) {
        final row? when row.lastSeenAt.isAfter(lastSeenAt) => row.lastSeenAt,
        _ => lastSeenAt,
      };
      // Старый клиент не присылает манифест: не стираем последний известный.
      // Иначе откат приложения на старую версию отнял бы у push сведения о
      // возможностях устройства до следующего обновления.
      final nextCapabilities =
          capabilities?.encode() ?? existing?.capabilities ?? '';
      if (existing == null) {
        await _db
            .into(table)
            .insert(
              ClientDevicesCompanion.insert(
                clientId: key,
                name: Value(nextName),
                platform: Value(nextPlatform),
                app: Value(nextApp),
                appVersion: Value(nextVersion),
                capabilities: Value(nextCapabilities),
                firstSeenAt: lastSeenAt,
                lastSeenAt: nextLastSeen,
              ),
            );
      } else {
        await (_db.update(
          table,
        )..where((row) => row.clientId.equals(key))).write(
          ClientDevicesCompanion(
            name: Value(nextName),
            platform: Value(nextPlatform),
            app: Value(nextApp),
            appVersion: Value(nextVersion),
            capabilities: Value(nextCapabilities),
            lastSeenAt: Value(nextLastSeen),
          ),
        );
      }
      return ClientDevice(
        id: key,
        name: nextName,
        nameCustom: existing?.nameCustom ?? false,
        platform: nextPlatform,
        app: nextApp,
        appVersion: nextVersion,
        firstSeenAt: existing?.firstSeenAt ?? lastSeenAt,
        lastSeenAt: nextLastSeen,
        capabilities: DeviceCapabilities.fromEncoded(nextCapabilities),
      );
    });
  }

  @override
  Future<ClientDevice?> rename(String id, String name) {
    final key = id.trim();
    final problem = ClientDevice.validateName(name);
    if (problem != null) {
      throw ArgumentError.value(name, 'name', '$problem');
    }
    final nextName = ClientDevice.normalizeName(name);
    if (key.isEmpty) return Future<ClientDevice?>.value();
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(
          name: Value(nextName),
          nameCustom: const Value(true),
        ),
      );
      return ClientDevice(
        id: existing.clientId,
        name: nextName,
        nameCustom: true,
        platform: existing.platform,
        app: existing.app,
        appVersion: existing.appVersion,
        firstSeenAt: existing.firstSeenAt,
        lastSeenAt: existing.lastSeenAt,
        capabilities: DeviceCapabilities.fromEncoded(existing.capabilities),
      );
    });
  }

  @override
  Future<void> touch(String id, DateTime lastSeenAt) async {
    final key = id.trim();
    if (key.isEmpty) return;
    await _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null || existing.lastSeenAt.isAfter(lastSeenAt)) return;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(lastSeenAt: Value(lastSeenAt)),
      );
    });
  }

  ClientDevice _toDomain(ClientDeviceRow row) => ClientDevice(
    id: row.clientId,
    name: row.name,
    nameCustom: row.nameCustom,
    platform: row.platform,
    app: row.app,
    appVersion: row.appVersion,
    firstSeenAt: row.firstSeenAt,
    lastSeenAt: row.lastSeenAt,
    capabilities: DeviceCapabilities.fromEncoded(row.capabilities),
  );
}
