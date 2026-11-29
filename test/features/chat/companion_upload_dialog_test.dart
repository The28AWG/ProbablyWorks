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
}
