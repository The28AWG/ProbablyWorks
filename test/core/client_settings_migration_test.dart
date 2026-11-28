import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';

final _now = DateTime.utc(2026, 11, 24, 12);

ClientSessionView _session(
  String id, {
  required bool current,
  String? deviceId,
}) => ClientSessionView(
  id: id,
  deviceId: deviceId ?? id,
  clientApp: 'ProbablyWorks',
  clientVersion: '2.0.0',
  clientBuild: '1',
  clientPlatform: 'linux',
  createdAt: _now,
  lastSeenAt: _now,
  expiresAt: _now.add(const Duration(minutes: 1)),
  focused: false,
  online: true,
  current: current,
);

void main() {
  late AppDatabase db;
  late SettingsRepository agent;

  setUp(() async {
    db = openInMemoryDatabase();
    agent = SettingsRepository(db);
    await agent.preload();
  });

  tearDown(() async {
    await db.close();
  });

  test('copies old UI keys without overwriting client values', () async {
    await agent.write(SettingsRepository.keyLanguage, 'ru');
    await agent.write(SettingsRepository.keyThemeMode, 'dark');
    await agent.write(SettingsRepository.keySidebarWidth, '320');
    await agent.write(ClientSettingsKeys.agentProfiles, '[{"id":"p-1"}]');
    final client = MemoryClientSettings({
      ClientSettingsKeys.themeMode: 'light',
    });

    await migrateClientSettings(client, agent);

    expect(client.values[ClientSettingsKeys.language], 'ru');
    expect(client.values[ClientSettingsKeys.themeMode], 'light');
    expect(client.values[ClientSettingsKeys.sidebarWidth], '320');
    expect(client.values[ClientSettingsKeys.agentProfiles], '[{"id":"p-1"}]');
  });

  test('remembers a new name only for the current device', () async {
    final client = MemoryClientSettings();

    await rememberCurrentDeviceName(
      settings: client,
      sessions: [_session('other', current: false, deviceId: 'install-2')],
      deviceId: 'install-2',
      name: 'Планшет',
    );
    expect(client.values, isEmpty);

    await rememberCurrentDeviceName(
      settings: client,
      sessions: [_session('s1', current: true, deviceId: 'install-1')],
      deviceId: 'install-1',
      name: 'Рабочий Mac',
    );
    expect(client.values[ClientSettingsKeys.deviceName], 'Рабочий Mac');
  });
}
