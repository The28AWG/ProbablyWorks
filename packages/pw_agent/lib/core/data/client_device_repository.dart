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
    int? capabilitiesRevision,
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
      //
      // Ревизия не откатывается: запоздавшее рукопожатие со старым манифестом
      // не должно отменить уже принятое обновление возможностей. Поэтому
      // манифест с меньшим номером сохраняет прежний набор.
      final previousRevision = existing?.capabilitiesRevision ?? 0;
      final staleManifest =
          capabilities != null &&
          capabilitiesRevision != null &&
          capabilitiesRevision < previousRevision;
      final nextCapabilities = staleManifest
          ? existing?.capabilities ?? ''
          : capabilities?.encode() ?? existing?.capabilities ?? '';
      // Ревизия растёт только вместе с манифестом. Номер без манифеста
      // (опечатка или чужой клиент) не должен блокировать будущие обновления
      // устройства: они окажутся ниже сохранённого значения.
      final nextCapabilitiesRevision =
          capabilities != null &&
              capabilitiesRevision != null &&
              capabilitiesRevision > previousRevision
          ? capabilitiesRevision
          : previousRevision;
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
                capabilitiesRevision: Value(nextCapabilitiesRevision),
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
            capabilitiesRevision: Value(nextCapabilitiesRevision),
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
        capabilitiesRevision: nextCapabilitiesRevision,
        approvalPolicy: existing == null
            ? DeviceApprovalPolicy.none
            : DeviceApprovalPolicy.parse(existing.approvalPolicy),
        approvalPolicyRevision: existing?.approvalPolicyRevision ?? 0,
        trusted: existing?.trusted ?? false,
        trustedAt: existing?.trustedAt,
      );
    });
  }

  @override
  Future<ClientDevice?> updateCapabilities({
    required String id,
    required DeviceCapabilities capabilities,
    required int revision,
    required DateTime at,
  }) {
    final key = id.trim();
    if (key.isEmpty) return Future.value();
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      if (revision <= existing.capabilitiesRevision) {
        return _toDomain(existing);
      }
      final nextSeen = existing.lastSeenAt.isAfter(at)
          ? existing.lastSeenAt
          : at;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(
          capabilities: Value(capabilities.encode()),
          capabilitiesRevision: Value(revision),
          lastSeenAt: Value(nextSeen),
        ),
      );
      return ClientDevice(
        id: existing.clientId,
        name: existing.name,
        nameCustom: existing.nameCustom,
        platform: existing.platform,
        app: existing.app,
        appVersion: existing.appVersion,
        firstSeenAt: existing.firstSeenAt,
        lastSeenAt: nextSeen,
        capabilities: capabilities,
        capabilitiesRevision: revision,
        approvalPolicy: DeviceApprovalPolicy.parse(existing.approvalPolicy),
        approvalPolicyRevision: existing.approvalPolicyRevision,
        trusted: existing.trusted,
        trustedAt: existing.trustedAt,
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
        capabilitiesRevision: existing.capabilitiesRevision,
        approvalPolicy: DeviceApprovalPolicy.parse(existing.approvalPolicy),
        approvalPolicyRevision: existing.approvalPolicyRevision,
        trusted: existing.trusted,
        trustedAt: existing.trustedAt,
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

  @override
  Future<ClientDevice?> setTrust({
    required String id,
    required String credentialHash,
    required DateTime at,
  }) {
    final key = id.trim();
    if (key.isEmpty || credentialHash.isEmpty) return Future.value();
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      final generation = existing.trustGeneration + 1;
      final policyRevision = existing.approvalPolicyRevision + 1;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(
          trusted: const Value(true),
          trustedAt: Value(at),
          credentialHash: Value(credentialHash),
          trustGeneration: Value(generation),
          // Сопряжение — только безопасный минимум. destructive выдаётся
          // отдельным явным действием с уже полного устройства или локальным
          // bootstrap, а не самим фактом нового ключа.
          approvalPolicy: const Value('safe'),
          approvalPolicyRevision: Value(policyRevision),
        ),
      );
      return ClientDevice(
        id: existing.clientId,
        name: existing.name,
        nameCustom: existing.nameCustom,
        platform: existing.platform,
        app: existing.app,
        appVersion: existing.appVersion,
        firstSeenAt: existing.firstSeenAt,
        lastSeenAt: existing.lastSeenAt,
        capabilities: DeviceCapabilities.fromEncoded(existing.capabilities),
        capabilitiesRevision: existing.capabilitiesRevision,
        approvalPolicy: DeviceApprovalPolicy.safe,
        approvalPolicyRevision: policyRevision,
        trusted: true,
        trustedAt: at,
      );
    });
  }

  @override
  Future<ClientDevice?> setApprovalPolicy({
    required String id,
    required DeviceApprovalPolicy policy,
    required int expectedRevision,
  }) {
    final key = id.trim();
    if (key.isEmpty) return Future.value();
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      if (existing.approvalPolicyRevision != expectedRevision) {
        throw DeviceApprovalPolicyRevisionConflict(
          existing.approvalPolicyRevision,
        );
      }
      final nextRevision = expectedRevision + 1;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(
          approvalPolicy: Value(policy.wireName),
          approvalPolicyRevision: Value(nextRevision),
        ),
      );
      return ClientDevice(
        id: existing.clientId,
        name: existing.name,
        nameCustom: existing.nameCustom,
        platform: existing.platform,
        app: existing.app,
        appVersion: existing.appVersion,
        firstSeenAt: existing.firstSeenAt,
        lastSeenAt: existing.lastSeenAt,
        capabilities: DeviceCapabilities.fromEncoded(existing.capabilities),
        capabilitiesRevision: existing.capabilitiesRevision,
        approvalPolicy: policy,
        approvalPolicyRevision: nextRevision,
        trusted: existing.trusted,
        trustedAt: existing.trustedAt,
      );
    });
  }

  @override
  Future<ClientDevice?> revokeTrust(String id) {
    final key = id.trim();
    if (key.isEmpty) return Future.value();
    return _db.transaction(() async {
      final table = _db.clientDevices;
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      final policyRevision = existing.approvalPolicyRevision + 1;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        ClientDevicesCompanion(
          trusted: const Value(false),
          trustedAt: const Value(null),
          credentialHash: const Value(''),
          trustGeneration: Value(existing.trustGeneration + 1),
          // Отзыв снимает и право на действия: вернуть его можно только
          // новым сопряжением (safe) и явной выдачей destructive.
          approvalPolicy: const Value('none'),
          approvalPolicyRevision: Value(policyRevision),
        ),
      );
      // Секрет больше не действует, даже если клиент пришлёт его повторно:
      // хеш удалён, а не просто помечен недействительным.
      return ClientDevice(
        id: existing.clientId,
        name: existing.name,
        nameCustom: existing.nameCustom,
        platform: existing.platform,
        app: existing.app,
        appVersion: existing.appVersion,
        firstSeenAt: existing.firstSeenAt,
        lastSeenAt: existing.lastSeenAt,
        capabilities: DeviceCapabilities.fromEncoded(existing.capabilities),
        capabilitiesRevision: existing.capabilitiesRevision,
        approvalPolicy: DeviceApprovalPolicy.none,
        approvalPolicyRevision: policyRevision,
      );
    });
  }

  @override
  Future<bool> verifyTrust(String id, String credentialHash) async {
    final key = id.trim();
    if (key.isEmpty || credentialHash.isEmpty) return false;
    final table = _db.clientDevices;
    final row =
        await (_db.select(table)..where(
              (row) => row.clientId.equals(key) & row.trusted.equals(true),
            ))
            .getSingleOrNull();
    if (row == null) return false;
    final stored = row.credentialHash;
    if (stored.isEmpty) return false;
    return _constantTimeEquals(stored, credentialHash);
  }

  @override
  Future<bool> isTrusted(String id) async {
    final key = id.trim();
    if (key.isEmpty) return false;
    final table = _db.clientDevices;
    final row =
        await (_db.select(table)..where(
              (row) => row.clientId.equals(key) & row.trusted.equals(true),
            ))
            .getSingleOrNull();
    return row != null;
  }

  @override
  Future<bool> hasTrustedDevices({String? exceptId}) async {
    final key = exceptId?.trim() ?? '';
    final table = _db.clientDevices;
    final row =
        await (_db.select(table)
              ..where(
                (row) =>
                    row.trusted.equals(true) &
                    (key.isEmpty
                        ? const Constant(true)
                        : row.clientId.equals(key).not()),
              )
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  @override
  Future<DeviceTrustConfig> trustConfig() async {
    final table = _db.deviceTrustConfigs;
    final row = await (_db.select(
      table,
    )..where((row) => row.id.equals(0))).getSingleOrNull();
    return DeviceTrustConfig(
      required: row?.required ?? false,
      revision: row?.revision ?? 0,
      recoveryKeySet: row != null && row.recoveryHash.isNotEmpty,
    );
  }

  @override
  Future<DeviceTrustConfig> setTrustRequired({
    required bool required,
    int? expectedRevision,
    String? recoveryHash,
    bool clearRecovery = false,
  }) => _db.transaction(() async {
    final table = _db.deviceTrustConfigs;
    final row = await (_db.select(
      table,
    )..where((row) => row.id.equals(0))).getSingleOrNull();
    final currentRevision = row?.revision ?? 0;
    if (expectedRevision != null && expectedRevision != currentRevision) {
      throw DeviceTrustRevisionConflict(currentRevision);
    }
    final nextRecoveryHash = clearRecovery
        ? ''
        : (recoveryHash ?? row?.recoveryHash ?? '');
    final next = DeviceTrustConfig(
      required: required,
      revision: currentRevision + 1,
      recoveryKeySet: nextRecoveryHash.isNotEmpty,
    );
    await _db
        .into(table)
        .insertOnConflictUpdate(
          DeviceTrustConfigsCompanion.insert(
            id: const Value(0),
            required: Value(next.required),
            revision: Value(next.revision),
            recoveryHash: Value(nextRecoveryHash),
          ),
        );
    return next;
  });

  @override
  Future<bool> hasRecoveryKey() async {
    final table = _db.deviceTrustConfigs;
    final row = await (_db.select(
      table,
    )..where((row) => row.id.equals(0))).getSingleOrNull();
    return row != null && row.recoveryHash.isNotEmpty;
  }

  @override
  Future<bool> verifyRecoveryKey(String recoveryHash) async {
    if (recoveryHash.isEmpty) return false;
    final table = _db.deviceTrustConfigs;
    final row = await (_db.select(
      table,
    )..where((row) => row.id.equals(0))).getSingleOrNull();
    final stored = row?.recoveryHash ?? '';
    if (stored.isEmpty) return false;
    return _constantTimeEquals(stored, recoveryHash);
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
    capabilitiesRevision: row.capabilitiesRevision,
    approvalPolicy: DeviceApprovalPolicy.parse(row.approvalPolicy),
    approvalPolicyRevision: row.approvalPolicyRevision,
    trusted: row.trusted,
    trustedAt: row.trustedAt,
  );

  /// Сравнение строк постоянного времени для хешей.
  ///
  /// Хеши открыты не больше самого секрета, но сравнение по времени всё равно
  /// не должно подсказывать, на каком символе строки разошлись.
  static bool _constantTimeEquals(String left, String right) {
    if (left.length != right.length) return false;
    var diff = 0;
    for (var index = 0; index < left.length; index++) {
      diff |= left.codeUnitAt(index) ^ right.codeUnitAt(index);
    }
    return diff == 0;
  }
}
