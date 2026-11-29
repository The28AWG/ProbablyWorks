import 'package:pw_server/src/api/guest_handoff.dart';
import 'package:pw_server/src/web/guest_handoff_page.dart';
import 'package:test/test.dart';

void main() {
  group('GuestHandoffRegistry', () {
    test('claims a link with its code and exposes a capability', () {
      var now = DateTime.utc(2026, 11, 30, 12);
      final registry = GuestHandoffRegistry(
        now: () => now,
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);

      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      final grant = started.grant;

      expect(registry.find(started.secret)?.id, grant.id);
      expect(registry.find('wrong'), isNull);
      expect(registry.byCapability('anything'), isNull);
      final wrong = registry.confirm(
        id: grant.id,
        code: 'AAA-AAA',
        sessionId: 's1',
      );
      expect(wrong.failure, GuestHandoffConfirmFailure.wrongCode);
      expect(grant.confirmAttempts, 1);

      final accepted = registry.confirm(
        id: grant.id,
        code: grant.code.toLowerCase().replaceAll('-', ' '),
        sessionId: 's1',
      );
      expect(accepted.accepted, isTrue);
      expect(accepted.grant?.status, GuestHandoffStatus.approved);
      expect(accepted.grant?.generation, 1);
      final capability = accepted.grant?.capability;
      expect(capability, isNotNull);
      expect(registry.byCapability(capability!)?.id, grant.id);

      // Повторное подтверждение идемпотентно: гость мог не получить ответ.
      final repeated = registry.confirm(
        id: grant.id,
        code: grant.code,
        sessionId: 's1',
      );
      expect(repeated.accepted, isTrue);
      expect(repeated.grant?.capability, capability);

      // Чужое представление не может ни подтвердить, ни отозвать ссылку.
      expect(
        registry
            .confirm(id: grant.id, code: grant.code, sessionId: 'other')
            .failure,
        GuestHandoffConfirmFailure.unavailable,
      );
      expect(registry.revoke(grant.id, 'other'), isNull);
      expect(registry.revoke(grant.id, 's1')?.id, grant.id);
      expect(registry.find(started.secret), isNull);
      expect(registry.byCapability(capability), isNull);
    });

    test('limits wrong codes and closes the link', () {
      var now = DateTime.utc(2026, 11, 30, 12);
      final closed = <GuestHandoffGrant>[];
      final registry = GuestHandoffRegistry(
        now: () => now,
        maxConfirmAttempts: 2,
        sweepInterval: const Duration(hours: 1),
      )..onClosed = (grants, reason) => closed.addAll(grants);
      addTearDown(registry.dispose);

      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      final grant = started.grant;
      registry.confirm(id: grant.id, code: 'AAA-AAA', sessionId: 's1');
      final second = registry.confirm(
        id: grant.id,
        code: 'BBB-BBB',
        sessionId: 's1',
      );

      expect(second.failure, GuestHandoffConfirmFailure.attemptsExhausted);
      expect(registry.find(started.secret), isNull);
      expect(closed.single.id, grant.id);
    });

    test('expires links and reports them once', () {
      var now = DateTime.utc(2026, 11, 30, 12);
      final closed = <GuestHandoffGrant>[];
      final registry = GuestHandoffRegistry(
        now: () => now,
        ttl: const Duration(minutes: 1),
        sweepInterval: const Duration(hours: 1),
      )..onClosed = (grants, reason) => closed.addAll(grants);
      addTearDown(registry.dispose);

      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      now = now.add(const Duration(minutes: 2));
      registry
        ..sweep()
        ..sweep();

      expect(closed.single.id, started.grant.id);
      expect(registry.find(started.secret), isNull);
    });

    test('evicts the oldest pending link but keeps approved access', () {
      var now = DateTime.utc(2026, 11, 30, 12);
      final registry = GuestHandoffRegistry(
        now: () => now,
        maxPending: 1,
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);

      final first = registry.start(
        chatId: 'c1',
        chatTitle: 'First',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      final approved = registry.confirm(
        id: first.grant.id,
        code: first.grant.code,
        sessionId: 's1',
      );
      expect(approved.accepted, isTrue);

      now = now.add(const Duration(seconds: 1));
      final second = registry.start(
        chatId: 'c2',
        chatTitle: 'Second',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      expect(registry.byId(first.grant.id), isNotNull);
      expect(registry.byId(second.grant.id), isNotNull);

      now = now.add(const Duration(seconds: 1));
      final third = registry.start(
        chatId: 'c3',
        chatTitle: 'Third',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      // Второе ожидающее вытеснено, а подтверждённое осталось.
      expect(registry.byId(second.grant.id), isNull);
      for (final grant in [first.grant, third.grant]) {
        expect(registry.byId(grant.id), isNotNull);
      }
    });

    test('cleanup removes links of a session and a chat', () {
      final registry = GuestHandoffRegistry(
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);

      final bySession = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        scope: GuestHandoffScope.read,
      );
      final byChat = registry.start(
        chatId: 'c2',
        chatTitle: 'Other',
        sessionId: 's2',
        scope: GuestHandoffScope.approve,
      );

      expect(registry.cleanupSession('s1').single.id, bySession.grant.id);
      expect(registry.find(bySession.secret), isNull);
      expect(registry.cleanupChat('c2').single.id, byChat.grant.id);
      expect(registry.find(byChat.secret), isNull);
    });
  });

  test('guest page substitutes localized strings', () {
    final russian = GuestHandoffPage.render(russian: true);
    final english = GuestHandoffPage.render(russian: false);

    expect(russian, contains('Открыть чат на этом экране'));
    expect(english, contains('Open chat on this screen'));
    expect(russian, isNot(contains('__GUEST_STRINGS__')));
    expect(english, isNot(contains('__GUEST_STRINGS__')));
    // Секрет приходит из fragment и читается уже в браузере гостя.
    expect(english, contains('location.hash'));
    expect(english, contains('/api/v1/handoff'));
    // Код закрытия должен совпадать с серверным: иначе страница продолжает
    // опрашивать отозванную ссылку до истечения локального таймера.
    expect(english, contains('guest_handoff_invalid'));
    expect(english, isNot(contains('handoff_grant_invalid')));
    // Сообщение об ошибке живёт в отдельной карточке: fatal скрывает #loading.
    expect(english, contains(r"show($('fatalCard'))"));
  });
}
