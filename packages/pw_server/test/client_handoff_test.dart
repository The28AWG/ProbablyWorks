import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late ClientHandoffRegistry registry;

  setUp(() {
    now = DateTime.utc(2026, 11, 29, 12);
    registry = ClientHandoffRegistry(
      ttl: const Duration(minutes: 2),
      sweepInterval: const Duration(hours: 1),
      now: () => now,
    );
  });

  tearDown(() => registry.dispose());

  test('a moved chat has one owner and a new generation', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    expect(request, isNotNull);
    expect(registry.ownerOf('c1'), isNull);

    final accepted = registry.accept(request!.id, 'target');

    expect(accepted, isNotNull);
    expect(accepted!.generation, 1);
    final owner = registry.ownerOf('c1');
    expect(owner, isNotNull);
    expect(owner!.ownerSessionId, 'target');
    expect(owner.generation, 1);
  });

  test('a mirror request opens the chat without an owner', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.mirror,
    );

    final accepted = registry.accept(request!.id, 'target');

    expect(accepted, isNotNull);
    expect(accepted!.generation, isNull);
    expect(registry.ownerOf('c1'), isNull);
  });

  test('only the target can accept or decline a request', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );

    expect(registry.accept(request!.id, 'other'), isNull);
    expect(registry.decline(request.id, 'source'), isNull);
    expect(registry.decline(request.id, 'target'), isNotNull);
    expect(registry.ownerOf('c1'), isNull);
  });

  test('one chat has only one pending handoff', () {
    final first = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    final second = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'another',
      mode: HandoffMode.move,
    );

    expect(first, isNotNull);
    expect(second, isNull);
  });

  test('an expired request is removed and reported once', () {
    final expired = <ClientHandoffRequest>[];
    registry.onExpired = expired.addAll;
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );

    now = now.add(const Duration(minutes: 3));
    registry.sweep();

    expect(expired.map((item) => item.id), [request!.id]);
    expect(registry.pendingForSession('target'), isEmpty);
    expect(registry.accept(request.id, 'target'), isNull);
    registry.sweep();
    expect(expired, hasLength(1));
  });

  test('a cancelled request frees the chat for another handoff', () {
    final first = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    final cancelled = registry.cancel(first!.id, 'source');

    expect(cancelled, isNotNull);
    expect(
      registry.request(
        chatId: 'c1',
        chatTitle: 'Fix the build',
        fromSessionId: 'source',
        toSessionId: 'another',
        mode: HandoffMode.move,
      ),
      isNotNull,
    );
  });

  test('cancelling an accepted move releases the owner', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    registry.accept(request!.id, 'target');

    final cancelled = registry.cancel(request.id, 'source');

    expect(cancelled?.released?.ownerSessionId, 'target');
    expect(registry.ownerOf('c1'), isNull);
  });

  test('a new accepted move increases the generation', () {
    final first = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    registry.accept(first!.id, 'target');
    final second = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'target',
      toSessionId: 'source',
      mode: HandoffMode.move,
    );

    final accepted = registry.accept(second!.id, 'source');

    expect(accepted!.generation, 2);
    expect(registry.ownerOf('c1')?.generation, 2);
  });

  test('the owner disappearing releases the chat', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    registry.accept(request!.id, 'target');

    final cleanup = registry.cleanupSession('target');

    expect(cleanup.released.map((owner) => owner.ownerSessionId), ['target']);
    expect(registry.ownerOf('c1'), isNull);
  });

  test('the target disappearing cancels the pending request', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );

    final cleanup = registry.cleanupSession('target');

    expect(cleanup.cancelled.map((item) => item.id), [request!.id]);
    expect(registry.pendingForSession('target'), isEmpty);
  });

  test('a deleted chat removes a pending request and its owner', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
    );
    registry.accept(request!.id, 'target');

    final cleanup = registry.cleanupChat('c1');

    expect(cleanup.cancelled, isEmpty);
    expect(cleanup.released, hasLength(1));
    expect(registry.ownerOf('c1'), isNull);
  });

  test('a workspace move owns every open chat', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
      workspace: const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
          ClientWorkspaceChat(id: 'c3', title: 'Notes'),
        ],
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.projects,
        activeProjectId: 'p1',
      ),
    );

    final accepted = registry.accept(request!.id, 'target');

    expect(accepted, isNotNull);
    expect(accepted!.movedChatIds, ['c1', 'c2', 'c3']);
    expect(accepted.generation, 1);
    for (final chatId in ['c1', 'c2', 'c3']) {
      final owner = registry.ownerOf(chatId);
      expect(owner, isNotNull);
      expect(owner!.ownerSessionId, 'target');
      expect(owner.handoffId, request.id);
    }
  });

  test('cancelling a workspace move releases every owned chat', () {
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
      workspace: const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );
    registry.accept(request!.id, 'target');

    final cancelled = registry.cancel(request.id, 'source');

    expect(cancelled, isNotNull);
    expect(cancelled!.releasedOwners, hasLength(2));
    expect(registry.ownerOf('c1'), isNull);
    expect(registry.ownerOf('c2'), isNull);
  });

  test('a workspace move is rejected when another screen owns a chat', () {
    final first = registry.request(
      chatId: 'c2',
      chatTitle: 'Review',
      fromSessionId: 'other',
      toSessionId: 'third',
      mode: HandoffMode.move,
    );
    registry.accept(first!.id, 'third');
    final request = registry.request(
      chatId: 'c1',
      chatTitle: 'Fix the build',
      fromSessionId: 'source',
      toSessionId: 'target',
      mode: HandoffMode.move,
      workspace: const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );

    expect(registry.accept(request!.id, 'target'), isNull);
    expect(registry.ownerOf('c2')!.ownerSessionId, 'third');
    expect(registry.ownerOf('c1'), isNull);
  });
}
