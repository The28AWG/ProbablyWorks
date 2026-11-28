import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/core/data/device_push_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  late MemorySecretStore secrets;
  late DevicePushRepository repository;

  setUp(() {
    db = openInMemoryDatabase();
    secrets = MemorySecretStore();
    repository = DevicePushRepository(db, secrets);
  });

  tearDown(() => db.close());

  test('registers a token without exposing it in the snapshot', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final saved = await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      at: at,
    );

    expect(saved.hasToken, isTrue);
    expect(saved.revision, 1);
    expect(saved.platform, 'android');
    expect(await secrets.read(devicePushTokenKey('phone')), 'fcm-token');

    final loaded = await repository.get('phone');
    expect(loaded?.hasToken, isTrue);
    expect(loaded?.policy, DevicePushPolicy.all);
    expect(await repository.tokenFor('phone'), 'fcm-token');
    expect((await repository.targets()).single.token, 'fcm-token');
  });

  test('re-registering the same token is idempotent', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final first = await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      at: at,
    );
    final second = await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      at: at.add(const Duration(hours: 1)),
    );

    expect(second.revision, first.revision);
    // SQLite возвращает дату в локальной зоне процесса, поэтому сравниваем
    // момент, а не флаг `isUtc`.
    expect(second.tokenUpdatedAt?.toUtc(), first.tokenUpdatedAt?.toUtc());
    expect((await repository.list()).single.hasToken, isTrue);
  });

  test('keeps policy preferences while replacing a token', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    await repository.registerToken(
      deviceId: 'phone',
      token: 'old',
      platform: 'android',
      at: at,
    );
    final saved = await repository.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(
        enabled: true,
        startMinutes: 23 * 60,
        endMinutes: 7 * 60,
        utcOffsetMinutes: 180,
      ),
      at: at,
      expectedRevision: 1,
    );
    expect(saved.policy, DevicePushPolicy.decisions);
    expect(saved.revision, 2);

    final replaced = await repository.registerToken(
      deviceId: 'phone',
      token: 'new',
      platform: 'android',
      at: at.add(const Duration(hours: 1)),
    );
    expect(replaced.policy, DevicePushPolicy.decisions);
    expect(replaced.quietHours.startMinutes, 23 * 60);
    expect(replaced.hasToken, isTrue);
    expect(replaced.revision, saved.revision + 1);
    expect(replaced.tokenUpdatedAt?.toUtc(), at.add(const Duration(hours: 1)));
  });

  test('a stale revision does not overwrite preferences', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    await repository.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(),
      at: at,
    );

    await expectLater(
      repository.savePreferences(
        deviceId: 'phone',
        policy: DevicePushPolicy.off,
        quietHours: const DeviceQuietHours(),
        at: at,
        expectedRevision: 0,
      ),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'device_push_conflict',
        ),
      ),
    );
    expect((await repository.get('phone'))?.policy, DevicePushPolicy.decisions);
  });

  test('revoking a token removes delivery but keeps preferences', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      at: at,
    );
    await repository.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(),
      at: at,
      expectedRevision: 1,
    );

    final revoked = await repository.revokeToken(
      deviceId: 'phone',
      at: at.add(const Duration(minutes: 5)),
    );
    expect(revoked?.hasToken, isFalse);
    expect(revoked?.revokedAt, isNotNull);
    expect(revoked?.policy, DevicePushPolicy.decisions);
    expect(await secrets.read(devicePushTokenKey('phone')), isNull);
    expect(await repository.tokenFor('phone'), isNull);
    expect(await repository.targets(), isEmpty);

    final again = await repository.registerToken(
      deviceId: 'phone',
      token: 'new-token',
      platform: 'android',
      at: at.add(const Duration(hours: 1)),
    );
    expect(again.revokedAt, isNull);
    expect(await repository.tokenFor('phone'), 'new-token');
  });

  test('targets skip records whose secret disappeared', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      at: at,
    );
    await secrets.delete(devicePushTokenKey('phone'));

    expect(await repository.targets(), isEmpty);
    expect((await repository.get('phone'))?.hasToken, isFalse);
  });

  test('registration keeps the platform and takes the zone offset', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token',
      platform: 'android',
      utcOffsetMinutes: 180,
      at: at,
    );

    // Повтор без платформы и смещения — обычный рефреш токена: подпись и зона
    // устройства от него теряться не должны.
    final refreshed = await repository.registerToken(
      deviceId: 'phone',
      token: 'fcm-token-2',
      platform: '',
      at: at.add(const Duration(hours: 1)),
    );
    expect(refreshed.platform, 'android');
    expect(refreshed.quietHours.utcOffsetMinutes, 180);

    final saved = await repository.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.all,
      quietHours: refreshed.quietHours,
      at: at.add(const Duration(hours: 2)),
      expectedRevision: refreshed.revision,
    );
    expect(saved.quietHours.utcOffsetMinutes, 180);
  });

  test('registration rejects a zone offset outside the day', () async {
    await expectLater(
      repository.registerToken(
        deviceId: 'phone',
        token: 'fcm-token',
        platform: 'android',
        utcOffsetMinutes: DeviceQuietHours.maxOffsetMinutes + 1,
        at: DateTime.utc(2026, 11, 28, 12),
      ),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'quiet_offset_out_of_range',
        ),
      ),
    );
    expect(await repository.get('phone'), isNull);
  });
}
