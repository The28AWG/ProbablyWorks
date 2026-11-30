import 'package:pw_agent/agent/api/device_request_api.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:test/test.dart';

void main() {
  Map<String, Object?> payload({String action = 'openDiff'}) => {
    'requestId': 'r1',
    'action': action,
    'targetCapability': 'diffView',
    'deviceId': 'desktop',
    'deviceName': 'Work Mac',
    'chatId': 'c1',
    'title': 'Open the diff',
    'payload': {'path': 'lib/main.dart'},
    'destructive': false,
    'status': 'pending',
    'origin': {'actor': 'agent', 'deviceKey': 'desktop'},
    'createdAt': '2026-12-01T12:00:00.000Z',
    'expiresAt': '2026-12-01T12:02:00.000Z',
    'revision': 7,
  };

  test('parses a pending request with its origin and payload', () {
    final view = DeviceRequestView.fromJson(payload())!;

    expect(view.id, 'r1');
    expect(view.action, DeviceRequestAction.openDiff);
    expect(view.targetCapability, DeviceRequestCapability.diffView);
    expect(view.deviceId, 'desktop');
    expect(view.chatId, 'c1');
    expect(view.payload, {'path': 'lib/main.dart'});
    expect(view.origin?.isAnonymous, isFalse);
    expect(view.revision, 7);
    expect(view.status, DeviceRequestStatus.pending);
  });

  test('parses a resolved request with a result', () {
    final json = {
      ...payload(),
      'status': 'accepted',
      'result': {'opened': true},
      'resolvedAt': '2026-12-01T12:01:00.000Z',
    };

    final view = DeviceRequestView.fromJson(json)!;

    expect(view.status, DeviceRequestStatus.accepted);
    expect(view.result, {'opened': true});
    expect(view.resolvedAt, DateTime.utc(2026, 12, 1, 12, 1));
  });

  test('an unknown action is skipped instead of showing an empty card', () {
    expect(DeviceRequestView.fromJson(payload(action: 'formatDisk')), isNull);
  });

  test('a missing request id or dates is rejected', () {
    expect(
      DeviceRequestView.fromJson({...payload()}..remove('requestId')),
      isNull,
    );
    expect(
      DeviceRequestView.fromJson({...payload()}..remove('expiresAt')),
      isNull,
    );
  });

  test('an unknown status falls back to pending', () {
    final view = DeviceRequestView.fromJson({
      ...payload(),
      'status': 'unknown',
    })!;

    expect(view.status, DeviceRequestStatus.pending);
  });
}
