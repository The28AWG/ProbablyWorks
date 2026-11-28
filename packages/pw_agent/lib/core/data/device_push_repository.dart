import 'package:drift/drift.dart';
import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/security/secret_store.dart';

/// Адресные push-настройки устройств поверх SQLite и [SecretStore].
///
/// Таблица хранит политику и тихие часы, а токен — только защищённое
/// хранилище. Разделение важно: снимок устройств отдаёт `hasToken`, но не
/// сам токен, а резервная копия базы не содержит секрета доставки.
@lazySingleton
final class DevicePushRepository implements DevicePushStore {
  DevicePushRepository(this._db, this._secrets);

  final AppDatabase _db;
  final SecretStore _secrets;

  @override
  Future<List<DevicePushRegistration>> list() async {
    final table = _db.devicePushRegistrations;
    final rows =
        await (_db.select(table)..orderBy([
              (table) => OrderingTerm(
                expression: table.updatedAt,
                mode: OrderingMode.desc,
              ),
            ]))
            .get();
    return [for (final row in rows) await _toDomain(row)];
  }

  @override
  Future<DevicePushRegistration?> get(String deviceId) async {
    final key = deviceId.trim();
    if (key.isEmpty) return null;
    final table = _db.devicePushRegistrations;
    final row = await (_db.select(
      table,
    )..where((row) => row.clientId.equals(key))).getSingleOrNull();
    return row == null ? null : _toDomain(row);
  }

  @override
  Future<DevicePushRegistration> registerToken({
    required String deviceId,
    required String token,
    required String platform,
    int? utcOffsetMinutes,
    required DateTime at,
  }) async {
    final key = deviceId.trim();
    if (key.isEmpty) {
      throw ArgumentError.value(deviceId, 'deviceId', 'must not be empty');
    }
    final problem = DevicePushRegistration.validateToken(token);
    if (problem != null) throw ArgumentError.value(token, 'token', problem);
    if (utcOffsetMinutes != null &&
        utcOffsetMinutes.abs() > DeviceQuietHours.maxOffsetMinutes) {
      throw const AgentApiException(
        400,
        'quiet_offset_out_of_range',
        'invalid quiet hours offset',
      );
    }
    final value = token.trim();
    final table = _db.devicePushRegistrations;
    // Прежний токен читаем до записи: иначе сравнение «тот же токен» всегда
    // видело бы новое значение и замена не увеличивала бы ревизию.
    final previousToken = await _secrets.read(devicePushTokenKey(key));
    // Токен пишется до строки таблицы: если запись в базу не удастся, останется
    // неиспользуемый секрет, но снимок не покажет ложный hasToken. Обратный
    // порядок оставил бы устройство «с токеном» без возможности доставки.
    await _secrets.write(devicePushTokenKey(key), value);
    return _db.transaction(() async {
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      final unchanged =
          existing != null &&
          existing.revokedAt == null &&
          previousToken == value;
      final currentRevision = existing?.revision ?? 0;
      final revision = unchanged ? currentRevision : currentRevision + 1;
      // Пустая подпись не стирает сохранённую платформу: клиент, который
      // повторяет регистрацию без поля, не должен терять подпись, уже
      // пришедшую из рукопожатия.
      final platformLabel = platform.trim().isEmpty
          ? (existing?.platform ?? '')
          : platform.trim();
      final next = DevicePushRegistration(
        deviceId: key,
        policy: existing == null
            ? DevicePushPolicy.all
            : DevicePushPolicy.parse(existing.policy),
        quietHours: DeviceQuietHours(
          enabled: existing?.quietHoursEnabled ?? false,
          startMinutes: existing?.quietStartMinutes ?? 22 * 60,
          endMinutes: existing?.quietEndMinutes ?? 8 * 60,
          // Смещение присылает само устройство при регистрации токена: оно
          // знает свою зону, а сервер нет. Без поля остаётся прежнее значение.
          utcOffsetMinutes: utcOffsetMinutes ?? existing?.utcOffsetMinutes ?? 0,
        ),
        hasToken: true,
        revision: revision,
        platform: platformLabel,
        tokenUpdatedAt: unchanged ? existing.tokenUpdatedAt : at,
        updatedAt: at,
      );
      final companion = DevicePushRegistrationsCompanion(
        clientId: Value(key),
        policy: Value(next.policy.wireName),
        quietHoursEnabled: Value(next.quietHours.enabled),
        quietStartMinutes: Value(next.quietHours.startMinutes),
        quietEndMinutes: Value(next.quietHours.endMinutes),
        utcOffsetMinutes: Value(next.quietHours.utcOffsetMinutes),
        revision: Value(next.revision),
        platform: Value(next.platform),
        tokenUpdatedAt: Value(next.tokenUpdatedAt),
        revokedAt: const Value(null),
        updatedAt: Value(at),
      );
      if (existing == null) {
        await _db.into(table).insert(companion);
      } else {
        await (_db.update(
          table,
        )..where((row) => row.clientId.equals(key))).write(companion);
      }
      return next;
    });
  }

