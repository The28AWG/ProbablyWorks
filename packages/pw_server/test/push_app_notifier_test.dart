import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/data/device_push_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/notify/push_service.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_server/pw_server.dart';
import 'package:pw_server/src/daemon/push_app_notifier.dart';
import 'package:test/test.dart';

final class _FakeClient extends http.BaseClient {
  _FakeClient(this.statusCode);

  final int statusCode;
  final requests = <http.Request>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request as http.Request);
    return http.StreamedResponse(Stream.value(const <int>[]), statusCode);
  }
}

void main() {
  late AppDatabase db;
  late SettingsRepository settings;
  late MemorySecretStore secrets;
  late _FakeClient client;
  late PushService push;

  setUp(() async {
    db = openInMemoryDatabase();
    settings = SettingsRepository(db);
    await settings.preload();
    secrets = MemorySecretStore();
    client = _FakeClient(204);
    push = PushService.withClient(settings, secrets, client);
    await push.save(
      const PushSettings(enabled: true, relayUrl: 'https://relay.test'),
      token: 'relay-token',
    );
  });

  tearDown(() async {
    await db.close();
  });

  test('a shared pause suppresses push delivery', () async {
    final notifier = PushAppNotifier(() => push, isPaused: () => true);

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Fix login',
    );

    expect(client.requests, isEmpty);
  });

  test('push is delivered again after the pause ends', () async {
    final notifier = PushAppNotifier(() => push, isPaused: () => false);

    await notifier.notify(kind: AgentNoticeKind.attentionDigest, chatTitle: '');

    expect(client.requests, hasLength(1));
  });

  test('passes the stable notice id to the relay', () async {
    final notifier = PushAppNotifier(() => push, isPaused: () => false);

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Fix login',
      chatId: 'c1',
      approvalId: 'a1',
      noticeId: 'local:approvalNeeded:a1',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['noticeId'], 'local:approvalNeeded:a1');
    expect(body['approvalId'], 'a1');
    expect(body['groupKey'], 'local:approvalNeeded:c1');
  });

  test('closing a card cancels its push by notice id', () async {
    final notifier = PushAppNotifier(() => push, isPaused: () => false);

    await notifier.cancel('local:approvalNeeded:a1');

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['event'], 'cancel');
    expect(body['noticeId'], 'local:approvalNeeded:a1');
  });

  test('an open but idle chat does not suppress push', () async {
    var now = DateTime.utc(2026, 11, 27, 12);
    final sessions = ClientSessionRegistry(
      ttl: const Duration(minutes: 30),
      sweepInterval: const Duration(hours: 1),
      now: () => now,
    );
    addTearDown(sessions.dispose);
    final session = sessions.handshake(
      info: const ClientSessionInfo(
        deviceId: 'device-a',
        clientId: 'client-a',
        app: 'ProbablyWorks',
        package: 'probably_works',
        version: '1.0.0',
        build: '1',
        platform: 'linux',
      ),
    );
    sessions.updatePresence(
      session.id,
      focused: true,
      activeChatId: 'c1',
      visibility: 'foreground',
      visibilitySpecified: true,
      lastInteractionAt: now,
      interactionSpecified: true,
    );
    final notifier = PushAppNotifier(
      () => push,
      clientSessions: sessions,
      isPaused: () => false,
    );

    // Пользователь смотрит чат: уведомление не нужно.
    await notifier.notify(
      kind: AgentNoticeKind.turnFinished,
      chatTitle: 'Fix login',
      chatId: 'c1',
    );
    expect(client.requests, isEmpty);

    // Окно осталось открытым, но пользователь давно ушёл. Раньше такой фокус
    // навсегда подавлял push; теперь уведомление уходит.
    now = now.add(const Duration(minutes: 6));
    await notifier.notify(
      kind: AgentNoticeKind.turnFinished,
      chatTitle: 'Fix login',
      chatId: 'c1',
    );
    expect(client.requests, hasLength(1));
  });

  test(
    'uses the legacy broadcast until a device token is registered',
    () async {
      final devices = DevicePushRepository(db, secrets);
      final notifier = PushAppNotifier(
        () => push,
        pushDevices: () => devices,
        isPaused: () => false,
      );

      await notifier.notify(kind: AgentNoticeKind.turnFinished, chatTitle: 'X');

      final body =
          jsonDecode(client.requests.single.body) as Map<String, dynamic>;
      expect(body.containsKey('deviceTokens'), isFalse);
    },
  );

  test('preferences without a token keep the legacy broadcast', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(),
      at: at,
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      isPaused: () => false,
    );

    await notifier.notify(kind: AgentNoticeKind.turnFinished, chatTitle: 'X');

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body.containsKey('deviceTokens'), isFalse);
  });

  test('routes each event only to devices whose policy accepts it', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'desktop',
      token: 'desktop-token',
      platform: 'linux',
      at: at,
    );
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    await devices.savePreferences(
      deviceId: 'phone',
      policy: DevicePushPolicy.decisions,
      quietHours: const DeviceQuietHours(),
      at: at,
      expectedRevision: 1,
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.turnFinished,
      chatTitle: 'Done',
    );
    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
    );

    final completion =
        jsonDecode(client.requests.first.body) as Map<String, dynamic>;
    expect(completion['deviceTokens'], ['desktop-token']);
    final approval =
        jsonDecode(client.requests.last.body) as Map<String, dynamic>;
    expect(approval['deviceTokens'], ['desktop-token', 'phone-token']);
  });

  test('a device that is only a monitor does not receive push', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    for (final id in ['desktop', 'tablet']) {
      await devices.registerToken(
        deviceId: id,
        token: '$id-token',
        platform: id,
        at: at,
      );
    }
    final sessions = ClientSessionRegistry(
      ttl: const Duration(minutes: 30),
      sweepInterval: const Duration(hours: 1),
      now: () => at,
    );
    addTearDown(sessions.dispose);
    sessions.handshake(
      info: const ClientSessionInfo(
        deviceId: 'tablet-device',
        clientId: 'tablet',
        app: 'ProbablyWorks',
        package: 'probably_works',
        version: '1.0.0',
        build: '1',
        platform: 'android',
      ),
      mode: ClientSessionMode.monitor,
    );
    final notifier = PushAppNotifier(
      () => push,
      clientSessions: sessions,
      pushDevices: () => devices,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(kind: AgentNoticeKind.turnFinished, chatTitle: 'X');

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['deviceTokens'], ['desktop-token']);
  });

  test(
    'a quiet device is skipped while another device still receives',
    () async {
      final at = DateTime.utc(2026, 11, 28, 23, 30);
      final devices = DevicePushRepository(db, secrets);
      for (final id in ['desktop', 'phone']) {
        await devices.registerToken(
          deviceId: id,
          token: '$id-token',
          platform: id,
          at: at,
        );
      }
      await devices.savePreferences(
        deviceId: 'phone',
        policy: DevicePushPolicy.all,
        quietHours: const DeviceQuietHours(
          enabled: true,
          startMinutes: 22 * 60,
          endMinutes: 8 * 60,
        ),
        at: at,
        expectedRevision: 1,
      );
      final notifier = PushAppNotifier(
        () => push,
        pushDevices: () => devices,
        isPaused: () => false,
        now: () => at,
      );

      await notifier.notify(
        kind: AgentNoticeKind.approvalNeeded,
        chatTitle: 'Approve',
      );

      final body =
          jsonDecode(client.requests.single.body) as Map<String, dynamic>;
      expect(body['deviceTokens'], ['desktop-token']);
    },
  );

  test(
    'a device that already sees the chat is skipped, others are not',
    () async {
      final at = DateTime.utc(2026, 11, 28, 12);
      final sessions = ClientSessionRegistry(
        ttl: const Duration(minutes: 30),
        sweepInterval: const Duration(hours: 1),
        now: () => at,
      );
      addTearDown(sessions.dispose);
      final session = sessions.handshake(
        info: const ClientSessionInfo(
          deviceId: 'phone-device',
          clientId: 'phone',
          app: 'ProbablyWorks',
          package: 'probably_works',
          version: '1.0.0',
          build: '1',
          platform: 'android',
        ),
      );
      sessions.updatePresence(
        session.id,
        focused: true,
        activeChatId: 'c1',
        visibility: 'foreground',
        visibilitySpecified: true,
        lastInteractionAt: at,
        interactionSpecified: true,
      );
      final devices = DevicePushRepository(db, secrets);
      for (final id in ['desktop', 'phone']) {
        await devices.registerToken(
          deviceId: id,
          token: '$id-token',
          platform: id,
          at: at,
        );
      }
      final notifier = PushAppNotifier(
        () => push,
        clientSessions: sessions,
        pushDevices: () => devices,
        isPaused: () => false,
        now: () => at,
      );

      await notifier.notify(
        kind: AgentNoticeKind.turnFinished,
        chatTitle: 'Chat',
        chatId: 'c1',
      );

      final body =
          jsonDecode(client.requests.single.body) as Map<String, dynamic>;
      expect(body['deviceTokens'], ['desktop-token']);
    },
  );

  test(
    'a destructive approval keeps approve only on a destructive device',
    () async {
      final at = DateTime.utc(2026, 11, 28, 12);
      final devices = DevicePushRepository(db, secrets);
      for (final id in ['desktop', 'phone']) {
        await devices.registerToken(
          deviceId: id,
          token: '$id-token',
          platform: id,
          at: at,
        );
      }
      final registry = _ManifestDeviceStore(
        {
          'desktop': const DeviceCapabilities(approvalActions: true),
          'phone': const DeviceCapabilities(approvalActions: true),
        },
        trusted: const {'desktop'},
      );
      final notifier = PushAppNotifier(
        () => push,
        pushDevices: () => devices,
        clientDevices: () => registry,
        approvalRisk: (_) => ApprovalRisk.destructive,
        isPaused: () => false,
        now: () => at,
      );

      await notifier.notify(
        kind: AgentNoticeKind.approvalNeeded,
        chatTitle: 'Approve',
        approvalId: 'a1',
      );

      expect(client.requests, hasLength(2));
      final bodies = [
        for (final request in client.requests)
          jsonDecode(request.body) as Map<String, dynamic>,
      ];
      final desktop = bodies.firstWhere(
        (body) => (body['deviceTokens'] as List).contains('desktop-token'),
      );
      final phone = bodies.firstWhere(
        (body) => (body['deviceTokens'] as List).contains('phone-token'),
      );
      expect(desktop['actions'], ['approve', 'deny', 'open']);
      // Телефон не сопряжён: approve сервер отклонит, но отказ доступен всегда.
      expect(phone['actions'], ['deny', 'open']);
    },
  );

  test('a device with the none policy gets no approve in push', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    final registry = _ManifestDeviceStore(
      {'phone': const DeviceCapabilities(approvalActions: true)},
      policies: const {'phone': DeviceApprovalPolicy.none},
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => registry,
      approvalRisk: (_) => ApprovalRisk.write,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      approvalId: 'a-none',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['actions'], ['deny', 'open']);
  });

  test('a safe device gets no approve for a destructive push', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    final registry = _ManifestDeviceStore(
      {'phone': const DeviceCapabilities(approvalActions: true)},
      policies: const {'phone': DeviceApprovalPolicy.safe},
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => registry,
      approvalRisk: (_) => ApprovalRisk.destructive,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      approvalId: 'a-safe-destructive',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['actions'], ['deny', 'open']);
  });

  test('a destructive device gets approve for a destructive push', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'desktop',
      token: 'desktop-token',
      platform: 'linux',
      at: at,
    );
    final registry = _ManifestDeviceStore(
      {'desktop': const DeviceCapabilities(approvalActions: true)},
      policies: const {'desktop': DeviceApprovalPolicy.destructive},
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => registry,
      approvalRisk: (_) => ApprovalRisk.destructive,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      approvalId: 'a-destructive-device',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['actions'], ['approve', 'deny', 'open']);
  });

  test('a safe approval keeps approve on a safe-policy device', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    final registry = _ManifestDeviceStore(
      {'phone': const DeviceCapabilities(approvalActions: true)},
      policies: const {'phone': DeviceApprovalPolicy.safe},
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => registry,
      approvalRisk: (_) => ApprovalRisk.write,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      approvalId: 'a2',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['actions'], ['approve', 'deny', 'open']);
  });

  test('a destructive approval hides approve in the broadcast mode', () async {
    final notifier = PushAppNotifier(
      () => push,
      isPaused: () => false,
      approvalRisk: (_) => ApprovalRisk.destructive,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      approvalId: 'a3',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    // Общая рассылка не знает, сопряжён ли получатель: не обещаем approve,
    // но оставляем отказ.
    expect(body['actions'], ['deny', 'open']);
  });

  test('tailors approval actions to each device manifest', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    for (final id in ['desktop', 'phone']) {
      await devices.registerToken(
        deviceId: id,
        token: '$id-token',
        platform: id,
        at: at,
      );
    }
    final manifests = _ManifestDeviceStore(
      {
        'desktop': const DeviceCapabilities(approvalActions: true),
        'phone': const DeviceCapabilities(maxPayload: 8 * 1024),
      },
      policies: const {'desktop': DeviceApprovalPolicy.safe},
    );
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => manifests,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      detail: 'long details',
    );

    expect(client.requests, hasLength(2));
    final bodies = [
      for (final request in client.requests)
        jsonDecode(request.body) as Map<String, dynamic>,
    ];
    final desktop = bodies.firstWhere(
      (body) => (body['deviceTokens'] as List).contains('desktop-token'),
    );
    final phone = bodies.firstWhere(
      (body) => (body['deviceTokens'] as List).contains('phone-token'),
    );
    expect(desktop['actions'], ['approve', 'deny', 'open']);
    expect(desktop['detail'], 'long details');
    expect(phone['actions'], ['open']);
  });

  test('a tiny payload limit drops optional push fields', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    final manifests = _ManifestDeviceStore({
      'phone': const DeviceCapabilities(approvalActions: true, maxPayload: 1),
    });
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      clientDevices: () => manifests,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      detail: 'very long details',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['detail'], isNull);
    expect(body['actions'], ['open']);
    expect(body['deviceTokens'], ['phone-token']);
  });

  test('targeted push merges capabilities of live sessions', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    await devices.registerToken(
      deviceId: 'phone',
      token: 'phone-token',
      platform: 'android',
      at: at,
    );
    // Сохранённая запись узкая: без живой сессии push не обещал бы действия
    // и обрезал бы описание. Живые окна устройства умеют больше.
    final manifests = _ManifestDeviceStore(
      {'phone': const DeviceCapabilities(maxPayload: 1)},
      policies: const {'phone': DeviceApprovalPolicy.safe},
    );
    final registry = ClientSessionRegistry(
      now: () => at,
      sweepInterval: const Duration(hours: 1),
    );
    addTearDown(registry.dispose);
    const info = ClientSessionInfo(
      deviceId: 'phone-device',
      clientId: 'phone',
      app: 'ProbablyWorks',
      package: 'probably_works',
      version: '1.0.0',
      build: '1',
      platform: 'android',
    );
    registry
      ..handshake(
        info: info,
        capabilities: const DeviceCapabilities(diffView: true),
        capabilitiesRevision: 1,
      )
      ..handshake(
        info: info,
        capabilities: const DeviceCapabilities(
          approvalActions: true,
          maxPayload: 4096,
        ),
        capabilitiesRevision: 2,
      );
    final notifier = PushAppNotifier(
      () => push,
      clientSessions: registry,
      pushDevices: () => devices,
      clientDevices: () => manifests,
      isPaused: () => false,
      now: () => at,
    );

    await notifier.notify(
      kind: AgentNoticeKind.approvalNeeded,
      chatTitle: 'Approve',
      detail: 'details that fit the wider transport',
    );

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['detail'], 'details that fit the wider transport');
    expect(body['actions'], containsAll(['open', 'approve']));
    expect(body['deviceTokens'], ['phone-token']);
  });

  test('cancel reaches every registered device', () async {
    final at = DateTime.utc(2026, 11, 28, 12);
    final devices = DevicePushRepository(db, secrets);
    for (final id in ['desktop', 'phone']) {
      await devices.registerToken(
        deviceId: id,
        token: '$id-token',
        platform: id,
        at: at,
      );
    }
    final notifier = PushAppNotifier(
      () => push,
      pushDevices: () => devices,
      isPaused: () => false,
    );

    await notifier.cancel('local:approvalNeeded:a1');

    final body =
        jsonDecode(client.requests.single.body) as Map<String, dynamic>;
    expect(body['event'], 'cancel');
    expect(body['deviceTokens'], ['desktop-token', 'phone-token']);
  });
}

