import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_server/src/api/run_control.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late RunControlRegistry registry;

  setUp(() {
    now = DateTime.utc(2026, 11, 30, 12);
    registry = RunControlRegistry(
      ttl: const Duration(seconds: 10),
      sweepInterval: const Duration(hours: 1),
      now: () => now,
    );
    addTearDown(registry.dispose);
  });

  RunControlResult claim(
    String session, {
    int? expected,
    bool request = false,
  }) => registry.claim(
    runId: 'r1',
    chatId: 'c1',
    kind: RunControlKind.terminal,
    sessionId: session,
    expectedGeneration: expected,
    request: request,
  );

  test('a free resource is claimed with a new generation', () {
    final result = claim('a', expected: 0);

    expect(result.isOk, isTrue);
    expect(result.changed, isTrue);
    expect(result.lease!.generation, 1);
    expect(result.lease!.ownerSessionId, 'a');
    expect(result.lease!.ownerExpiresAt, now.add(const Duration(seconds: 10)));
  });

  test('the owner claim refreshes the lease without changing generation', () {
    claim('a', expected: 0);

    now = now.add(const Duration(seconds: 5));
    final refreshed = claim('a');

    expect(refreshed.isOk, isTrue);
    expect(refreshed.changed, isFalse);
    expect(refreshed.lease!.generation, 1);
    expect(
      refreshed.lease!.ownerExpiresAt,
      now.add(const Duration(seconds: 10)),
    );
  });

  test('another screen can only request an owned resource', () {
    claim('a', expected: 0);

    final denied = claim('b', expected: 1);
    expect(denied.failure, RunControlFailure.owned);

    final requested = claim('b', expected: 1, request: true);
    expect(requested.isOk, isTrue);
    expect(requested.changed, isTrue);
    expect(requested.lease!.requests.keys, ['b']);
  });

  test('release with handoff transfers the lease to the first requester', () {
    claim('a', expected: 0);
    claim('b', expected: 1, request: true);
    claim('c', expected: 1, request: true);

    final released = registry.release(
      runId: 'r1',
      sessionId: 'a',
      expectedGeneration: 1,
      handoffToRequester: true,
    );

    expect(released.isOk, isTrue);
    expect(released.lease!.generation, 2);
    expect(released.lease!.ownerSessionId, 'b');
    expect(released.lease!.requests.keys, ['c']);
  });

  test('a requester can cancel its own request', () {
    claim('a', expected: 0);
    claim('b', expected: 1, request: true);

    final cancelled = registry.release(runId: 'r1', sessionId: 'b');

    expect(cancelled.isOk, isTrue);
    expect(cancelled.lease!.ownerSessionId, 'a');
    expect(cancelled.lease!.requests, isEmpty);
  });

  test('an expired lease is freed and reported', () {
    final expired = <RunControlLease>[];
    registry.onExpired = expired.addAll;
    claim('a', expected: 0);

    now = now.add(const Duration(seconds: 11));
    registry.sweep();

    expect(expired.single.ownerSessionId, isNull);
    expect(
      registry
          .view(runId: 'r1', chatId: 'c1', kind: RunControlKind.terminal)
          .ownerSessionId,
      isNull,
    );
  });

  test('closing a session frees its lease and drops its request', () {
    claim('a', expected: 0);
    claim('b', expected: 1, request: true);

    final changed = registry.cleanupSession('a');

    expect(changed.single.ownerSessionId, isNull);
    expect(changed.single.requests, isEmpty);
  });

  test('stale generation is rejected even when the resource is free', () {
    claim('a', expected: 0);
    registry.release(runId: 'r1', sessionId: 'a', expectedGeneration: 1);

    final stale = claim('b', expected: 0);

    expect(stale.failure, RunControlFailure.stale);
  });
}
