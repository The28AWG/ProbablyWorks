import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/workspace/presentation/widgets/follow_host.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

final _now = DateTime.utc(2026, 11, 30, 12);

ClientSessionView _session(
  String id, {
  bool current = false,
  String? followSession,
  String? activeChatId,
  int? lastVisibleSeq,
}) => ClientSessionView(
  id: id,
  deviceId: id,
  clientApp: 'ProbablyWorks',
  clientVersion: '2.0.0',
  clientBuild: '1',
  clientPlatform: 'linux',
  activeChatId: activeChatId,
  createdAt: _now,
  lastSeenAt: _now,
  expiresAt: _now.add(const Duration(minutes: 1)),
  focused: current,
  online: true,
  current: current,
  followSession: followSession,
  lastVisibleSeq: lastVisibleSeq,
);

void main() {
  test('a follower returns the active chat of its source', () {
    final sessions = [
      _session('s1', current: true, followSession: 's2'),
      _session('s2', activeChatId: 'c1', lastVisibleSeq: 12),
    ];

    expect(followTargetOf(sessions), 'c1');
  });

  test('a normal screen and a missing source have no follow target', () {
    expect(followTargetOf([_session('s1', current: true)]), isNull);
    expect(
      followTargetOf([_session('s1', current: true, followSession: 'gone')]),
      isNull,
    );
  });

  test('a source outside a chat does not pull the follower away', () {
    final sessions = [
      _session('s1', current: true, followSession: 's2'),
      _session('s2'),
    ];

    expect(followTargetOf(sessions), isNull);
  });
}
