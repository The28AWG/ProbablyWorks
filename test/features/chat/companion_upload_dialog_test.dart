import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/widgets/companion_upload_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';

void main() {
  testWidgets('closes only when its own grant is closed', (tester) async {
    final closed = StreamController<CompanionGrantClosed>.broadcast();
    addTearDown(closed.close);
    final grant = CompanionUploadGrant(
      id: 'g1',
      url: 'https://host/companion#s=secret&c=ABC-DEF',
      code: 'ABC-DEF',
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      maxBytes: 1024,
      maxAttachments: 3,
      allowText: true,
      allowAttachments: true,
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
                  builder: (_) => CompanionUploadDialog(
                    grant: grant,
                    closedGrants: closed.stream,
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
    expect(find.byType(CompanionUploadDialog), findsOneWidget);

    // Чужое окно не должно закрывать этот QR.
    closed.add(
      const CompanionGrantClosed(
        grantId: 'other',
        chatId: 'c1',
        reason: 'revoked',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('ABC-DEF'), findsOneWidget);

    closed.add(
      const CompanionGrantClosed(
        grantId: 'g1',
        chatId: 'c1',
        reason: 'completed',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CompanionUploadDialog), findsNothing);
  });

  testWidgets('creates a deposit link for the selected chats', (tester) async {
    final created = <List<String>>[];
    final received = StreamController<CompanionUploadReceived>.broadcast();
    final closed = StreamController<CompanionGrantClosed>.broadcast();
    addTearDown(received.close);
    addTearDown(closed.close);
    final grant = CompanionUploadGrant(
      id: 'g2',
      url: 'https://host/companion#s=secret&c=ABC-DEF',
      code: 'ABC-DEF',
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      maxBytes: 1024,
      maxAttachments: 3,
      allowText: true,
      allowAttachments: true,
      mode: CompanionUploadMode.deposit,
      chats: const [
        CompanionUploadChat(id: 'c1', title: 'Chat one'),
        CompanionUploadChat(id: 'c2', title: 'Chat two'),
      ],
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
                  builder: (_) => CompanionUploadDialog(
                    currentChatId: 'c1',
                    targets: grant.chats,
                    create: (chatIds) async {
                      created.add(chatIds);
                      return grant;
                    },
                    revoke: (grantId) {
                      closed.add(
                        CompanionGrantClosed(
                          grantId: grantId,
                          chatId: 'c1',
                          reason: 'revoked',
                        ),
                      );
                      return Future<void>.value();
                    },
                    closedGrants: closed.stream,
                    receivedUploads: received.stream,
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
    expect(find.text('Chat one'), findsOneWidget);
    expect(find.text('Chat two'), findsOneWidget);

    await tester.tap(find.text('Chat two'));
    await tester.pumpAndSettle();
    // Открытый чат сервер включает всегда, поэтому снять его в диалоге нельзя:
    // иначе чипы обещали бы меньшую область записи, чем выдаёт ссылка.
    await tester.tap(find.text('Chat one'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show QR'));
    await tester.pumpAndSettle();

    expect(created.single, ['c1', 'c2']);
    expect(find.text('ABC-DEF'), findsOneWidget);

    // Целевой чат может быть не открыт на этом экране: диалог показывает,
    // куда именно попал контекст.
    received.add(
      const CompanionUploadReceived(grantId: 'g2', chatId: 'c2', kind: 'text'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Added to Chat two'), findsOneWidget);

    // Смена чатов отзывает окно, но событие закрытия не должно закрыть
    // диалог вместо возврата к выбору.
    await tester.ensureVisible(find.text('Change chats'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change chats'));
    await tester.pumpAndSettle();
    expect(find.text('Show QR'), findsOneWidget);
    expect(find.text('Chats for the phone'), findsOneWidget);
  });

  testWidgets('keeps the single-draft mode without chat selection', (
    tester,
  ) async {
    final created = <List<String>>[];
    final grant = CompanionUploadGrant(
      id: 'g4',
      url: 'https://host/companion#s=secret&c=ABC-DEF',
      code: 'ABC-DEF',
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      maxBytes: 1024,
      maxAttachments: 3,
      allowText: true,
      allowAttachments: true,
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
                  builder: (_) => CompanionUploadDialog(
                    currentChatId: 'c1',
                    targets: const [
                      CompanionUploadChat(id: 'c1', title: 'Chat one'),
                    ],
                    deposit: false,
                    create: (chatIds) async {
                      created.add(chatIds);
                      return grant;
                    },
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
    // Боковая ветка остаётся в режиме одного черновика: выбор чатов не нужен.
    expect(find.text('Chats for the phone'), findsNothing);
    await tester.tap(find.text('Show QR'));
    await tester.pumpAndSettle();
    expect(created.single, ['c1']);
    expect(find.text('ABC-DEF'), findsOneWidget);

    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
  });

  testWidgets('warns when an older daemon ignores the chosen chats', (
    tester,
  ) async {
    final grant = CompanionUploadGrant(
      id: 'g3',
      url: 'https://host/companion#s=secret&c=ABC-DEF',
      code: 'ABC-DEF',
      expiresAt: DateTime.now().add(const Duration(minutes: 5)),
      maxBytes: 1024,
      maxAttachments: 3,
      allowText: true,
      allowAttachments: true,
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
                  builder: (_) => CompanionUploadDialog(
                    currentChatId: 'c1',
                    targets: const [
                      CompanionUploadChat(id: 'c1', title: 'Chat one'),
                      CompanionUploadChat(id: 'c2', title: 'Chat two'),
                    ],
                    create: (chatIds) async => grant,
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
    await tester.tap(find.text('Show QR'));
    await tester.pumpAndSettle();

    // Окно создано в старом режиме: пользователь должен узнать, что выбранные
    // чаты не стали целями, а контекст уйдёт в открытый чат.
    expect(
      find.text(
        'This daemon cannot choose a chat on the phone yet: '
        'the context will go to the current chat.',
      ),
      findsOneWidget,
    );

    // Закрытие диалога останавливает таймер окна.
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.byType(CompanionUploadDialog), findsNothing);
  });
}
