import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/widgets/guest_handoff_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/guest_handoff_api.dart';

void main() {
  testWidgets('creates a link, confirms the code and shows the guest', (
    tester,
  ) async {
    final created = <GuestHandoffScope>[];
    final confirmed = <String>[];
    final updates = StreamController<GuestHandoffUpdate>.broadcast();
    addTearDown(updates.close);
    final grant = GuestHandoffGrant(
      id: 'g1',
      url: 'https://host/handoff#s=secret',
      chatId: 'c1',
      chatTitle: 'Chat',
      scope: GuestHandoffScope.read,
      expiresAt: DateTime.now().add(const Duration(minutes: 15)),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => GuestHandoffDialog(
                    create: (scope) async {
                      created.add(scope);
                      return grant;
                    },
                    confirm: (id, code) {
                      confirmed.add('$id:$code');
                      return Future<void>.value();
                    },
                    revoke: (_) => Future<void>.value(),
                    updates: updates.stream,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    expect(created, [GuestHandoffScope.read]);
    expect(find.text('Code from the other screen'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'abc-def');
    await tester.ensureVisible(find.text('Confirm'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(confirmed, ['g1:abc-def']);

    // Устройство приходит событием SSE: диалог не перечитывает снимок.
    updates.add(
      GuestHandoffApproved(
        grantId: 'g1',
        chatId: 'c1',
        scope: GuestHandoffScope.read,
        deviceName: 'TV',
        expiresAt: grant.expiresAt,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Access is open on TV'), findsOneWidget);
  });

  testWidgets('switches the scope by creating a new link', (tester) async {
    final created = <GuestHandoffScope>[];
    final revoked = <String>[];
    var sequence = 0;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => GuestHandoffDialog(
                    create: (scope) async {
                      created.add(scope);
                      sequence++;
                      return GuestHandoffGrant(
                        id: 'g$sequence',
                        url: 'https://host/handoff#s=secret$sequence',
                        chatId: 'c1',
                        chatTitle: 'Chat',
                        scope: scope,
                        expiresAt: DateTime.now().add(
                          const Duration(minutes: 15),
                        ),
                      );
                    },
                    confirm: (_, _) => Future<void>.value(),
                    revoke: (id) async => revoked.add(id),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(created, [GuestHandoffScope.read]);

    await tester.tap(find.text('Read and approve'));
    await tester.pumpAndSettle();

    expect(created, [GuestHandoffScope.read, GuestHandoffScope.approve]);
    // Старая ссылка отозвана: код от неё не должен действовать с новыми
    // правами.
    expect(revoked, ['g1']);
  });

  testWidgets('revokes a retried link when the dialog closes', (tester) async {
    final updates = StreamController<GuestHandoffUpdate>.broadcast();
    addTearDown(updates.close);
    final revoked = <String>[];
    var sequence = 0;

    GuestHandoffGrant nextGrant(GuestHandoffScope scope) => GuestHandoffGrant(
      id: 'g${++sequence}',
      url: 'https://host/handoff#s=secret$sequence',
      chatId: 'c1',
      chatTitle: 'Chat',
      scope: scope,
      expiresAt: DateTime.now().add(const Duration(minutes: 15)),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => GuestHandoffDialog(
                    create: (scope) async => nextGrant(scope),
                    confirm: (_, _) => Future<void>.value(),
                    revoke: (id) async => revoked.add(id),
                    updates: updates.stream,
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(sequence, 1);

    updates.add(
      const GuestHandoffClosed(grantId: 'g1', chatId: 'c1', reason: 'revoked'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(sequence, 2);

    // Ссылка g2 выпущена после закрытия g1: при закрытии диалога она тоже
    // должна быть отозвана, а не жить до истечения срока.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(revoked, ['g2']);
  });

  testWidgets('revokes a link that arrives after the dialog is closed', (
    tester,
  ) async {
    final pending = Completer<GuestHandoffGrant?>();
    final revoked = <String>[];

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => GuestHandoffDialog(
                    create: (_) => pending.future,
                    confirm: (_, _) => Future<void>.value(),
                    revoke: (id) async => revoked.add(id),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // Закрываем, пока create ещё не ответил.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(revoked, isEmpty);

    pending.complete(
      GuestHandoffGrant(
        id: 'late',
        url: 'https://host/handoff#s=late',
        chatId: 'c1',
        chatTitle: 'Chat',
        scope: GuestHandoffScope.read,
        expiresAt: DateTime.now().add(const Duration(minutes: 15)),
      ),
    );
    await tester.pump();

    // Запоздавший ответ уже некуда показать, но ссылку нужно закрыть.
    expect(revoked, ['late']);
  });
}
