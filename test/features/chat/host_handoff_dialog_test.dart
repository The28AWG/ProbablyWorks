import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/chat/presentation/widgets/host_handoff_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/core/domain/host.dart';

/// Файловый менеджер в этих сценариях не открывается.
final class _UnusedHostsApi implements HostsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HostsApi is not used in the handoff test');
}

final _targetHost = Host(
  id: 'ssh1',
  name: 'prod-server',
  kind: HostKind.ssh,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

HostHandoffPreview _preview({
  HostHandoffIssue? issue,
  String target = '/work/repo',
}) => HostHandoffPreview(
  chatId: 'c1',
  sourceHostId: 'local',
  targetHostId: 'ssh1',
  sourceWorkspace: '/work/repo',
  targetWorkspace: target,
  sourceExists: true,
  targetExists: issue == HostHandoffIssue.targetNotEmpty,
  targetEmpty: issue == HostHandoffIssue.targetNotEmpty ? false : null,
  workspaceTransfer: true,
  maxBytes: 1024,
  issue: issue,
);

class _Host extends StatelessWidget {
  const _Host(this.child);

  final Widget child;

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  );
}

void main() {
  testWidgets('a non-empty target blocks the transfer', (tester) async {
    await tester.pumpWidget(
      _Host(
        HostHandoffDialog(
          sourceHostName: 'Local',
          targetHost: _targetHost,
          hostsApi: _UnusedHostsApi(),
          check: (_) async => _preview(issue: HostHandoffIssue.targetNotEmpty),
          transfer: (_) async => throw UnimplementedError(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('The target folder is not empty. Choose an empty folder.'),
      findsOneWidget,
    );
    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNull);
  });

  testWidgets('a valid target enables the transfer button', (tester) async {
    String? requested;

    await tester.pumpWidget(
      _Host(
        Builder(
          builder: (context) => HostHandoffDialog(
            sourceHostName: 'Local',
            targetHost: _targetHost,
            hostsApi: _UnusedHostsApi(),
            check: (_) async => _preview(),
            transfer: (path) async {
              requested = path;
              final chat = _preview();
              return HostHandoffResult(
                chat: Chat(
                  id: 'c1',
                  hostId: 'ssh1',
                  workspace: '/work/repo',
                  title: 'Chat',
                  createdAt: DateTime(2026),
                  updatedAt: DateTime(2026),
                ),
                workspaceCopied: true,
                workspace: chat.targetWorkspace,
                bytes: 42,
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNotNull);
    await tester.tap(find.byType(FilledButton));
    await tester.pumpAndSettle();
    expect(requested, '/work/repo');
  });
}
