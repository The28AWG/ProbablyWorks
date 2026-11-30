import 'dart:io';

import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:test/test.dart';

import 'support/sync_harness.dart';

void main() {
  late SyncHarness harness;
  late SyncSession desktop;
  late SyncSession phone;

  setUp(() async {
    harness = SyncHarness();
    await harness.start();
    desktop = await harness.handshake(
      clientId: 'desktop',
      platform: 'linux',
      capabilities: const {
        'diffView': true,
        'terminal': true,
        'approvalActions': true,
      },
    );
    phone = await harness.handshake(
      clientId: 'phone',
      platform: 'android',
      capabilities: const {'approvalActions': true, 'camera': true},
    );
  });

  tearDown(() => harness.dispose());

  test(
    'a device request reaches only the capable device and returns a result',
    () async {
      final desktopEvents = await harness.openSse(desktop);
      addTearDown(desktopEvents.close);
      final start = harness.server.deviceRequests.request(
        action: DeviceRequestAction.openDiff,
        deviceKey: 'desktop',
        chatId: 'c1',
        title: 'Open the diff',
      );

      final requested = await desktopEvents.next('deviceRequested');
      expect(requested.data['requestId'], start.request.id);
      expect(requested.data['deviceId'], 'desktop');
      expect(requested.data['targetCapability'], 'diffView');
      expect(requested.data['action'], 'openDiff');

      final (phoneStatus, phoneBody) = await harness.request(
        phone,
        'GET',
        '/api/v1/client/device-requests',
      );
      expect(phoneStatus, HttpStatus.ok);
      expect(phoneBody, contains('supportsDeviceRequests'));
      expect(phoneBody, isNot(contains(start.request.id)));

      final (acceptStatus, acceptBody) = await harness.request(
        desktop,
        'POST',
        '/api/v1/client/device-requests/${start.request.id}/accept',
        body: {
          'result': {'opened': true},
        },
      );
      expect(acceptStatus, HttpStatus.ok);
      expect(acceptBody, contains('"status":"accepted"'));

      final outcome = await start.outcome;
      expect(outcome.status, DeviceRequestStatus.accepted);
      expect(outcome.result, {'opened': true});

      final resolved = await desktopEvents.next('deviceRequestResolved');
      expect(resolved.data['status'], 'accepted');
    },
  );

  test('a request to a device without the capability is rejected', () async {
    final (status, body) = await harness.request(
      desktop,
      'POST',
      '/api/v1/client/device-requests',
      body: {'action': 'openDiff', 'deviceId': 'phone', 'chatId': 'c1'},
    );

    expect(status, HttpStatus.conflict);
    expect(body, contains('device_capability_not_supported'));
  });

  test('a destructive request is rejected for an untrusted device', () async {
    final (status, body) = await harness.request(
      desktop,
      'POST',
      '/api/v1/client/device-requests',
      body: {'action': 'confirm', 'deviceId': 'desktop', 'chatId': 'c1'},
    );

    expect(status, HttpStatus.forbidden);
    expect(body, contains('device_not_trusted'));
  });

  test('the creation route is idempotent by requestId', () async {
    final body = {
      'action': 'openDiff',
      'deviceId': 'desktop',
      'requestId': 'stable-request',
      'chatId': 'c1',
    };
    final (firstStatus, first) = await harness.request(
      desktop,
      'POST',
      '/api/v1/client/device-requests',
      body: body,
    );
    final (secondStatus, second) = await harness.request(
      desktop,
      'POST',
      '/api/v1/client/device-requests',
      body: body,
    );

    expect(firstStatus, HttpStatus.accepted);
    expect(secondStatus, HttpStatus.accepted);
    expect(first, contains('"requestId":"stable-request"'));
    expect(second, contains('"requestId":"stable-request"'));
    expect(
      harness.server.deviceRequests.pendingForDevice('desktop'),
      hasLength(1),
    );
  });

  test('the snapshot carries only requests for this device', () async {
    harness.server.deviceRequests.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
    );
    harness.server.deviceRequests.request(
      action: DeviceRequestAction.screenshot,
      deviceKey: 'phone',
      chatId: 'c1',
    );

    final (desktopStatus, desktopBody) = await harness.request(
      desktop,
      'GET',
      '/api/v1/client/device-requests',
    );
    final (phoneStatus, phoneBody) = await harness.request(
      phone,
      'GET',
      '/api/v1/client/device-requests',
    );

    expect(desktopStatus, HttpStatus.ok);
    expect(desktopBody, contains('openDiff'));
    expect(desktopBody, isNot(contains('screenshot')));
    expect(phoneStatus, HttpStatus.ok);
    expect(phoneBody, contains('screenshot'));
    expect(phoneBody, isNot(contains('openDiff')));
  });
}