/// Реестр устройств только с манифестами: push-тестам нужен один метод.
final class _ManifestDeviceStore implements ClientDeviceStore {
  _ManifestDeviceStore(
    this.manifests, {
    this.trusted = const <String>{},
    this.policies = const <String, DeviceApprovalPolicy>{},
  });

  final Map<String, DeviceCapabilities> manifests;

  /// Ключи устройств, прошедших сопряжение.
  final Set<String> trusted;

  /// Явные политики подтверждений. Без записи устройство считается `none`.
  final Map<String, DeviceApprovalPolicy> policies;

  @override
  Future<List<ClientDevice>> list() async => [
    for (final entry in manifests.entries)
      ClientDevice(
        id: entry.key,
        name: entry.key,
        platform: entry.key,
        app: 'ProbablyWorks',
        appVersion: '1.0.0',
        firstSeenAt: DateTime.utc(2026, 11, 28),
        lastSeenAt: DateTime.utc(2026, 11, 28),
        capabilities: entry.value,
        approvalPolicy:
            policies[entry.key] ??
            (trusted.contains(entry.key)
                ? DeviceApprovalPolicy.destructive
                : DeviceApprovalPolicy.none),
        trusted: trusted.contains(entry.key),
      ),
  ];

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
  }) => throw UnimplementedError();

  @override
  Future<ClientDevice?> updateCapabilities({
    required String id,
    required DeviceCapabilities capabilities,
    required int revision,
    required DateTime at,
  }) async => null;

  @override
  Future<ClientDevice?> rename(String id, String name) async => null;

  @override
  Future<void> touch(String id, DateTime lastSeenAt) => Future<void>.value();

  @override
  Future<ClientDevice?> setTrust({
    required String id,
    required String credentialHash,
    required DateTime at,
  }) async => null;

  @override
  Future<ClientDevice?> setApprovalPolicy({
    required String id,
    required DeviceApprovalPolicy policy,
    required int expectedRevision,
  }) async => null;

  @override
  Future<ClientDevice?> revokeTrust(String id) async => null;

  @override
  Future<bool> verifyTrust(String id, String credentialHash) async => false;

  @override
  Future<bool> isTrusted(String id) async => false;

  @override
  Future<bool> hasTrustedDevices({String? exceptId}) async => false;

  @override
  Future<DeviceTrustConfig> trustConfig() async => const DeviceTrustConfig();

  @override
  Future<DeviceTrustConfig> setTrustRequired({
    required bool required,
    int? expectedRevision,
    String? recoveryHash,
    bool clearRecovery = false,
  }) async => DeviceTrustConfig(
    required: required,
    revision: 1,
    recoveryKeySet: !clearRecovery && (recoveryHash?.isNotEmpty ?? false),
  );

  @override
  Future<bool> hasRecoveryKey() async => false;

  @override
  Future<bool> verifyRecoveryKey(String hash) async => false;
}
