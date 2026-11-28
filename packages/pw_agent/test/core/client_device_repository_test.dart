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
}
