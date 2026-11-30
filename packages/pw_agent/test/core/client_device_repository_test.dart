import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/core/data/client_device_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:test/test.dart';

void main() {
  late AppDatabase db;
  late ClientDeviceRepository repository;

  setUp(() {
    db = openInMemoryDatabase();
    repository = ClientDeviceRepository(db);
  });

  tearDown(() => db.close());

  test('records a device with a header name and keeps first seen', () async {
    final first = await repository.recordSeen(
      id: 'install-1',
      name: 'Рабочий Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
    );
    expect(first.name, 'Рабочий Mac');
    expect(first.nameCustom, isFalse);
    expect(first.platform, 'macos');
    expect(first.firstSeenAt.toUtc(), DateTime.utc(2026, 11, 24, 10));

    final second = await repository.recordSeen(
      id: 'install-1',
      name: 'Рабочий Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.1.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 12),
    );
    expect(second.firstSeenAt.toUtc(), DateTime.utc(2026, 11, 24, 10));
    expect(second.lastSeenAt.toUtc(), DateTime.utc(2026, 11, 24, 12));
    expect(second.appVersion, '2.1.0');
  });

  test('falls back to app and platform when the header is empty', () async {
    final device = await repository.recordSeen(
      id: 'legacy',
      name: '',
      platform: 'linux',
      app: 'ProbablyWorks',
      appVersion: '1.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
    );

    expect(device.name, 'ProbablyWorks · linux');
  });

  test('keeps the manifest and does not erase it for an old client', () async {
    const manifest = DeviceCapabilities(
      approvalActions: true,
      maxPayload: 4096,
    );
    await repository.recordSeen(
      id: 'phone',
      name: 'Phone',
      platform: 'android',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
      capabilities: manifest,
    );
    expect((await repository.list()).single.capabilities, manifest);

    // Старый клиент не присылает поле: последний известный манифест остаётся,
    // иначе push потерял бы сведения о возможностях после отката версии.
    final after = await repository.recordSeen(
      id: 'phone',
      name: 'Phone',
      platform: 'android',
      app: 'ProbablyWorks',
      appVersion: '1.9.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 12),
    );
    expect(after.capabilities?.encode(), manifest.encode());
    expect((await repository.list()).single.capabilities?.maxPayload, 4096);
  });

  test(
    'a stale revision keeps the stored manifest and a newer one replaces it',
    () async {
      const newer = DeviceCapabilities(diffView: true, maxPayload: 4096);
      const older = DeviceCapabilities(approvalActions: true);

      await repository.recordSeen(
        id: 'phone',
        name: 'Phone',
        platform: 'android',
        app: 'ProbablyWorks',
        appVersion: '2.0.0',
        lastSeenAt: DateTime.utc(2026, 11, 24, 10),
        capabilities: newer,
        capabilitiesRevision: 2,
      );

      // Запоздавшее рукопожатие с меньшим номером не откатывает набор.
      final stale = await repository.recordSeen(
        id: 'phone',
        name: 'Phone',
        platform: 'android',
        app: 'ProbablyWorks',
        appVersion: '2.0.0',
        lastSeenAt: DateTime.utc(2026, 11, 24, 11),
        capabilities: older,
        capabilitiesRevision: 1,
      );
      expect(stale.capabilities?.encode(), newer.encode());
      expect(stale.capabilitiesRevision, 2);

      final fresh = await repository.recordSeen(
        id: 'phone',
        name: 'Phone',
        platform: 'android',
        app: 'ProbablyWorks',
        appVersion: '2.0.0',
        lastSeenAt: DateTime.utc(2026, 11, 24, 12),
        capabilities: older,
        capabilitiesRevision: 3,
      );
      expect(fresh.capabilities?.encode(), older.encode());
      expect(fresh.capabilitiesRevision, 3);
    },
  );

  test('a revision without a manifest does not advance the counter', () async {
    const manifest = DeviceCapabilities(diffView: true);
    await repository.recordSeen(
      id: 'phone',
      name: 'Phone',
      platform: 'android',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
      capabilities: manifest,
      capabilitiesRevision: 2,
    );

    final after = await repository.recordSeen(
      id: 'phone',
      name: 'Phone',
      platform: 'android',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 11),
      capabilitiesRevision: 5,
    );
    expect(after.capabilities?.encode(), manifest.encode());
    expect(after.capabilitiesRevision, 2);
  });

  test('updateCapabilities is monotonic per device', () async {
    const first = DeviceCapabilities(approvalActions: true);
    const second = DeviceCapabilities(diffView: true);
    await repository.recordSeen(
      id: 'phone',
      name: 'Phone',
      platform: 'android',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
      capabilities: first,
      capabilitiesRevision: 1,
    );

    final updated = await repository.updateCapabilities(
      id: 'phone',
      capabilities: second,
      revision: 2,
      at: DateTime.utc(2026, 11, 24, 11),
    );
    expect(updated?.capabilities?.encode(), second.encode());
    expect(updated?.capabilitiesRevision, 2);

    final stale = await repository.updateCapabilities(
      id: 'phone',
      capabilities: first,
      revision: 1,
      at: DateTime.utc(2026, 11, 24, 12),
    );
    expect(stale?.capabilities?.encode(), second.encode());
    expect(stale?.capabilitiesRevision, 2);
    expect(
      await repository.updateCapabilities(
        id: 'missing',
        capabilities: first,
        revision: 1,
        at: DateTime.utc(2026, 11, 24, 12),
      ),
      isNull,
    );
  });

  test('a custom name survives a later handshake', () async {
    await repository.recordSeen(
      id: 'install-1',
      name: 'Черновик',
      platform: 'linux',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
    );
    final renamed = await repository.rename('install-1', 'Планшет в гостиной');
    expect(renamed?.name, 'Планшет в гостиной');
    expect(renamed?.nameCustom, isTrue);

    final after = await repository.recordSeen(
      id: 'install-1',
      name: 'Другое имя',
      platform: 'linux',
      app: 'ProbablyWorks',
      appVersion: '2.1.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 12),
    );
    expect(after.name, 'Планшет в гостиной');
  });

  test('touch never moves last seen backwards', () async {
    await repository.recordSeen(
      id: 'install-1',
      name: 'Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 12),
    );

    await repository.touch('install-1', DateTime.utc(2026, 11, 24, 11));
    expect(
      (await repository.list()).single.lastSeenAt.toUtc(),
      DateTime.utc(2026, 11, 24, 12),
    );

    await repository.touch('install-1', DateTime.utc(2026, 11, 24, 13));
    expect(
      (await repository.list()).single.lastSeenAt.toUtc(),
      DateTime.utc(2026, 11, 24, 13),
    );
  });

  test('header names are truncated by characters, not code units', () async {
    final device = await repository.recordSeen(
      id: 'emoji',
      name: '😀' * 65,
      platform: 'linux',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
    );

    expect(device.name, '😀' * 64);
    expect(() => repository.rename('emoji', '😀' * 65), throwsArgumentError);
  });

  test('renaming an unknown device does nothing', () async {
    expect(await repository.rename('missing', 'Name'), isNull);
    expect(await repository.list(), isEmpty);
  });

  test('invalid names are rejected without touching the registry', () async {
    await repository.recordSeen(
      id: 'install-1',
      name: 'Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 12),
    );

    expect(() => repository.rename('install-1', '   '), throwsArgumentError);
    expect(() => repository.rename('install-1', 'a' * 65), throwsArgumentError);
    expect((await repository.list()).single.name, 'Mac');
  });

  test('trust survives a later handshake and can be revoked', () async {
    await repository.recordSeen(
      id: 'install-1',
      name: 'Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.0.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 10),
    );
    const hash =
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    final trusted = await repository.setTrust(
      id: 'install-1',
      credentialHash: hash,
      at: DateTime.utc(2026, 11, 24, 12),
    );
    expect(trusted?.trusted, isTrue);
    expect(trusted?.trustedAt?.toUtc(), DateTime.utc(2026, 11, 24, 12));
    // Сопряжение выдаёт только безопасный минимум и поднимает ревизию.
    expect(trusted?.approvalPolicy, DeviceApprovalPolicy.safe);
    expect(trusted?.approvalPolicyRevision, 1);
    expect(await repository.verifyTrust('install-1', hash), isTrue);
    expect(await repository.verifyTrust('install-1', 'b' * 64), isFalse);
    expect(await repository.hasTrustedDevices(), isTrue);

    // Новое рукопожатие обновляет описание, но не снимает доверие.
    final after = await repository.recordSeen(
      id: 'install-1',
      name: 'Mac',
      platform: 'macos',
      app: 'ProbablyWorks',
      appVersion: '2.1.0',
      lastSeenAt: DateTime.utc(2026, 11, 24, 13),
    );
    expect(after.trusted, isTrue);
    expect(after.trustedAt?.toUtc(), DateTime.utc(2026, 11, 24, 12));
    expect(after.approvalPolicy, DeviceApprovalPolicy.safe);

    final revoked = await repository.revokeTrust('install-1');
    expect(revoked?.trusted, isFalse);
    expect(revoked?.trustedAt, isNull);
    expect(revoked?.approvalPolicy, DeviceApprovalPolicy.none);
    expect(revoked?.approvalPolicyRevision, greaterThan(1));
    expect(await repository.verifyTrust('install-1', hash), isFalse);
    expect(await repository.hasTrustedDevices(), isFalse);
  });

  test(
    'approval policy is changed with a revision and reset on revoke',
    () async {
      await repository.recordSeen(
        id: 'install-1',
        name: 'Mac',
        platform: 'macos',
        app: 'ProbablyWorks',
        appVersion: '2.0.0',
        lastSeenAt: DateTime.utc(2026, 11, 24, 10),
      );
      final trusted = await repository.setTrust(
        id: 'install-1',
        credentialHash: 'a' * 64,
        at: DateTime.utc(2026, 11, 24, 11),
      );
      expect(trusted?.approvalPolicyRevision, 1);

      final granted = await repository.setApprovalPolicy(
        id: 'install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: 1,
      );
      expect(granted?.approvalPolicy, DeviceApprovalPolicy.destructive);
      expect(granted?.approvalPolicyRevision, 2);

      // Устаревшее окно не перезаписывает уже выданное право.
      expect(
        () => repository.setApprovalPolicy(
          id: 'install-1',
          policy: DeviceApprovalPolicy.none,
          expectedRevision: 1,
        ),
        throwsA(isA<DeviceApprovalPolicyRevisionConflict>()),
      );
      expect(
        (await repository.list()).single.approvalPolicy,
        DeviceApprovalPolicy.destructive,
      );

      final revoked = await repository.revokeTrust('install-1');
      expect(revoked?.approvalPolicy, DeviceApprovalPolicy.none);
      expect(revoked?.approvalPolicyRevision, 3);

      // Повторное сопряжение начинает заново с safe.
      final repaired = await repository.setTrust(
        id: 'install-1',
        credentialHash: 'b' * 64,
        at: DateTime.utc(2026, 11, 24, 12),
      );
      expect(repaired?.approvalPolicy, DeviceApprovalPolicy.safe);
      expect(repaired?.approvalPolicyRevision, 4);
    },
  );

  test('trust configuration uses a revision', () async {
    expect(await repository.trustConfig(), const DeviceTrustConfig());

    final first = await repository.setTrustRequired(required: true);
    expect(first.required, isTrue);
    expect(first.revision, 1);

    expect(
      () => repository.setTrustRequired(required: false, expectedRevision: 0),
      throwsA(isA<DeviceTrustRevisionConflict>()),
    );
    final second = await repository.setTrustRequired(
      required: false,
      expectedRevision: 1,
    );
    expect(second.required, isFalse);
    expect(second.revision, 2);
  });

  test('a recovery key is stored as a hash and can be burned', () async {
    final hash = 'c' * 64;
    final config = await repository.setTrustRequired(
      required: true,
      recoveryHash: hash,
    );
    expect(config.recoveryKeySet, isTrue);
    expect((await repository.trustConfig()).recoveryKeySet, isTrue);
    expect(await repository.hasRecoveryKey(), isTrue);
    expect(await repository.verifyRecoveryKey(hash), isTrue);
    expect(await repository.verifyRecoveryKey('d' * 64), isFalse);

    final disabled = await repository.setTrustRequired(
      required: false,
      clearRecovery: true,
    );
    expect(disabled.recoveryKeySet, isFalse);
    expect(await repository.hasRecoveryKey(), isFalse);
    expect(await repository.verifyRecoveryKey(hash), isFalse);
  });
}
