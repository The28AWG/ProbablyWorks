import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_timeline.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

ChatState _state({
  int count = 40,
  int? restoreAnchorSeq,
  int restoreAnchorRevision = 0,
  int? unreadFromSeq,
  int lastReadSeq = 0,
  int unreadCount = 0,
}) {
  final now = DateTime.utc(2026, 11, 29);
  return ChatState(
    chatId: 'c1',
    chat: Chat(
      id: 'c1',
      hostId: 'local',
      title: 'Chat',
      lastReadSeq: lastReadSeq,
      lastMessageSeq: count,
      unreadCount: unreadCount,
      createdAt: now,
      updatedAt: now,
    ),
    messages: [
      for (var i = 0; i < count; i++)
        ChatMessage(
          id: 'm$i',
          chatId: 'c1',
          seq: i + 1,
          role: i.isEven ? MessageRole.user : MessageRole.assistant,
          text: 'message $i',
          createdAt: now,
        ),
    ],
    restoreAnchorSeq: restoreAnchorSeq,
    restoreAnchorRevision: restoreAnchorRevision,
    unreadFromSeq: unreadFromSeq,
  );
}

/// Приложение теста: лента с заданным состоянием в окне фиксированной высоты.
class _TimelineApp extends StatelessWidget {
  const _TimelineApp(this.state, {this.onAnchorChanged});

  final ChatState state;
  final ValueChanged<int?>? onAnchorChanged;

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: SizedBox(
        height: 320,
        child: ChatTimeline(
          state: state,
          unreadMessageId: state.firstUnreadMessageId,
          onAnchorChanged: onAnchorChanged,
        ),
      ),
    ),
  );
}

/// Текущая прокрутка ленты: внутри `CustomScrollView` она одна.
double _scrollPixels(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byType(CustomScrollView),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position
    .pixels;

void main() {
  testWidgets('opens at the saved position when there is no unread', (
    tester,
  ) async {
    final reported = <int?>[];
    // Якорь — нижняя граница message 19; лента должна открыться на нём, а не
    // на самом низу и не на первом непрочитанном.
    await tester.pumpWidget(
      _TimelineApp(_state(restoreAnchorSeq: 21), onAnchorChanged: reported.add),
    );
    await tester.pumpAndSettle();

    expect(find.text('message 20'), findsOneWidget);
    expect(find.text('message 39'), findsNothing);
    expect(find.text('New messages'), findsNothing);
    expect(find.text('To latest'), findsOneWidget);
    // После перехода лента сообщает своё место вызывающему, чтобы следующее
    // открытие не потеряло его.
    expect(reported, contains(21));
  });

  testWidgets('unread wins over the saved position', (tester) async {
    await tester.pumpWidget(
      _TimelineApp(
        _state(
          restoreAnchorSeq: 5,
          unreadFromSeq: 30,
          lastReadSeq: 30,
          unreadCount: 2,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('New messages'), findsOneWidget);
    expect(find.text('message 30'), findsOneWidget);
    expect(find.text('message 31'), findsOneWidget);
    expect(find.text('message 4'), findsNothing);
  });

  testWidgets('scrolling up reports the anchor, the end clears it', (
    tester,
  ) async {
    final reported = <int?>[];
    await tester.pumpWidget(
      _TimelineApp(_state(), onAnchorChanged: reported.add),
    );
    await tester.pumpAndSettle();

    // Вниз ленты: якоря нет.
    expect(reported, isEmpty);

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 400));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 500));

    expect(reported.last, isNotNull);
    expect(reported.last, greaterThan(0));

    await tester.tap(find.text('To latest'));
    await tester.pumpAndSettle();

    expect(reported.last, isNull);
  });

  testWidgets('new messages above the reader show a notice without jumping', (
    tester,
  ) async {
    await tester.pumpWidget(_TimelineApp(_state()));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 400));
    await tester.pumpAndSettle();
    final position = _scrollPixels(tester);

    await tester.pumpWidget(_TimelineApp(_state(count: 42)));
    await tester.pumpAndSettle();

    expect(find.text('New messages arrived'), findsOneWidget);
    expect(find.text('To latest'), findsOneWidget);

    final after = _scrollPixels(tester);
    // Лента не прыгнула к новому сообщению.
    expect(after, position);

    await tester.tap(find.text('To latest'));
    await tester.pumpAndSettle();

    expect(find.text('New messages arrived'), findsNothing);
  });

  testWidgets('a new restore request moves an already open timeline', (
    tester,
  ) async {
    // Handoff может прийти, когда чат уже открыт: номер запроса меняется, и
    // лента обязана перейти к переданному месту, а не остаться на прежнем.
    await tester.pumpWidget(_TimelineApp(_state()));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _TimelineApp(_state(restoreAnchorSeq: 21, restoreAnchorRevision: 1)),
    );
    await tester.pumpAndSettle();

    expect(find.text('message 20'), findsOneWidget);
    expect(find.text('message 39'), findsNothing);
  });

  testWidgets('an accepted handoff wins over the unread divider', (
    tester,
  ) async {
    // Обычное открытие уступает непрочитанному, но explicit handoff — нет:
    // пользователь сам попросил продолжить с переданного места.
    await tester.pumpWidget(
      _TimelineApp(_state(unreadFromSeq: 30, lastReadSeq: 30, unreadCount: 2)),
    );
    await tester.pumpAndSettle();
    expect(find.text('New messages'), findsOneWidget);

    await tester.pumpWidget(
      _TimelineApp(
        _state(
          unreadFromSeq: 30,
          lastReadSeq: 30,
          unreadCount: 2,
          restoreAnchorSeq: 21,
          restoreAnchorRevision: 1,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('message 20'), findsOneWidget);
    expect(find.text('message 30'), findsNothing);
  });

  testWidgets('leaving before the write delay still saves the position', (
    tester,
  ) async {
    final reported = <int?>[];
    await tester.pumpWidget(
      _TimelineApp(_state(), onAnchorChanged: reported.add),
    );
    await tester.pumpAndSettle();

    await tester.drag(find.byType(CustomScrollView), const Offset(0, 400));
    await tester.pump();
    // Задержка записи ещё не прошла: в хранилище позиция не ушла.
    expect(reported, isEmpty);

    // Экран уходит до срабатывания таймера. Позиция всё равно должна быть
    // сохранена: в `dispose` раскладка уже снята, поэтому пишем раньше.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    expect(reported.last, isNotNull);
  });
}
