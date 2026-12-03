import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/recent_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/widgets/handoff_request_banner.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_chats_menu.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_summary.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';

void main() {
  testWidgets('shows the restored workspace chats and closes an inactive one', (
    tester,
  ) async {
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final api = _WorkspaceAgentApi(chats.stream);
    final list = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    workspace.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );
    chats.add([_chat('c1', 'Fix the build'), _chat('c2', 'Review')]);
    await tester.pump();
    expect(list.state.chats, hasLength(2));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider(
              create: (_) => RecentChatsCubit(MemoryClientSettings())..load(),
            ),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byIcon(Icons.workspaces_outline), findsOneWidget);
    expect(find.text('Fix the build'), findsNothing);

    await tester.tap(find.byIcon(Icons.workspaces_outline));
    await tester.pumpAndSettle();

    expect(find.text('Recent chats'), findsOneWidget);
    expect(find.text('Clear'), findsOneWidget);
    final closeButtons = find.byIcon(Icons.close);
    expect(closeButtons, findsNWidgets(2));
    expect(find.text('Fix the build'), findsOneWidget);
    expect(find.text('Review'), findsOneWidget);

    // Закрытие неактивного чата не меняет маршрут: список просто убирает
    // пункт, а активная кнопка остаётся, пока есть что переключать.
    await tester.tap(closeButtons.last);
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.workspaces_outline), findsNothing);
    expect(find.byIcon(Icons.close), findsNothing);
  });

  testWidgets('closing an inactive chat keeps the list open', (tester) async {
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final list = ChatListCubit(
      _WorkspaceAgentApi(chats.stream),
      ChatDraftStore.unbound(),
    );
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    workspace.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
          ClientWorkspaceChat(id: 'c3', title: 'Notes'),
        ],
        activeChatId: 'c1',
      ),
    );
    chats.add([
      _chat('c1', 'Fix the build'),
      _chat('c2', 'Review'),
      _chat('c3', 'Notes'),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider(
              create: (_) => RecentChatsCubit(MemoryClientSettings())..load(),
            ),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byIcon(Icons.workspaces_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.close).at(1));
    await tester.pumpAndSettle();

    expect(find.text('Recent chats'), findsOneWidget);
    expect(find.text('Fix the build'), findsOneWidget);
    expect(find.text('Review'), findsNothing);
    expect(find.text('Notes'), findsOneWidget);
    expect(workspace.state.openChatIds, ['c1', 'c3']);
  });

  testWidgets('menu stays within a small screen', (tester) async {
    const height = 240.0;
    await tester.binding.setSurfaceSize(const Size(360, height));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final list = ChatListCubit(
      _WorkspaceAgentApi(chats.stream),
      ChatDraftStore.unbound(),
    );
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    final values = [
      for (var index = 0; index < 12; index++)
        _chat('c$index', 'Chat with a fairly long title $index'),
    ];
    workspace.restore(
      ClientWorkspace(
        chats: [
          for (final chat in values)
            ClientWorkspaceChat(id: chat.id, title: chat.title),
        ],
        activeChatId: values.first.id,
      ),
    );
    chats.add(values);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider(
              create: (_) => RecentChatsCubit(MemoryClientSettings())..load(),
            ),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byIcon(Icons.workspaces_outline));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    final firstItem = tester.getRect(find.byType(MenuItemButton).first);
    expect(firstItem.top, greaterThanOrEqualTo(0));
    expect(firstItem.bottom, lessThanOrEqualTo(height));
    // Длинный список прокручивается внутри меню, а не растягивает его.
    expect(find.byType(Scrollable), findsWidgets);
  });

  testWidgets('can be hidden by the interface setting', (tester) async {
    final recent = RecentChatsCubit(
      MemoryClientSettings({ClientSettingsKeys.showRecentChats: 'false'}),
    );
    await recent.load();
    addTearDown(recent.close);
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final list = ChatListCubit(
      _WorkspaceAgentApi(chats.stream),
      ChatDraftStore.unbound(),
    );
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    workspace.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );
    chats.add([_chat('c1', 'Fix the build'), _chat('c2', 'Review')]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider.value(value: recent),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byIcon(Icons.workspaces_outline), findsNothing);

    await recent.setVisible(true);
    await tester.pump();

    expect(find.byIcon(Icons.workspaces_outline), findsOneWidget);
  });

  testWidgets('shows transferred titles before the chat list loads', (
    tester,
  ) async {
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final api = _WorkspaceAgentApi(chats.stream);
    final list = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    workspace.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider(
              create: (_) => RecentChatsCubit(MemoryClientSettings())..load(),
            ),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();

    // Список чатов ещё пуст, но подписи пришли вместе с рабочей областью.
    await tester.tap(find.byIcon(Icons.workspaces_outline));
    await tester.pumpAndSettle();

    expect(find.text('Fix the build'), findsOneWidget);
    expect(find.text('Review'), findsOneWidget);
    expect(find.text('New chat'), findsNothing);
  });

  testWidgets('prefers the fresh chat list title after a rename', (
    tester,
  ) async {
    final chats = StreamController<List<Chat>>.broadcast(sync: true);
    addTearDown(chats.close);
    final list = ChatListCubit(
      _WorkspaceAgentApi(chats.stream),
      ChatDraftStore.unbound(),
    );
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);
    // Подписи из handoff могли устареть: полоса обязана показать название из
    // списка чатов, иначе переименование выглядит как потерянное действие.
    workspace.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Stale name'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeChatId: 'c1',
      ),
    );
    chats.add([_chat('c1', 'Old name'), _chat('c2', 'Review')]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
            BlocProvider(
              create: (_) => RecentChatsCubit(MemoryClientSettings())..load(),
            ),
          ],
          child: const Scaffold(body: WorkspaceChatsMenu()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.tap(find.byIcon(Icons.workspaces_outline));
    await tester.pumpAndSettle();

    expect(find.text('Old name'), findsOneWidget);
    expect(find.text('Stale name'), findsNothing);

    // Переименование обновляет список чатов, а не снимок рабочей области.
    chats.add([_chat('c1', 'New name'), _chat('c2', 'Review')]);
    // Список обновляется синхронно, полосе нужен ещё кадр на перестройку.
    await tester.pump();
    await tester.pump();
    expect(list.state.chats.first.title, 'New name');

    expect(find.text('New name'), findsOneWidget);
    expect(find.text('Old name'), findsNothing);
  });

  testWidgets('offers to restore a whole workspace', (tester) async {
    final api = _WorkspaceAgentApi(
      const Stream.empty(),
      handoffs: ClientHandoffSnapshot(
        pending: [
          ClientHandoffRequestView(
            id: 'h1',
            chatId: 'c1',
            chatTitle: 'Fix the build',
            fromSessionId: 'mac',
            fromDeviceName: 'MacBook',
            toSessionId: 'phone',
            mode: ClientHandoffMode.move,
            workspace: const ClientWorkspace(
              chats: [
                ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
                ClientWorkspaceChat(id: 'c2', title: 'Review'),
              ],
              activeChatId: 'c1',
              activeArea: ClientWorkspaceArea.projects,
              activeProjectId: 'p1',
            ),
            createdAt: DateTime(2026),
            expiresAt: DateTime(2026, 1, 2),
          ),
        ],
        revision: 1,
      ),
    );
    final list = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(list.close);
    final workspace = WorkspaceChatsCubit();
    addTearDown(workspace.close);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: MultiBlocProvider(
          providers: [
            BlocProvider.value(value: list),
            BlocProvider.value(value: workspace),
          ],
          child: const Scaffold(body: HandoffRequestHost()),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('Workspace from another device?'), findsOneWidget);
    expect(find.textContaining('2 chats · Projects'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'Restore'), findsOneWidget);

    await tester.tap(find.text('Not now'));
    await tester.pump();
    await tester.pump();
    expect(api.declined, ['h1']);
    expect(find.text('Workspace from another device?'), findsNothing);
  });

  test('summary names the chats and the transferred section', () async {
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));

    final summary = workspaceSummary(
      l10n,
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
        ],
        activeArea: ClientWorkspaceArea.projects,
      ),
    );

    expect(summary, '2 chats · Projects');
  });
}

