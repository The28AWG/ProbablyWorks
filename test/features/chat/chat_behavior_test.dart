import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_stream.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_attention_dock.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_composer.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_message_tile.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_step_ledger.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_timeline.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_view.dart';
import 'package:probably_works/features/chat/presentation/widgets/side_chats_menu.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:probably_works/test_support/golden_fonts.dart';
import 'package:probably_works/test_support/seeded_chat_bloc.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/domain/host.dart';

class _TestApp extends StatelessWidget {
  const _TestApp(this.child, {this.bloc});

  final Widget child;
  final ChatBloc? bloc;

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: bloc == null
          ? child
          : BlocProvider<ChatBloc>.value(value: bloc!, child: child),
    ),
  );
}

/// Счётчик сборок для проверки переиспользования ленты при смене ширины.
class _BuildCounter {
  int builds = 0;
}

class _CountingEditor extends StatelessWidget {
  const _CountingEditor({required this.counter});

  final _BuildCounter counter;

  @override
  Widget build(BuildContext context) {
    counter.builds++;
    return const SizedBox.shrink();
  }
}

Finder _sendButtonFinder(AppLocalizations l10n) => find.ancestor(
  of: find.byTooltip(l10n.composerSend),
  matching: find.byType(IconButton),
);

/// Проверяет отступы вокруг значка внутри бейджа внимания.
///
/// Значок прижат к левому краю пилюли, поэтому слева отступ тоже измерим.
/// [kind] попадает в `reason`: при падении сразу видно, какой бейдж поехал.
void _expectBadgeIconPadding(WidgetTester tester, String kind, IconData icon) {
  final glyph = find.byIcon(icon);
  expect(glyph, findsOneWidget, reason: '$kind: значок не найден');
  final iconRect = tester.getRect(glyph);
  final badgeRect = tester.getRect(
    find.ancestor(of: glyph, matching: find.byType(TextButton)),
  );

  expect(iconRect.height, 16, reason: '$kind: размер значка');
  expect(
    badgeRect.height,
    iconRect.height + AppSpacing.sm * 2,
    reason: '$kind: высота пилюли = значок + два отступа',
  );
  expect(
    iconRect.top - badgeRect.top,
    AppSpacing.sm,
    reason: '$kind: отступ сверху',
  );
  expect(
    badgeRect.bottom - iconRect.bottom,
    AppSpacing.sm,
    reason: '$kind: отступ снизу',
  );
  expect(
    iconRect.left - badgeRect.left,
    AppSpacing.md,
    reason: '$kind: отступ слева',
  );
}

ChatMessage _msg(int i) => ChatMessage(
  id: 'm$i',
  chatId: 'c',
  seq: i,
  role: i.isEven ? MessageRole.user : MessageRole.assistant,
  createdAt: DateTime(2026),
  text: i.isEven
      ? 'Question $i'
      : 'Answer $i\n\nSome text that fills the line.',
);

ChatState _state({
  int count = 20,
  bool running = false,
  ChatKind kind = ChatKind.main,
  int compactedUntilSeq = 0,
  String? summary,
  List<ToolRun> runs = const [],
  List<ApprovalRequest> approvals = const [],
  DeviceCapabilities capabilities = DeviceCapabilities.legacy,
}) => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    kind: kind,
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
    compactedUntilSeq: compactedUntilSeq,
    compactionSummary: summary,
  ),
  hosts: [
    Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  ],
  messages: [for (var i = 1; i <= count; i++) _msg(i)],
  runs: runs,
  approvals: approvals,
  isRunning: running,
  capabilities: capabilities,
);

/// Клиентская сессия для проверки шапки и диалога присутствия.
ClientSessionView _clientSession({
  required String id,
  required String clientId,
  required String deviceName,
  required bool current,
  bool control = false,
  String? activeChatId,
  String? followSession,
  int? lastVisibleSeq,
}) => ClientSessionView(
  id: id,
  deviceId: id,
  clientId: clientId,
  clientApp: 'ProbablyWorks',
  clientVersion: '1.2.3',
  clientBuild: '1',
  clientPlatform: 'linux',
  deviceName: deviceName,
  activeChatId: activeChatId,
  createdAt: DateTime(2026),
  lastSeenAt: DateTime(2026),
  expiresAt: DateTime(2026).add(const Duration(minutes: 1)),
  focused: false,
  online: true,
  current: current,
  control: control,
  followSession: followSession,
  lastVisibleSeq: lastVisibleSeq,
);

ScrollPosition _position(WidgetTester tester) =>
    tester.state<ScrollableState>(find.byType(Scrollable).first).position;

/// При слежении расстояние от конца ленты ноль: внизу виден нижний отступ, а ход прижат к верху окна.
const _followOffset = 0.0;

/// Расстояние от конца ленты: 0, когда видно последнее сообщение.
double _fromEnd(ScrollPosition p) => p.maxScrollExtent - p.pixels;

/// Верхние края сообщений, которые сейчас видны в окне ленты.
Map<String, double> _visibleTops(WidgetTester tester) {
  final window = tester.getRect(find.byType(CustomScrollView));
  final tops = <String, double>{};
  for (final element in find.byType(ChatMessageTile).evaluate()) {
    final tile = element.widget as ChatMessageTile;
    final rect = tester.getRect(find.byWidget(tile));
    if (rect.top >= window.top && rect.bottom <= window.bottom) {
      tops[tile.message.id] = rect.top;
    }
  }
  return tops;
}

/// Ленту с сообщениями разной высоты: так лента не может заранее знать, сколько места займёт каждое.
ChatState _variedState(int count) => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
  messages: [
    for (var i = 1; i <= count; i++)
      ChatMessage(
        id: 'm$i',
        chatId: 'c',
        seq: i,
        role: i.isEven ? MessageRole.user : MessageRole.assistant,
        createdAt: DateTime(2026),
        text:
            'Message $i: ${List.filled((i * 7) % 23 + 3, 'lorem ipsum dolor').join(' ')}',
      ),
  ],
);

