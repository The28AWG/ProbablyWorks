import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/monitor/presentation/bloc/monitor_cubit.dart';
import 'package:probably_works/features/monitor/presentation/pages/monitor_page.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';

void main() {
  var retries = 0;
  Widget board(MonitorState state) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: MonitorBoard(state: state, onRetry: () => retries += 1),
    ),
  );

  testWidgets('shows a live turn and the read-only hint', (tester) async {
    await tester.pumpWidget(
      board(
        MonitorState(
          loading: false,
          overview: AgentOverview(
            revision: 1,
            items: [
              AgentOverviewItem(
                chatId: 'c1',
                hostId: 'local',
                title: 'Tests',
                running: true,
                paused: false,
                pauseRequested: false,
                queue: const [],
                pendingApprovals: 0,
                pendingQuestions: 0,
                pendingEditFileChanges: 0,
                updatedAt: DateTime.utc(2026, 11, 30, 12),
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Tests'), findsOneWidget);
    expect(find.text('Preparing the next step'), findsOneWidget);
    expect(
      find.text('Read-only board. It does not count as your active screen.'),
      findsOneWidget,
    );
    // На доске нет кнопок управления: только чтение.
    expect(find.byType(FilledButton), findsNothing);
    expect(find.byType(OutlinedButton), findsNothing);
  });

  testWidgets('explains that the server does not support the monitor', (
    tester,
  ) async {
    await tester.pumpWidget(
      board(const MonitorState(loading: false, supported: false)),
    );

    expect(find.text('Monitor is unavailable'), findsOneWidget);
    expect(
      find.text('The connected agent does not support monitor mode.'),
      findsOneWidget,
    );
  });

  testWidgets('shows an offline explanation with a retry action', (
    tester,
  ) async {
    await tester.pumpWidget(
      board(const MonitorState(loading: false, status: AgentStatus.offline)),
    );

    expect(find.text('Server unavailable'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    expect(retries, 1);
  });

  testWidgets('shows the idle state when nothing is running', (tester) async {
    await tester.pumpWidget(board(const MonitorState(loading: false)));

    expect(find.text('Agent is idle'), findsWidgets);
    expect(
      find.text('Running turns, queues and decisions will appear here.'),
      findsOneWidget,
    );
  });
}