Chat _chat(String id, String title) => Chat(
  id: id,
  hostId: 'local',
  title: title,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

/// Минимальный агент: полосе нужны только чаты, хост и статус, а баннеру —
/// снимок handoff.
final class _WorkspaceAgentApi implements AgentApi, ClientHandoffApi {
  _WorkspaceAgentApi(
    this._chats, {
    this.handoffs = const ClientHandoffSnapshot(),
  });

  final Stream<List<Chat>> _chats;
  final ClientHandoffSnapshot handoffs;
  final declined = <String>[];
  final cancelled = <String>[];

  @override
  bool get supportsHandoff => true;

  @override
  bool get supportsWorkspace => true;

  @override
  Stream<ClientHandoffEvent> get handoffEvents => const Stream.empty();

  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async => handoffs;

  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) => throw UnsupportedError('not used in this test');

  @override
  Future<void> acceptHandoff(String handoffId) =>
      throw UnsupportedError('not used in this test');

  @override
  Future<void> declineHandoff(String handoffId) async {
    declined.add(handoffId);
  }

  @override
  Future<void> cancelHandoff(String handoffId) async {
    cancelled.add(handoffId);
  }

  @override
  Stream<List<Chat>> watchChats() => _chats;

  @override
  Stream<List<Host>> watchHosts() => const Stream.empty();

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
