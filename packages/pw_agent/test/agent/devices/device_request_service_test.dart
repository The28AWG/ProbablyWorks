import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late DeviceRequestService service;
  var ids = 0;

  DeviceCapabilities capabilities({
    bool diffView = true,
    bool camera = false,
  }) => DeviceCapabilities(
    diffView: diffView,
    terminal: true,
    camera: camera,
    approvalActions: true,
  );

  DeviceRequestTargetResult resolve(DeviceRequestTargetQuery query) {
    final targets = [
      const DeviceRequestTarget(
        deviceKey: 'desktop',
        deviceName: 'Work Mac',
        capabilities: DeviceCapabilities(
          diffView: true,
          terminal: true,
          approvalActions: true,
        ),
        trusted: true,
        mayApproveDestructive: true,
      ),
      const DeviceRequestTarget(
        deviceKey: 'safe-desktop',
        deviceName: 'Safe Mac',
        capabilities: DeviceCapabilities(
          diffView: true,
          terminal: true,
          approvalActions: true,
        ),
        trusted: true,
      ),
      const DeviceRequestTarget(
        deviceKey: 'laptop',
        deviceName: 'Laptop',
        capabilities: DeviceCapabilities(
          diffView: true,
          terminal: true,
          approvalActions: true,
        ),
        trusted: true,
      ),
      DeviceRequestTarget(
        deviceKey: 'phone',
        deviceName: 'iPhone',
        capabilities: capabilities(diffView: false, camera: true),
        trusted: false,
      ),
    ];
    final hint = query.deviceHint?.toLowerCase() ?? '';
    final filtered = switch (query) {
      DeviceRequestTargetQuery(deviceKey: final key?) => [
        for (final item in targets)
          if (item.deviceKey == key) item,
      ],
      _ when hint.isNotEmpty => [
        for (final item in targets)
          if (item.deviceKey.toLowerCase().contains(hint) ||
              item.deviceName.toLowerCase().contains(hint))
            item,
      ],
      _ => targets,
    };
    if (filtered.isEmpty) {
      return const DeviceRequestTargetResult.failure(
        DeviceRequestProblem.deviceNotFound,
      );
    }
    for (final item in filtered) {
      if (item.supports(query.capability)) {
        return DeviceRequestTargetResult.found(item);
      }
    }
    return const DeviceRequestTargetResult.failure(
      DeviceRequestProblem.capabilityUnsupported,
    );
  }

  setUp(() {
    now = DateTime.utc(2026, 12, 1, 12);
    ids = 0;
    service = DeviceRequestService.withClock(
      now: () => now,
      idGenerator: () => 'req-${++ids}',
      sweepInterval: Duration.zero,
    )..resolveTarget = resolve;
  });

  tearDown(() => service.dispose());

  test('a request is addressed only to a device with the capability', () {
    final start = service.request(action: DeviceRequestAction.openDiff);

    expect(start.request.deviceKey, 'desktop');
    expect(start.request.capability, DeviceRequestCapability.diffView);
    expect(service.pendingForDevice('desktop'), hasLength(1));
    expect(service.pendingForDevice('phone'), isEmpty);
  });

  test('a destructive request is rejected for an untrusted device', () {
    expect(
      () => service.request(
        action: DeviceRequestAction.confirm,
        deviceKey: 'phone',
      ),
      throwsA(
        isA<DeviceRequestException>().having(
          (error) => error.problem,
          'problem',
          DeviceRequestProblem.untrustedDevice,
        ),
      ),
    );
  });

  test('a destructive request is rejected by a trusted safe policy', () {
    expect(
      () => service.request(
        action: DeviceRequestAction.confirm,
        deviceKey: 'safe-desktop',
      ),
      throwsA(
        isA<DeviceRequestException>().having(
          (error) => error.problem,
          'problem',
          DeviceRequestProblem.destructiveForbidden,
        ),
      ),
    );
  });

  test('accept rejects a destructive card for a safe policy', () {
    final start = service.request(
      action: DeviceRequestAction.openTerminal,
      deviceKey: 'desktop',
    );

    expect(
      () => service.accept(
        start.request.id,
        deviceKey: 'desktop',
        capabilities: capabilities(),
        trusted: true,
        mayApproveDestructive: false,
      ),
      throwsA(
        isA<DeviceRequestException>().having(
          (error) => error.problem,
          'problem',
          DeviceRequestProblem.destructiveForbidden,
        ),
      ),
    );
    expect(service.pendingForDevice('desktop'), hasLength(1));
  });

  test('a different payload on the same device is a new request', () {
    final first = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
      payload: const {'path': 'lib/a.dart'},
    );
    final second = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
      payload: const {'path': 'lib/b.dart'},
    );
    final repeat = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
      payload: const {'path': 'lib/a.dart'},
    );

    expect(second.request.id, isNot(first.request.id));
    expect(repeat.request.id, first.request.id);
    expect(
      service
          .pendingForDevice('desktop')
          .where((request) => request.chatId == 'c1'),
      hasLength(2),
    );
  });

  test('the device hint is part of the repeat key', () {
    final desktop = service.request(
      action: DeviceRequestAction.openDiff,
      chatId: 'c1',
      deviceHint: 'Work Mac',
    );
    final laptop = service.request(
      action: DeviceRequestAction.openDiff,
      chatId: 'c1',
      deviceHint: 'Laptop',
    );

    expect(desktop.request.deviceKey, 'desktop');
    expect(laptop.request.deviceKey, 'laptop');
    expect(laptop.request.id, isNot(desktop.request.id));
  });

  test('accept completes the agent future and is idempotent', () async {
    final start = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
      title: 'Open the diff',
    );

    final accepted = service.accept(
      start.request.id,
      deviceKey: 'desktop',
      capabilities: capabilities(),
      trusted: true,
      mayApproveDestructive: true,
      result: const {'opened': true},
    );
    final outcome = await start.outcome;

    expect(accepted.accepted, isTrue);
    expect(outcome.accepted, isTrue);
    expect(outcome.result, {'opened': true});
    expect(service.pendingForDevice('desktop'), isEmpty);
    expect(
      service
          .accept(
            start.request.id,
            deviceKey: 'desktop',
            capabilities: capabilities(),
            trusted: true,
            mayApproveDestructive: true,
          )
          .accepted,
      isTrue,
    );
  });

  test(
    'decline completes the agent future and keeps refusal available',
    () async {
      final start = service.request(
        action: DeviceRequestAction.openDiff,
        deviceKey: 'desktop',
      );

      service.decline(
        start.request.id,
        deviceKey: 'desktop',
        reason: 'not now',
      );
      final outcome = await start.outcome;

      expect(outcome.status, DeviceRequestStatus.declined);
      expect(outcome.reason, 'not now');
      expect(
        service.decline(start.request.id, deviceKey: 'desktop').status,
        DeviceRequestStatus.declined,
      );
    },
  );

  test('an expired request completes as expired and leaves the card', () async {
    final start = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
    );

    now = now.add(const Duration(minutes: 3));
    service.sweep();
    final outcome = await start.outcome;

    expect(outcome.status, DeviceRequestStatus.expired);
    expect(service.pendingForDevice('desktop'), isEmpty);
  });

  test('the same request id returns the first request instead of a second', () {
    final first = service.request(
      action: DeviceRequestAction.openDiff,
      requestId: 'stable',
      deviceKey: 'desktop',
    );
    final second = service.request(
      action: DeviceRequestAction.openDiff,
      requestId: 'stable',
      deviceKey: 'desktop',
      title: 'Another title',
    );

    expect(second.request.id, first.request.id);
    expect(service.pendingForDevice('desktop'), hasLength(1));
  });

  test('a repeated action for the same chat does not create a second card', () {
    final first = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
    );
    final second = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
    );

    expect(second.request.id, first.request.id);
    expect(service.pendingForDevice('desktop'), hasLength(1));
  });

  test('a request on another device does not accept the card', () {
    final start = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
    );

    expect(
      () => service.accept(
        start.request.id,
        deviceKey: 'phone',
        capabilities: capabilities(diffView: false),
        trusted: false,
        mayApproveDestructive: false,
      ),
      throwsA(
        isA<DeviceRequestException>().having(
          (error) => error.problem,
          'problem',
          DeviceRequestProblem.wrongDevice,
        ),
      ),
    );
  });

  test('an oversized payload is rejected before the card is created', () {
    expect(
      () => service.request(
        action: DeviceRequestAction.openDiff,
        payload: {'diff': 'x' * DeviceRequestService.maxPayloadChars},
      ),
      throwsA(
        isA<DeviceRequestException>().having(
          (error) => error.problem,
          'problem',
          DeviceRequestProblem.payloadTooLarge,
        ),
      ),
    );
    expect(service.pendingForDevice('desktop'), isEmpty);
  });

  test('a deleted chat cancels its pending requests', () async {
    final start = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
      chatId: 'c1',
    );

    final cancelled = service.cleanupChat('c1', reason: 'chat_deleted');
    final outcome = await start.outcome;

    expect(cancelled.map((item) => item.id), [start.request.id]);
    expect(outcome.status, DeviceRequestStatus.cancelled);
    expect(outcome.reason, 'chat_deleted');
  });

  test('a device that disappears cancels its requests', () async {
    final start = service.request(
      action: DeviceRequestAction.openDiff,
      deviceKey: 'desktop',
    );

    service.cleanupDevice('desktop', reason: 'session_gone');

    expect((await start.outcome).status, DeviceRequestStatus.cancelled);
    expect(service.pendingForDevice('desktop'), isEmpty);
  });
}