  @override
  Future<DevicePushRegistration> savePreferences({
    required String deviceId,
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    required DateTime at,
    int? expectedRevision,
  }) async {
    final key = deviceId.trim();
    if (key.isEmpty) {
      throw ArgumentError.value(deviceId, 'deviceId', 'must not be empty');
    }
    final problem = DeviceQuietHours.validate(
      startMinutes: quietHours.startMinutes,
      endMinutes: quietHours.endMinutes,
      utcOffsetMinutes: quietHours.utcOffsetMinutes,
    );
    if (problem != null) {
      throw AgentApiException(400, problem, 'invalid quiet hours');
    }
    final table = _db.devicePushRegistrations;
    return _db.transaction(() async {
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (expectedRevision != null &&
          expectedRevision != (existing?.revision ?? 0)) {
        throw const AgentApiException(
          409,
          'device_push_conflict',
          'device push settings were changed by another client',
        );
      }
      final revision = (existing?.revision ?? 0) + 1;
      final savedToken = existing == null
          ? null
          : await _secrets.read(devicePushTokenKey(key));
      final hasToken =
          existing != null && existing.revokedAt == null && savedToken != null;
      final next = DevicePushRegistration(
        deviceId: key,
        policy: policy,
        quietHours: quietHours,
        hasToken: hasToken,
        revision: revision,
        platform: existing?.platform ?? '',
        tokenUpdatedAt: existing?.tokenUpdatedAt,
        revokedAt: existing?.revokedAt,
        updatedAt: at,
      );
      final companion = DevicePushRegistrationsCompanion(
        clientId: Value(key),
        policy: Value(policy.wireName),
        quietHoursEnabled: Value(quietHours.enabled),
        quietStartMinutes: Value(quietHours.startMinutes),
        quietEndMinutes: Value(quietHours.endMinutes),
        utcOffsetMinutes: Value(quietHours.utcOffsetMinutes),
        revision: Value(revision),
        platform: Value(existing?.platform ?? ''),
        updatedAt: Value(at),
      );
      if (existing == null) {
        await _db.into(table).insert(companion);
      } else {
        await (_db.update(
          table,
        )..where((row) => row.clientId.equals(key))).write(companion);
      }
      return next;
    });
  }

  @override
  Future<DevicePushRegistration?> revokeToken({
    required String deviceId,
    required DateTime at,
  }) async {
    final key = deviceId.trim();
    if (key.isEmpty) return null;
    final table = _db.devicePushRegistrations;
    return _db.transaction(() async {
      final existing = await (_db.select(
        table,
      )..where((row) => row.clientId.equals(key))).getSingleOrNull();
      if (existing == null) return null;
      // Сначала секрет: если процесс упадёт между шагами, доставки уже не
      // будет, а запись без токена безопаснее записи с живым секретом.
      await _secrets.delete(devicePushTokenKey(key));
      final revision = existing.revision + 1;
      await (_db.update(table)..where((row) => row.clientId.equals(key))).write(
        DevicePushRegistrationsCompanion(
          revision: Value(revision),
          revokedAt: Value(at),
          updatedAt: Value(at),
        ),
      );
      return DevicePushRegistration(
        deviceId: existing.clientId,
        policy: DevicePushPolicy.parse(existing.policy),
        quietHours: DeviceQuietHours(
          enabled: existing.quietHoursEnabled,
          startMinutes: existing.quietStartMinutes,
          endMinutes: existing.quietEndMinutes,
          utcOffsetMinutes: existing.utcOffsetMinutes,
        ),
        hasToken: false,
        revision: revision,
        platform: existing.platform,
        tokenUpdatedAt: existing.tokenUpdatedAt,
        revokedAt: at,
        updatedAt: at,
      );
    });
  }

  @override
  Future<List<DevicePushTarget>> targets() async {
    final table = _db.devicePushRegistrations;
    final rows = await _db.select(table).get();
    final targets = <DevicePushTarget>[];
    for (final row in rows) {
      if (row.revokedAt != null) continue;
      final token = await _secrets.read(devicePushTokenKey(row.clientId));
      if (token == null || token.isEmpty) continue;
      targets.add(
        DevicePushTarget(registration: await _toDomain(row), token: token),
      );
    }
    return targets;
  }

  @override
  Future<String?> tokenFor(String deviceId) async {
    final key = deviceId.trim();
    if (key.isEmpty) return null;
    final table = _db.devicePushRegistrations;
    final row = await (_db.select(
      table,
    )..where((row) => row.clientId.equals(key))).getSingleOrNull();
    if (row == null || row.revokedAt != null) return null;
    final token = await _secrets.read(devicePushTokenKey(key));
    return token == null || token.isEmpty ? null : token;
  }

  /// Превращает строку таблицы в доменную запись.
  ///
  /// Признак токена берётся из [SecretStore], а не из таблицы: секрет мог
  /// исчезнуть при смене хранилища или отзыве, и снимок не должен обещать
  /// доставку, которой не будет.
  Future<DevicePushRegistration> _toDomain(
    DevicePushRegistrationRow row,
  ) async {
    final token = await _secrets.read(devicePushTokenKey(row.clientId));
    return DevicePushRegistration(
      deviceId: row.clientId,
      policy: DevicePushPolicy.parse(row.policy),
      quietHours: DeviceQuietHours(
        enabled: row.quietHoursEnabled,
        startMinutes: row.quietStartMinutes,
        endMinutes: row.quietEndMinutes,
        utcOffsetMinutes: row.utcOffsetMinutes,
      ),
      hasToken: row.revokedAt == null && token != null && token.isNotEmpty,
      revision: row.revision,
      platform: row.platform,
      tokenUpdatedAt: row.tokenUpdatedAt,
      revokedAt: row.revokedAt,
      updatedAt: row.updatedAt,
    );
  }
}