void main() {
  setUpAll(GoldenFonts.load);

  testWidgets('timeline starts at the newest message', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _TestApp(SizedBox(height: 500, child: ChatTimeline(state: _state()))),
    );
    await tester.pumpAndSettle();
    final position = _position(tester);
    expect(position.maxScrollExtent, greaterThan(0));
    expect(_fromEnd(position), closeTo(_followOffset, 1));
  });

  testWidgets('scrolling up pauses following and keeps the reading position', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _TestApp(SizedBox(height: 500, child: ChatTimeline(state: _state()))),
    );
    await tester.pumpAndSettle();
    final position = _position(tester);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pumpAndSettle();
    final away = _fromEnd(position);
    expect(away, greaterThan(_followOffset + 100));

    // Новый ответ ассистента не должен увести читателя от места, на котором он остановился.
    final before = _visibleTops(tester);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(state: _state(count: 21, running: true)),
        ),
      ),
    );
    // Кнопка копирования уходит с прошлого ответа анимацией. Изменение лежит ниже сообщений, которые
    // читает пользователь: они стоят на месте (якорь), ход с новым вопросом ниже сдвигается.
    // Якорь догоняет изменение после кадра, поэтому в кадре отставание до одного шага анимации (16 px).
    final reading = before.keys.where((id) => id == 'm18');
    expect(reading, isNotEmpty);
    for (var frame = 0; frame < 15; frame++) {
      await tester.pump(const Duration(milliseconds: 20));
      final now = _visibleTops(tester);
      for (final id in reading.where(now.containsKey)) {
        expect(now[id], closeTo(before[id]!, 16), reason: '$id, кадр $frame');
      }
    }
    await tester.pumpAndSettle();
    final after = _visibleTops(tester);
    for (final id in reading.where(after.containsKey)) {
      expect(after[id], closeTo(before[id]!, 0.5), reason: id);
    }
    expect(_fromEnd(position), greaterThan(_followOffset + 100));
  });

  testWidgets('sending a message always brings the reader to the end', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _TestApp(SizedBox(height: 500, child: ChatTimeline(state: _state()))),
    );
    await tester.pumpAndSettle();
    final position = _position(tester);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pumpAndSettle();

    final base = _state();
    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(
            state: ChatState(
              chatId: base.chatId,
              chat: base.chat,
              hosts: base.hosts,
              messages: [
                ...base.messages,
                ChatMessage(
                  id: 'mine',
                  chatId: 'c',
                  seq: 99,
                  role: MessageRole.user,
                  createdAt: DateTime(2026),
                  text: 'My new question',
                ),
              ],
              isRunning: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(_fromEnd(position), closeTo(_followOffset, 1));
  });

  testWidgets('compaction marker shows and expands the summary', (
    tester,
  ) async {
    // Лента открывается внизу; маркер стоит в начале (сверху), поэтому прокручиваем к нему.
    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(
            state: _state(
              count: 6,
              compactedUntilSeq: 3,
              summary: 'Earlier: the user asked for a review.',
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    _position(tester).jumpTo(0);
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(tester.element(find.byType(ChatTimeline)));
    expect(find.text(l10n.compactionMarker), findsOneWidget);
    expect(find.text('Earlier: the user asked for a review.'), findsNothing);
    await tester.tap(find.text(l10n.compactionShowSummary));
    await tester.pumpAndSettle();
    expect(find.text('Earlier: the user asked for a review.'), findsOneWidget);
  });

  testWidgets('single successful step shows its command without a group', (
    tester,
  ) async {
    final start = DateTime(2026);
    final runs = [
      ToolRun(
        id: 'r1',
        chatId: 'c',
        messageId: 'a',
        toolName: 'run_command',
        argsJson: '{}',
        command: 'flutter analyze',
        outputText: 'No issues found!',
        status: ToolRunStatus.done,
        startedAt: start,
        finishedAt: start.add(const Duration(seconds: 3)),
      ),
    ];
    await tester.pumpWidget(
      _TestApp(
        SingleChildScrollView(
          child: ChatStepLedger(
            steps: [for (final run in runs) RunStep(run)],
            live: const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatStepLedger)),
    );
    expect(find.text(l10n.stepsGroupDone(1)), findsNothing);
    expect(find.text('flutter analyze'), findsOneWidget);
    expect(find.byType(CommandOutput), findsNothing);

    await tester.tap(find.text('flutter analyze'));
    await tester.pumpAndSettle();
    expect(find.byType(CommandOutput), findsOneWidget);
  });

  testWidgets('several steps collapse into a group that stays collapsed', (
    tester,
  ) async {
    final start = DateTime(2026);
    final runs = [
      for (final id in ['r1', 'r2'])
        ToolRun(
          id: id,
          chatId: 'c',
          messageId: 'a',
          toolName: 'run_command',
          argsJson: '{}',
          command: 'command $id',
          status: ToolRunStatus.done,
          startedAt: start,
          finishedAt: start.add(const Duration(seconds: 3)),
        ),
    ];
    await tester.pumpWidget(
      _TestApp(
        SingleChildScrollView(
          child: ChatStepLedger(
            steps: [for (final run in runs) RunStep(run)],
            live: const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatStepLedger)),
    );
    expect(find.text(l10n.stepsGroupDone(2)), findsOneWidget);
    expect(find.text('command r1'), findsNothing);

    await tester.tap(find.text(l10n.stepsGroupDone(2)));
    await tester.pumpAndSettle();
    expect(find.text('command r1'), findsOneWidget);
    expect(find.text('command r2'), findsOneWidget);
  });

  testWidgets('step ledger keeps call failures visible without expanding', (
    tester,
  ) async {
    final start = DateTime(2026);
    final runs = [
      ToolRun(
        id: 'r1',
        chatId: 'c',
        messageId: 'a',
        toolName: 'run_command',
        argsJson: '{}',
        command: 'flutter test test/core',
        status: ToolRunStatus.failed,
        startedAt: start,
        finishedAt: start.add(const Duration(seconds: 2)),
      ),
    ];
    await tester.pumpWidget(
      _TestApp(
        SingleChildScrollView(
          child: ChatStepLedger(
            steps: [for (final run in runs) RunStep(run)],
            live: const {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatStepLedger)),
    );
    expect(find.text('flutter test test/core'), findsOneWidget);
    // Статус выведен иконкой, а её подпись живёт в richMessage подсказки: find.byTooltip ищет только message.
    expect(
      find.byWidgetPredicate(
        (w) =>
            w is Tooltip &&
            w.richMessage?.toPlainText() == l10n.runStatusFailed,
      ),
      findsOneWidget,
    );
  });

  testWidgets('approval waits in the dock, not in the timeline', (
    tester,
  ) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        Column(
          children: [
            Expanded(child: ChatTimeline(state: state)),
            ChatAttentionDock(state: state),
          ],
        ),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text(l10n.approvalTitle), findsOneWidget);
    expect(find.text(l10n.approvalAllowTurn), findsOneWidget);
    expect(find.text(l10n.approvalAllowChat), findsOneWidget);
    expect(find.text(l10n.approvalApprove), findsOneWidget);
    expect(find.text(l10n.approvalDeny), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(ChatTimeline),
        matching: find.text(l10n.approvalTitle),
      ),
      findsNothing,
    );

    await tester.tap(find.text(l10n.approvalDeny));
    await tester.pumpAndSettle();
    expect(find.text(l10n.approvalDenyReasonTitle), findsOneWidget);
    await tester.tap(find.text(l10n.commonCancel));
    await tester.pumpAndSettle();
    expect(find.text(l10n.approvalDenyReasonTitle), findsNothing);
  });

  testWidgets('a question draft from another device is shown in the card', (
    tester,
  ) async {
    final state = _state().copyWith(
      questions: const [
        UserQuestion(
          id: 'q1',
          chatId: 'c',
          text: 'Which file should I open?',
          answerDraft: InteractionDraft(
            text: 'the second one',
            revision: 2,
            authorDeviceName: 'iPhone',
          ),
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(ChatAttentionDock(state: state), bloc: bloc),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.interactionDraftAuthor('iPhone')), findsOneWidget);
    expect(find.text('the second one'), findsOneWidget);
  });

  testWidgets('shows where another device resolved a card and queued work', (
    tester,
  ) async {
    final phone = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 's-phone',
      deviceKey: 'phone',
      clientId: 'phone',
      deviceName: 'iPhone',
      at: DateTime(2026, 11, 30, 14, 32),
    );
    final mac = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 's-mac',
      deviceKey: 'mac',
      clientId: 'mac',
      deviceName: 'Work Mac',
      at: DateTime(2026, 11, 30, 14, 33),
    );
    final state = _state().copyWith(
      clientSessions: [
        _clientSession(
          id: 's-this',
          clientId: 'this',
          deviceName: 'This Mac',
          current: true,
        ),
      ],
      actionNotices: [
        ChatActionNotice(
          id: 'approvalAllowed:a1',
          kind: ChatActionNoticeKind.approvalAllowed,
          origin: phone,
        ),
      ],
      queue: [QueuedPrompt.user('queued', id: 'q1', origin: mac)],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(ChatAttentionDock(state: state), bloc: bloc),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(
      find.text(l10n.chatActionApprovedOn('iPhone', '14:32')),
      findsOneWidget,
    );
    expect(find.text(l10n.queueAddedFrom('Work Mac')), findsOneWidget);
  });

  testWidgets('a conflicting answer draft asks which version to keep', (
    tester,
  ) async {
    final state = _state().copyWith(
      questions: const [
        UserQuestion(id: 'q1', chatId: 'c', text: 'Which file should I open?'),
      ],
      interactionDraftConflicts: const {
        'q1': InteractionDraftConflict(
          kind: InteractionDraftKind.question,
          cardId: 'q1',
          local: InteractionDraft(text: 'local'),
          remote: InteractionDraft(
            text: 'remote',
            revision: 2,
            authorDeviceName: 'iPhone',
          ),
        ),
      },
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(ChatAttentionDock(state: state), bloc: bloc),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.interactionDraftConflictTitle), findsOneWidget);
    expect(find.text(l10n.interactionDraftConflictBody), findsOneWidget);
    expect(find.text(l10n.chatConflictKeep), findsOneWidget);
    expect(find.text(l10n.chatConflictAccept), findsOneWidget);
  });

  testWidgets('a phone manifest hides diff but keeps approval actions', (
    tester,
  ) async {
    final state = _state(
      running: true,
      capabilities: const DeviceCapabilities(
        approvalActions: true,
        maxPayload: 8 * 1024,
      ),
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalApprove), findsOneWidget);
    expect(find.byType(DiffView), findsNothing);
  });

  testWidgets('a destructive approval blocked by policy asks for access', (
    tester,
  ) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
          risk: ApprovalRisk.destructive,
          requiresApprovalPolicy: true,
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalRiskDestructive), findsOneWidget);
    expect(find.text(l10n.approvalPolicyForbidden), findsOneWidget);
    expect(find.text(l10n.approvalApprove), findsNothing);
    // Отказ доступен всегда: опасное действие можно остановить и без права.
    expect(find.text(l10n.approvalDeny), findsOneWidget);
  });

  testWidgets('an old server still asks to pair a trusted device', (
    tester,
  ) async {
    // Старый демон не присылает `requiresApprovalPolicy`: подсказка должна
    // вести к сопряжению, а не к настройке, которой там нет.
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
          risk: ApprovalRisk.destructive,
          requiresTrustedDevice: true,
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalTrustedDeviceRequired), findsOneWidget);
    expect(find.text(l10n.approvalPolicyForbidden), findsNothing);
  });

  testWidgets('a trusted device can approve a destructive action', (
    tester,
  ) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
          risk: ApprovalRisk.destructive,
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalRiskDestructive), findsOneWidget);
    expect(find.text(l10n.approvalApprove), findsOneWidget);
    expect(find.text(l10n.approvalPolicyForbidden), findsNothing);
  });

  testWidgets('a manifest without approval actions explains where to decide', (
    tester,
  ) async {
    final state = _state(
      running: true,
      capabilities: const DeviceCapabilities(maxPayload: 8 * 1024),
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalDeviceUnsupported), findsOneWidget);
    expect(find.text(l10n.approvalApprove), findsNothing);
    expect(find.text(l10n.approvalDeny), findsNothing);
    expect(find.byType(DiffView), findsNothing);
  });

  testWidgets('several approvals show a bulk once action', (tester) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'Needs confirmation.',
        ),
        ApprovalRequest(
          id: 'ap2',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'pwd',
          reason: 'Needs confirmation.',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        Column(
          children: [
            Expanded(child: ChatTimeline(state: state)),
            ChatAttentionDock(state: state),
          ],
        ),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalBulkCount(2)), findsOneWidget);
    expect(find.text(l10n.approvalAllowAllOnce), findsOneWidget);
    expect(find.text(l10n.approvalTitle), findsNWidgets(2));
  });

  testWidgets('a manifest without approval actions hides the bulk row', (
    tester,
  ) async {
    final state = _state(
      running: true,
      capabilities: const DeviceCapabilities(),
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'Needs confirmation.',
        ),
        ApprovalRequest(
          id: 'ap2',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'pwd',
          reason: 'Needs confirmation.',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    expect(find.text(l10n.approvalBulkCount(2)), findsNothing);
    expect(find.text(l10n.approvalAllowAllOnce), findsNothing);
    expect(find.text(l10n.approvalApprove), findsNothing);
    expect(find.text(l10n.approvalDeviceUnsupported), findsNWidgets(2));
  });

  testWidgets('approval actions wrap on a narrow dock', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'mkdir build',
          reason: 'Needs confirmation.',
        ),
        ApprovalRequest(
          id: 'ap2',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'touch build/out',
          reason: 'Needs confirmation.',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(width: 340, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text(l10n.approvalAllowTurn), findsNWidgets(2));
    expect(find.text(l10n.approvalAllowChat), findsNWidgets(2));
    expect(find.text(l10n.approvalApprove), findsNWidgets(2));
    expect(find.text(l10n.approvalAllowAllOnce), findsOneWidget);
  });

  testWidgets(
    'empty chat centers the composer under the welcome, without suggestions',
    (tester) async {
      final bloc = SeededChatBloc(
        ChatState(
          chatId: 'c',
          chat: Chat(
            id: 'c',
            hostId: 'local',
            title: '',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          hosts: [
            Host(
              id: 'local',
              name: 'Local',
              kind: HostKind.local,
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
          ],
        ),
      );
      addTearDown(bloc.close);
      await tester.binding.setSurfaceSize(const Size(1000, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
      await tester.pumpAndSettle();

      final l10n = AppLocalizations.of(tester.element(find.byType(ChatBody)));
      expect(find.byType(ActionChip), findsNothing);
      expect(find.text(l10n.chatWelcomeTitle), findsOneWidget);
      // Композер в средней части экрана, а не у нижнего края.
      expect(
        tester.getCenter(find.byType(ChatComposer)).dy,
        inInclusiveRange(300, 570),
      );

      // Пустое поле: кнопки отправки нет совсем, а не только неактивна.
      expect(_sendButtonFinder(l10n), findsNothing);
      await tester.enterText(find.byType(TextField), 'Проверь проект');
      await tester.pump();
      expect(
        tester.widget<IconButton>(_sendButtonFinder(l10n)).onPressed,
        isNotNull,
      );
      // Черновик сохраняется с задержкой: дождаться её, иначе таймер останется после теста.
      await tester.pump(const Duration(seconds: 1));
    },
  );

  testWidgets('subagent chat hides the composer', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bloc = SeededChatBloc(_state(count: 2, kind: ChatKind.subagent));
    addTearDown(bloc.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
    await tester.pumpAndSettle();

    expect(find.byType(ChatComposer), findsNothing);
  });

  testWidgets(
    'a handed off chat is read-only and explains where it continues',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1000, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final bloc = SeededChatBloc(
        _state(count: 2).copyWith(handedOffTo: 'iPhone'),
      );
      addTearDown(bloc.close);
      await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
      await tester.pumpAndSettle();

      expect(
        find.text('Chat continued on iPhone. Input is available there.'),
        findsOneWidget,
      );
      // Композер скрыт: сервер всё равно отклонит запись, а показывать поле,
      // которое не отправит текст, нечестно по отношению к пользователю.
      expect(find.byType(ChatComposer), findsNothing);
      // Без id передачи вернуть управление нельзя: снимок старого сервера
      // такого поля не знает.
      expect(find.text('Continue here'), findsNothing);
    },
  );

  testWidgets('a handed off chat offers to take control back', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bloc = SeededChatBloc(
      _state(count: 2)
          .copyWith(handedOffTo: 'iPhone', handedOffHandoffId: 'h1'),
    );
    addTearDown(bloc.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
    await tester.pumpAndSettle();

    expect(find.text('Continue here'), findsOneWidget);
  });

  testWidgets('a handed off chat folds its cards into attention badges', (
    tester,
  ) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
        ),
      ],
    ).copyWith(handedOffTo: 'iPhone');
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    // Наблюдателю чат важнее карточек: входящий запрос виден как бейдж
    // внимания, а не как развёрнутая карточка.
    expect(find.text(l10n.approvalTitle), findsNothing);
    expect(find.text('1'), findsOneWidget);
    // Точные отступы вокруг значка внутри пилюли, а не «примерно столько».
    _expectBadgeIconPadding(tester, 'подтверждение', Icons.lock_clock_outlined);

    // Решение принимает владелец: кнопки на источнике недоступны. Отказ —
    // исключение: остановить опасное действие можно с любого экрана.
    await tester.tap(find.byIcon(Icons.lock_clock_outlined));
    await tester.pumpAndSettle();
    expect(find.text(l10n.approvalTitle), findsOneWidget);
    for (final label in [
      l10n.approvalApprove,
      l10n.approvalAllowTurn,
      l10n.approvalAllowChat,
    ]) {
      final button = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text(label),
          matching: find.byWidgetPredicate(
            (widget) => widget is ButtonStyleButton,
          ),
        ),
      );
      expect(button.onPressed, isNull, reason: label);
    }
    final deny = tester.widget<ButtonStyleButton>(
      find.ancestor(
        of: find.text(l10n.approvalDeny),
        matching: find.byWidgetPredicate(
          (widget) => widget is ButtonStyleButton,
        ),
      ),
    );
    expect(deny.onPressed, isNotNull, reason: l10n.approvalDeny);

    // Обратно в бейджи: чат снова занимает высоту.
    await tester.tap(find.text(l10n.chatDockCollapse));
    await tester.pumpAndSettle();
    expect(find.text(l10n.chatDockCollapse), findsNothing);
    expect(find.byIcon(Icons.keyboard_arrow_up), findsOneWidget);
  });

  testWidgets('an owner keeps attention cards expanded', (tester) async {
    final state = _state(
      running: true,
      approvals: const [
        ApprovalRequest(
          id: 'ap1',
          chatId: 'c',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
        ),
      ],
    );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );

    // Сворачивать нечего: владелец и так должен видеть ожидающее решение.
    expect(find.text(l10n.approvalTitle), findsOneWidget);
    expect(find.text(l10n.chatDockCollapse), findsNothing);
  });

  testWidgets('every attention badge keeps the same air around its icon', (
    tester,
  ) async {
    // Все четыре бейджа сразу: подтверждение, вопрос, выбор по файлам и
    // очередь. Отступы считаются от значка, а не от текста, поэтому проверяются
    // для каждого вида отдельно.
    final state =
        _state(
          running: true,
          approvals: const [
            ApprovalRequest(
              id: 'ap1',
              chatId: 'c',
              toolName: 'run_command',
              summary: 'rm -rf build',
              reason: 'Needs confirmation.',
            ),
          ],
        ).copyWith(
          handedOffTo: 'iPhone',
          questions: const [
            UserQuestion(id: 'q1', chatId: 'c', text: 'continue?'),
          ],
          editFileChanges: const [
            EditFileChangesRequest(
              id: 'e1',
              chatId: 'c',
              files: [],
              shellMayHaveChangedFiles: false,
            ),
          ],
          queue: [QueuedPrompt.user('later')],
        );
    final bloc = SeededChatBloc(state);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        SizedBox(height: 500, child: ChatAttentionDock(state: state)),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();

    // Четыре вида внимания одновременно: подтверждение, вопрос, файлы, очередь.
    expect(find.byType(TextButton), findsNWidgets(4));
    _expectBadgeIconPadding(tester, 'подтверждение', Icons.lock_clock_outlined);
    _expectBadgeIconPadding(tester, 'вопрос', Icons.help_outline);
    _expectBadgeIconPadding(tester, 'файлы', Icons.edit_note_outlined);
    _expectBadgeIconPadding(tester, 'очередь', Icons.queue_outlined);
  });

  testWidgets('a new card in a folded dock only raises the badge count', (
    tester,
  ) async {
    const first = ApprovalRequest(
      id: 'ap1',
      chatId: 'c',
      toolName: 'run_command',
      summary: 'rm -rf build',
      reason: 'Needs confirmation.',
    );
    const second = ApprovalRequest(
      id: 'ap2',
      chatId: 'c',
      toolName: 'write_file',
      summary: 'notes.txt',
      reason: 'Needs confirmation.',
    );
    final bloc = SeededChatBloc(
      _state(
        running: true,
        approvals: const [first],
      ).copyWith(handedOffTo: 'iPhone'),
    );
    addTearDown(bloc.close);
    Widget dock(List<ApprovalRequest> approvals) => _TestApp(
      SizedBox(
        height: 500,
        child: ChatAttentionDock(
          state: _state(
            running: true,
            approvals: approvals,
          ).copyWith(handedOffTo: 'iPhone'),
        ),
      ),
      bloc: bloc,
    );

    await tester.pumpWidget(dock(const [first]));
    await tester.pumpAndSettle();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(ChatAttentionDock)),
    );
    expect(find.text('1'), findsOneWidget);

    // Второй запрос приходит, пока наблюдатель смотрит чат: он не разворачивает
    // карточки, а только увеличивает счётчик внимания.
    await tester.pumpWidget(dock(const [first, second]));
    await tester.pumpAndSettle();
    expect(find.text('2'), findsOneWidget);
    expect(find.text(l10n.approvalTitle), findsNothing);
  });

  testWidgets('control chip keeps a long device name inside the header', (
    tester,
  ) async {
    // Узкий экран: длинное имя устройства в чипе управления не должно
    // раздувать шапку. Полное имя остаётся в виджете и подсказке, а текст
    // обрезается многоточием.
    await tester.binding.setSurfaceSize(const Size(400, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bloc = SeededChatBloc(
      _state(count: 2).copyWith(
        clientSessions: [
          _clientSession(
            id: 's1',
            clientId: 'install-1',
            deviceName: 'Текущий экран',
            current: true,
          ),
          _clientSession(
            id: 's2',
            clientId: 'install-2',
            deviceName: 'Рабочий MacBook Pro 16 дюймов',
            current: false,
            control: true,
          ),
        ],
      ),
    );
    addTearDown(bloc.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text('Control on Рабочий MacBook Pro 16 дюймов'),
      findsOneWidget,
    );
  });

  testWidgets('control chip becomes an icon on a tiny header', (tester) async {
    // На телефоне рядом с кнопкой боковой панели и кнопкой соседей подпись
    // чипа не помещается даже с ограничением ширины. Остаётся значок, а
    // состояние и имя устройства объясняет подсказка.
    await tester.binding.setSurfaceSize(const Size(200, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final bloc = SeededChatBloc(
      _state(count: 2).copyWith(
        clientSessions: [
          _clientSession(
            id: 's1',
            clientId: 'install-1',
            deviceName: 'Текущий экран',
            current: true,
          ),
          _clientSession(
            id: 's2',
            clientId: 'install-2',
            deviceName: 'ProbablyWorks · web',
            current: false,
            control: true,
          ),
        ],
      ),
    );
    addTearDown(bloc.close);
    await tester.pumpWidget(
      _TestApp(
        ChatBody(
          leading: IconButton(
            // ignore: no-empty-block, тесту важна только ширина кнопки
            onPressed: () {},
            icon: const Icon(Icons.menu),
          ),
        ),
        bloc: bloc,
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final chip = tester.widget<MetaChip>(find.byType(MetaChip));
    expect(chip.label, isNull);
    expect(chip.icon, Icons.pan_tool_outlined);
    expect(chip.tooltip, contains('ProbablyWorks · web'));
  });

  testWidgets('chat with messages keeps the composer at the bottom', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1000, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _TestApp(const ChatBody(), bloc: SeededChatBloc(_state(count: 2))),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        AppLocalizations.of(tester.element(find.byType(ChatBody)))
            .chatWelcomeTitle,
      ),
      findsNothing,
    );
    expect(tester.getCenter(find.byType(ChatComposer)).dy, greaterThan(600));
  });

  testWidgets(
    'finished turns keep copy, regenerate and fork actions in order',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 500));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final start = DateTime(2026);
      final messages = [
        for (var i = 0; i < 2; i++) ...[
          ChatMessage(
            id: 'u$i',
            chatId: 'c',
            seq: i * 2 + 1,
            role: MessageRole.user,
            createdAt: start.add(Duration(minutes: i)),
            text: 'Question $i',
          ),
          ChatMessage(
            id: 'a$i',
            chatId: 'c',
            seq: i * 2 + 2,
            role: MessageRole.assistant,
            createdAt: start.add(Duration(minutes: i, seconds: 5)),
            text: 'Answer $i',
          ),
        ],
      ];
      var regenerated = false;
      String? forkedId;
      await tester.pumpWidget(
        _TestApp(
          SizedBox(
            height: 500,
            child: ChatTimeline(
              state: ChatState(chatId: 'c', messages: messages),
              onRegenerate: () => regenerated = true,
              onForkMessage: (message) => forkedId = message.id,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Finder copyIn(String id) => find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is ChatMessageTile && w.message.id == id,
        ),
        matching: find.byIcon(Icons.copy_outlined),
      );
      Finder importIn(String id, IconData icon) => find.descendant(
        of: find.byWidgetPredicate(
          (w) => w is ChatMessageTile && w.message.id == id,
        ),
        matching: find.byIcon(icon),
      );
      Finder regenerateIn(String id) => importIn(id, Icons.refresh);
      Finder forkIn(String id) => importIn(id, Icons.call_split);
      expect(copyIn('u0'), findsNothing);
      expect(copyIn('a0'), findsOneWidget);
      expect(copyIn('a1'), findsOneWidget);
      expect(regenerateIn('a0'), findsNothing);
      expect(regenerateIn('a1'), findsOneWidget);
      expect(forkIn('a0'), findsOneWidget);
      expect(forkIn('a1'), findsOneWidget);

      final copyX = tester.getCenter(copyIn('a1')).dx;
      final refreshX = tester.getCenter(regenerateIn('a1')).dx;
      final forkX = tester.getCenter(forkIn('a1')).dx;
      expect(copyX, lessThan(refreshX));
      expect(refreshX, lessThan(forkX));
      expect(regenerated, isFalse);
      expect(forkedId, isNull);
    },
  );

  testWidgets('side chat action follows final answers only', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final start = DateTime(2026);
    final messages = [
      ChatMessage(
        id: 'u0',
        chatId: 'c',
        seq: 1,
        role: MessageRole.user,
        createdAt: start,
        text: 'Question',
      ),
      ChatMessage(
        id: 'step',
        chatId: 'c',
        seq: 2,
        role: MessageRole.assistant,
        createdAt: start.add(const Duration(seconds: 1)),
        text: 'Checking the file',
        toolCalls: const [
          ToolCallRef(id: 'call1', name: 'read_file', arguments: '{}'),
        ],
      ),
      ChatMessage(
        id: 'tool',
        chatId: 'c',
        seq: 3,
        role: MessageRole.tool,
        createdAt: start.add(const Duration(seconds: 2)),
        text: 'result',
        toolCallId: 'call1',
      ),
      ChatMessage(
        id: 'a0',
        chatId: 'c',
        seq: 4,
        role: MessageRole.assistant,
        createdAt: start.add(const Duration(seconds: 3)),
        text: 'Answer',
      ),
    ];
    String? sideId;
    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(
            state: ChatState(chatId: 'c', messages: messages),
            onSideChatMessage: (message) => sideId = message.id,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    Finder sideIn(String id) => find.descendant(
      of: find.byWidgetPredicate(
        (w) => w is ChatMessageTile && w.message.id == id,
      ),
      matching: find.byIcon(Icons.question_answer_outlined),
    );
    // Шаг инструмента не годится в точку ветки: копия закончилась бы вызовом
    // без результата. Действие есть только у финального ответа.
    expect(sideIn('step'), findsNothing);
    expect(sideIn('a0'), findsOneWidget);
    expect(sideId, isNull);
  });

  test('deleting a side chat removes it from the header list', () async {
    final side = Chat(
      id: 'side1',
      hostId: 'local',
      kind: ChatKind.side,
      parentChatId: 'c',
      originMessageId: 'a1',
      title: 'Why this file?',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    final bloc = SeededChatBloc(ChatState(chatId: 'c', sideChats: [side]));
    addTearDown(bloc.close);

    bloc.sideChatDeleted(side.id);
    await pumpEventQueue();

    expect(bloc.state.sideChats, isEmpty);
  });

  testWidgets('side chats button appears only with branches', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final without = SeededChatBloc(
      _state(count: 2),
      hub: _SideChatsHub(Future.value(const [])),
    );
    addTearDown(without.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: without));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.alt_route), findsNothing);

    final side = Chat(
      id: 'side1',
      hostId: 'local',
      kind: ChatKind.side,
      parentChatId: 'c',
      originMessageId: 'a1',
      title: 'Why this file?',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    final withSide = SeededChatBloc(
      _state(count: 2).copyWith(sideChats: [side]),
      hub: _SideChatsHub(Future.value([side])),
    );
    addTearDown(withSide.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: withSide));
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(tester.element(find.byType(ChatBody)));
    expect(find.byIcon(Icons.alt_route), findsOneWidget);
    await tester.tap(find.byIcon(Icons.alt_route));
    await tester.pumpAndSettle();

    expect(find.text(l10n.chatSideChats), findsOneWidget);
    expect(find.text('Why this file?'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
  });

  testWidgets('side chats menu stays within a small screen', (tester) async {
    const height = 240.0;
    await tester.binding.setSurfaceSize(const Size(360, height));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final branches = [
      for (var index = 0; index < 30; index++)
        Chat(
          id: 'side$index',
          hostId: 'local',
          kind: ChatKind.side,
          parentChatId: 'c',
          originMessageId: 'a1',
          title: 'Branch with a fairly long title $index',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
    ];
    final bloc = SeededChatBloc(
      _state(count: 2).copyWith(sideChats: branches),
      hub: _SideChatsHub(Future.value(branches)),
    );
    addTearDown(bloc.close);
    await tester.pumpWidget(_TestApp(const ChatBody(), bloc: bloc));
    await tester.pumpAndSettle();
    expect(bloc.state.sideChats, hasLength(30));
    expect(bloc.supportsSideChats, isTrue);
    expect(bloc.state.readOnly, isFalse);
    expect(bloc.state.unsaved, isFalse);
    expect(find.byType(SideChatsMenu), findsOneWidget);

    await tester.tap(find.byIcon(Icons.alt_route));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final firstItem = tester.getRect(find.byType(MenuItemButton).first);
    expect(firstItem.top, greaterThanOrEqualTo(0));
    expect(firstItem.bottom, lessThanOrEqualTo(height));
    // Длинный список прокручивается внутри меню, а не растягивает его.
    expect(find.byType(Scrollable), findsWidgets);
  });

  testWidgets('copy follows the closing answer of the last finished turn', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final start = DateTime(2026);
    ChatMessage at(
      String id,
      int seq,
      MessageRole role,
      int seconds, {
      String text = '',
      List<ToolCallRef> calls = const [],
    }) => ChatMessage(
      id: id,
      chatId: 'c',
      seq: seq,
      role: role,
      createdAt: start.add(Duration(seconds: seconds)),
      text: text,
      toolCalls: calls,
    );
    // Первый ход закрыт текстом. Второй: промежуточный текст с командой и закрытие через finish.
    final messages = [
      at('u1', 1, MessageRole.user, 0, text: 'First'),
      at(
        'a1',
        2,
        MessageRole.assistant,
        1,
        text: 'Reading',
        calls: const [
          ToolCallRef(id: 'c1', name: 'run_command', arguments: '{}'),
        ],
      ),
      at('t1', 3, MessageRole.tool, 2, text: 'ok'),
      at('a2', 4, MessageRole.assistant, 5, text: 'First answer'),
      at('u2', 5, MessageRole.user, 60, text: 'Second'),
      at(
        'a3',
        6,
        MessageRole.assistant,
        61,
        text: 'Still working',
        calls: const [
          ToolCallRef(id: 'c2', name: 'run_command', arguments: '{}'),
        ],
      ),
      at('t2', 7, MessageRole.tool, 62, text: 'ok'),
      at(
        'a4',
        8,
        MessageRole.assistant,
        63,
        text: 'Second answer',
        calls: const [ToolCallRef(id: 'c3', name: 'finish', arguments: '{}')],
      ),
      at('t3', 9, MessageRole.tool, 64, text: 'summary'),
    ];

    Future<void> pump({required bool running}) => tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(
            state: ChatState(
              chatId: 'c',
              messages: messages,
              isRunning: running,
            ),
          ),
        ),
      ),
    );

    List<String> copiedIds() {
      final ids = <String>[];
      for (final element in find.byType(ChatMessageTile).evaluate()) {
        final tile = element.widget as ChatMessageTile;
        final copy = find.descendant(
          of: find.byWidget(tile),
          matching: find.byIcon(Icons.copy_outlined),
        );
        if (copy.evaluate().isNotEmpty) ids.add(tile.message.id);
      }
      return ids;
    }

    await pump(running: false);
    await tester.pumpAndSettle();
    expect(copiedIds(), ['a2', 'a4']);

    // Второй ход ещё идёт: его сообщения не ответ, кнопка первого хода остаётся.
    await pump(running: true);
    await tester.pumpAndSettle();
    expect(copiedIds(), ['a2']);
  });

  testWidgets('each finished task shows its own time under its final answer', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 500));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final start = DateTime(2026);
    ChatMessage at(
      String id,
      int seq,
      MessageRole role,
      int seconds, {
      String text = '',
      List<ToolCallRef> calls = const [],
    }) => ChatMessage(
      id: id,
      chatId: 'c',
      seq: seq,
      role: role,
      createdAt: start.add(Duration(seconds: seconds)),
      text: text,
      toolCalls: calls,
    );
    // Первое задание: шаг с командой, результат, финальный ответ (на 5-й секунде).
    // Второе: финальный ответ через finish (на 63-й секунде, результат finish — на 64-й).
    final messages = [
      at('u1', 1, MessageRole.user, 0, text: 'First'),
      at(
        'a1',
        2,
        MessageRole.assistant,
        1,
        text: 'Reading',
        calls: const [
          ToolCallRef(id: 'c1', name: 'run_command', arguments: '{}'),
        ],
      ),
      at('t1', 3, MessageRole.tool, 2, text: 'ok'),
      at('a2', 4, MessageRole.assistant, 5, text: 'First answer'),
      at('u2', 5, MessageRole.user, 60, text: 'Second'),
      at(
        'a3',
        6,
        MessageRole.assistant,
        63,
        text: 'Second answer',
        calls: const [ToolCallRef(id: 'c2', name: 'finish', arguments: '{}')],
      ),
      at('t2', 7, MessageRole.tool, 64, text: 'summary'),
    ];

    Future<void> pump({required bool running}) => tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 500,
          child: ChatTimeline(
            state: ChatState(
              chatId: 'c',
              messages: messages,
              isRunning: running,
            ),
          ),
        ),
      ),
    );

    await pump(running: false);
    await tester.pumpAndSettle();
    expect(find.text('5s'), findsOneWidget);
    expect(find.text('4s'), findsOneWidget);

    // Пока ход идёт, последнее задание без времени; законченное первое задание своё время сохраняет.
    await pump(running: true);
    await tester.pumpAndSettle();
    expect(find.text('4s'), findsNothing);
  });

  testWidgets(
    'the list keeps a third of its height free below the last message',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(_TestApp(ChatTimeline(state: _state())));
      await tester.pumpAndSettle();

      final gap = tester.getSize(find.byKey(const ValueKey('timeline-gap')));
      expect(gap.height, closeTo(600 / 3, 0.5));
    },
  );

  testWidgets('a short chat still pins its last question to the top', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_TestApp(ChatTimeline(state: _state(count: 2))));
    await tester.pumpAndSettle();

    // Короткий чат тоже занимает окно до отступа: вопрос стоит у верха, отступ внизу не пропадает.
    expect(_fromEnd(_position(tester)), closeTo(_followOffset, 1));
    final window = tester.getRect(find.byType(CustomScrollView));
    final question = _visibleTops(tester)['m2'];
    expect(question, isNotNull);
    expect(question! - window.top, closeTo(AppSpacing.md, 0.5));
  });

  testWidgets('width change does not rebuild timeline rows', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final counter = _BuildCounter();
    final editor = _CountingEditor(counter: counter);
    await tester.pumpWidget(
      _TestApp(
        ChatTimeline(
          state: _state(count: 3),
          editingMessageId: 'm1',
          messageEditor: editor,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final before = counter.builds;

    await tester.binding.setSurfaceSize(const Size(900, 600));
    await tester.pumpAndSettle();

    expect(counter.builds, before);
  });

  testWidgets('streamed text comes from ChatStreamState', (tester) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final base = _state(count: 3);
    final stream = ValueNotifier(ChatStreamState.empty);
    addTearDown(stream.dispose);
    await tester.pumpWidget(
      _TestApp(ChatTimeline(state: base, stream: stream)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Live answer'), findsNothing);

    stream.value = const ChatStreamState(text: 'Live answer');
    await tester.pumpAndSettle();
    expect(find.text('Live answer'), findsOneWidget);
  });

  testWidgets('streamed answer keeps its end at the bottom of the window', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    // Длинный чат: короткий не может прокрутиться до конца отступа, и его ответ стоит сверху.
    final base = _state(count: 20);
    final stream = ValueNotifier(ChatStreamState.empty);
    addTearDown(stream.dispose);
    await tester.pumpWidget(
      _TestApp(ChatTimeline(state: base, stream: stream)),
    );
    await tester.pumpAndSettle();
    for (var i = 1; i <= 5; i++) {
      stream.value = ChatStreamState(text: 'Line $i\n\n' * (i * 3));
      await tester.pumpAndSettle();
      expect(_fromEnd(_position(tester)), closeTo(_followOffset, 1));
    }
  });

  testWidgets('scrolling back down to the newest message resumes following', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      _TestApp(SizedBox(height: 600, child: ChatTimeline(state: _state()))),
    );
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 300));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, -1000));
    await tester.pumpAndSettle();
    expect(_fromEnd(_position(tester)), closeTo(_followOffset, 1));
  });

  testWidgets('a follower follows the source position and its end', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final base = _state(count: 20);
    final me = _clientSession(
      id: 's1',
      clientId: 'tablet',
      deviceName: 'Tablet',
      current: true,
      followSession: 's2',
    );
    final sourceAt = _clientSession(
      id: 's2',
      clientId: 'desktop',
      deviceName: 'Desktop',
      current: false,
      activeChatId: 'c',
      lastVisibleSeq: 5,
    );

    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 600,
          child: ChatTimeline(
            state: base.copyWith(clientSessions: [me, sourceAt]),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Источник остановился на пятом сообщении: лента наблюдателя уходит с
    // конца и показывает это место.
    expect(_fromEnd(_position(tester)), greaterThan(100));
    expect(_visibleTops(tester).keys, contains('m5'));

    final sourceAtEnd = _clientSession(
      id: 's2',
      clientId: 'desktop',
      deviceName: 'Desktop',
      current: false,
      activeChatId: 'c',
    );
    await tester.pumpWidget(
      _TestApp(
        SizedBox(
          height: 600,
          child: ChatTimeline(
            state: base.copyWith(clientSessions: [me, sourceAtEnd]),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // null у источника означает конец ленты, а не отсутствие позиции.
    expect(_fromEnd(_position(tester)), closeTo(_followOffset, 1));
  });

  testWidgets(
    'a follower falls back to the end when the source position is missing',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final me = _clientSession(
        id: 's1',
        clientId: 'tablet',
        deviceName: 'Tablet',
        current: true,
        followSession: 's2',
      );
      Widget build(int count, int? seq) => _TestApp(
        SizedBox(
          height: 600,
          child: ChatTimeline(
            state: _state(count: count).copyWith(
              clientSessions: [
                me,
                _clientSession(
                  id: 's2',
                  clientId: 'desktop',
                  deviceName: 'Desktop',
                  current: false,
                  activeChatId: 'c',
                  lastVisibleSeq: seq,
                ),
              ],
            ),
          ),
        ),
      );

      await tester.pumpWidget(build(20, 5));
      await tester.pumpAndSettle();
      expect(_fromEnd(_position(tester)), greaterThan(100));

      // Источник ушёл вперёд за загруженную ленту: сообщения ещё нет. Лента
      // догружается, но так и не доходит до этой позиции.
      for (final count in [21, 41, 61, 81]) {
        await tester.pumpWidget(build(count, 999));
        await tester.pumpAndSettle();
      }

      // Повторы ограничены: после трёх догрузок экран показывает конец,
      // а не перебирает ленту на каждом снимке присутствия.
      expect(_fromEnd(_position(tester)), closeTo(_followOffset, 1));
    },
  );

  testWidgets('an opened step output stays open when a newer message arrives', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final start = DateTime(2026);
    final runs = [
      ToolRun(
        id: 'r1',
        chatId: 'c',
        messageId: 'm2',
        toolName: 'run_command',
        argsJson: '{}',
        command: 'flutter analyze',
        outputText: 'No issues found!',
        status: ToolRunStatus.done,
        startedAt: start,
        finishedAt: start.add(const Duration(seconds: 3)),
      ),
    ];
    final base = _state(count: 2, runs: runs);
    await tester.pumpWidget(_TestApp(ChatTimeline(state: base)));
    await tester.pumpAndSettle();
    await tester.tap(find.text('flutter analyze'));
    await tester.pumpAndSettle();
    expect(find.byType(CommandOutput), findsOneWidget);

    // Новое сообщение встаёт в начало списка, и элементы сдвигаются по индексу. Раскрытая группа
    // должна остаться на своём сообщении, а не перейти к соседнему.
    await tester.pumpWidget(
      _TestApp(
        ChatTimeline(
          state: base.copyWith(
            messages: [
              ...base.messages,
              ChatMessage(
                id: 'm3',
                chatId: 'c',
                seq: 3,
                role: MessageRole.assistant,
                createdAt: DateTime(2026),
                text: 'Answer 3',
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('flutter analyze'), findsOneWidget);
  });

  testWidgets('reading history keeps the text under the reader still', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_TestApp(ChatTimeline(state: _variedState(40))));
    await tester.pumpAndSettle();

    // Прокрутка вверх: элементы выше окна дорисовываются и получают свою высоту. Текст на экране
    // не должен сдвигаться ни на пиксель относительно того, как он ушёл при прокрутке.
    for (var step = 0; step < 30; step++) {
      final before = _visibleTops(tester);
      final pixelsBefore = _position(tester).pixels;
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 40));
      await tester.pump();
      final scrolled = _position(tester).pixels - pixelsBefore;
      final after = _visibleTops(tester);
      for (final id in before.keys.where(after.containsKey)) {
        expect(
          after[id]! - before[id]!,
          closeTo(-scrolled, 0.5),
          reason: 'step $step, $id',
        );
      }
    }
  });
}

/// Хаб только с боковыми ветками: остальные методы в виджет-тесте не нужны.
final class _SideChatsHub implements ChatApi, SideChatsApi {
  _SideChatsHub(this.result);

  final Future<List<Chat>> result;

  @override
  bool get supportsSideChats => true;

  @override
  Future<List<Chat>> sideChats(String chatId) => result;

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in widget tests');
}
