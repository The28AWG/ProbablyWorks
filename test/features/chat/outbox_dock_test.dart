import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_attention_dock.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:probably_works/test_support/seeded_chat_bloc.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';

/// Отложенное действие видно в доке и объясняет своё состояние: ожидание
/// связи, отмену по исчезнувшему объекту или отказ опасного подтверждения.
void main() {
  testWidgets('a pending action shows that it waits for a connection', (
    tester,
  ) async {
    final action = PendingAction.message(
      id: 'a1',
      profileId: 'p1',
      chatId: 'c1',
      createdAt: DateTime.utc(2026),
      text: 'привет',
      clientMessageId: 'm1',
    );
    final state = ChatState(chatId: 'c1', pendingActions: [action]);
    await tester.pumpWidget(_TestApp(state));

    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text(l10n.chatOutboxTitle(1)), findsOneWidget);
    expect(find.text('привет'), findsOneWidget);
    expect(find.text(l10n.chatOutboxWaiting), findsOneWidget);
    expect(find.byTooltip(l10n.chatOutboxCancel), findsOneWidget);
  });

  testWidgets('a paused turn offers resume without a new message', (
    tester,
  ) async {
    final state = ChatState(chatId: 'c1', paused: true);
    await tester.pumpWidget(_TestApp(state));

    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text(l10n.chatPaused), findsOneWidget);
    expect(find.text(l10n.chatPauseResume), findsOneWidget);
  });

  testWidgets('a pause request explains why the turn is still running', (
    tester,
  ) async {
    final state = ChatState(
      chatId: 'c1',
      isRunning: true,
      pauseRequested: true,
    );
    await tester.pumpWidget(_TestApp(state));

    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text(l10n.chatPauseRequested), findsOneWidget);
  });

  testWidgets('a cancelled destructive approval explains the missing network', (
    tester,
  ) async {
    final action = PendingAction.approval(
      id: 'a1',
      profileId: 'p1',
      chatId: 'c1',
      createdAt: DateTime.utc(2026),
      requestId: 'ap1',
      decision: const ApprovalDecision.allowOnce(),
      title: 'run_command',
      state: PendingActionState.cancelled,
      cancelReason: PendingCancelReason.requiresNetwork,
    );
    final state = ChatState(chatId: 'c1', pendingActions: [action]);
    await tester.pumpWidget(_TestApp(state));

    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    final reason = l10n.chatOutboxReasonRequiresNetwork;
    expect(find.text(l10n.chatOutboxCancelled(reason)), findsOneWidget);
    expect(find.byTooltip(l10n.chatOutboxDismiss), findsOneWidget);
  });
}

class _TestApp extends StatelessWidget {
  const _TestApp(this.state);

  final ChatState state;

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: BlocProvider<ChatBloc>.value(
        value: SeededChatBloc(state),
        child: ChatAttentionDock(state: state),
      ),
    ),
  );
}
