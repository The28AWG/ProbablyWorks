import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/local_host_presentation.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/sidebar_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/sidebar_resize_handle.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_sidebar.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:probably_works/test_support/golden_fonts.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/domain/host.dart';

final _now = DateTime.now();

/// Сколько раз панель попросили свернуться, когда тест не передал свой обработчик.
var _collapseCount = 0;

/// Действия панели, когда тест не передал свой обработчик. Пустых обработчиков не держим: их ловит DCM.
var _newChatCount = 0;
final _openedChats = <String>[];
final _openedTabs = <WorkspaceTab>[];

Chat _chat(
  String id,
  String title, {
  DateTime? updatedAt,
  String hostId = 'local',
}) => Chat(
  id: id,
  hostId: hostId,
  title: title,
  createdAt: updatedAt ?? _now,
  updatedAt: updatedAt ?? _now,
);

ClientSessionView _presence(
  String id, {
  String? activeChatId,
  bool current = false,
  bool focused = false,
  DeviceCapabilities? capabilities,
}) => ClientSessionView(
  id: id,
  deviceId: id,
  clientApp: 'ProbablyWorks',
  clientVersion: '2.0.0',
  clientBuild: '1',
  clientPlatform: 'linux',
  activeChatId: activeChatId,
  createdAt: _now,
  lastSeenAt: _now,
  expiresAt: _now.add(const Duration(minutes: 1)),
  focused: focused,
  online: true,
  current: current,
  capabilities: capabilities,
);

class _FakeChats implements ChatRepository {
  _FakeChats(this._chats);

  final List<Chat> _chats;

  @override
  Stream<List<Chat>> watchChats() => Stream.value(_chats);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatRepository is not used in this test');
}

class _FakeApi implements AgentApi, ClientSessionApi, ClientHandoffApi {
  _FakeApi(
    this._chats,
    this._hosts, {
    this.sessions = const [],
    this.handoffSupported = false,
    this.workspaceHandoffSupported = false,
  });

  final List<Chat> _chats;
  final List<Host> _hosts;
  final List<ClientSessionView> sessions;

  /// Сервер умеет передачу чата.
  final bool handoffSupported;

  /// Сервер умеет перенос рабочей области.
  final bool workspaceHandoffSupported;

  /// Запросы, которые панель отправила из списка экранов.
  final requested =
      <({String chatId, String targetSessionId, bool workspace})>[];

  @override
  bool get supportsHandoff => handoffSupported;

  @override
  bool get supportsWorkspace => workspaceHandoffSupported;

  @override
  Stream<ClientHandoffEvent> get handoffEvents => const Stream.empty();

  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async =>
      const ClientHandoffSnapshot();

  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) async {
    requested.add((
      chatId: chatId,
      targetSessionId: targetSessionId,
      workspace: workspace,
    ));
    return ClientHandoffRequestView(
      id: 'h1',
      chatId: chatId,
      chatTitle: '',
      fromSessionId: 's1',
      fromDeviceName: 'Desktop',
      toSessionId: targetSessionId,
      mode: mode,
      createdAt: _now,
      expiresAt: _now.add(const Duration(minutes: 2)),
    );
  }

  @override
  // ignore: no-empty-block, тест проверяет только запрос
  Future<void> acceptHandoff(String handoffId) async {}

  @override
  // ignore: no-empty-block, тест проверяет только запрос
  Future<void> declineHandoff(String handoffId) async {}

  @override
  // ignore: no-empty-block, тест проверяет только запрос
  Future<void> cancelHandoff(String handoffId) async {}

  @override
  Stream<List<ClientSessionView>> get clientSessions => Stream.value(sessions);

  @override
  Future<List<ClientSessionView>> refreshClientSessions() async => sessions;

  @override
  bool get supportsCapabilitiesUpdate => false;

  @override
  // ignore: no-empty-block, тест не проверяет обновление манифеста
  Future<void> updateCapabilities(DeviceCapabilities capabilities) async {}

  @override
  // ignore: no-empty-block, тест не проверяет закрытие чужих сессий
  Future<void> closeClientSession(String id) async {}

  /// Сколько раз тест попросил обновить присутствие.
  var presenceUpdates = 0;

  @override
  void setPresence({
    bool? focused,
    String? activeChatId,
    bool clearActiveChat = false,
    ClientVisibility? visibility,
    bool? activeChatAtEnd,
    List<String>? openChatIds,
    ClientWorkspaceArea? activeArea,
    String? activeProjectId,
    bool clearActiveProject = false,
  }) {
    presenceUpdates++;
  }

  /// Сколько раз экран сообщил о взаимодействии.
  var interactions = 0;

  @override
  void noteInteraction([DateTime? at]) => interactions++;

  @override
  // ignore: no-empty-block, позиция ленты в этом тесте не проверяется
  void setVisibleSeq(int? seq) {}

  @override
  // ignore: no-empty-block, режим наблюдения в этом тесте не включается
  Future<void> stopFollowing() async {}

  @override
  bool get supportsControl => false;

  @override
  // ignore: no-empty-block, тест не проверяет ручной выбор устройства
  Future<void> takeControl(String deviceKey) async {}

  @override
  // ignore: no-empty-block, тест не проверяет ручной выбор устройства
  Future<void> releaseControl(String deviceKey) async {}

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream.empty();

  @override
  Stream<List<Chat>> watchChats() => Stream.value(_chats);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(_hosts);

  @override
  Stream<AgentEvent> get events => Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => Stream.empty();

  @override
  Stream<UserQuestion> get questions => Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}

/// Поднимает развёрнутую панель. [onCollapse] передаётся наружу для проверки, [selectedChatId] и [activeTab]
/// задают выделение так же, как это делают маршруты в приложении.
Future<ChatListCubit> _pumpSidebar(
  WidgetTester tester, {
  required List<Chat> chats,
  List<Host> hosts = const [],
  List<ClientSessionView> sessions = const [],
  ThemeData? theme,
  VoidCallback? onCollapse,
  String? selectedChatId,
  WorkspaceTab activeTab = WorkspaceTab.chats,
  void Function(WorkspaceTab tab)? onOpenTab,
  VoidCallback? onOpenInbox,
  int inboxCount = 0,
  int runningCount = 0,
  bool showResizeHandle = false,
  _FakeApi? api,
  bool handoff = false,
  bool workspaceHandoff = false,
}) async {
  final cubit = ChatListCubit(
    api ??
        _FakeApi(
          chats,
          hosts,
          sessions: sessions,
          handoffSupported: handoff,
          workspaceHandoffSupported: workspaceHandoff,
        ),
    ChatDraftStore(_FakeChats(chats)),
  );
  addTearDown(cubit.close);
  final sidebar = WorkspaceSidebar(
    activeTab: activeTab,
    selectedChatId: selectedChatId,
    onCollapse: onCollapse ?? () => _collapseCount++,
    onOpenChat: _openedChats.add,
    onNewChat: () => _newChatCount++,
    onOpenTab: onOpenTab ?? _openedTabs.add,
    onOpenInbox: onOpenInbox,
    inboxCount: inboxCount,
    runningCount: runningCount,
  );
  var resizeStarts = 0;
  final content = showResizeHandle
      ? BlocProvider<SidebarCubit>(
          create: (_) => SidebarCubit(MemoryClientSettings(), 240),
          child: Stack(
            children: [
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: 280,
                child: sidebar,
              ),
              Positioned(
                right: 0,
                top: 0,
                bottom: 0,
                child: SidebarResizeHandle(
                  enabled: true,
                  onDragStart: () => resizeStarts++,
                  onDragEnd: () => resizeStarts++,
                ),
              ),
            ],
          ),
        )
      : sidebar;
  await tester.pumpWidget(
    MaterialApp(
      theme: theme ?? AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SizedBox(
          width: showResizeHandle ? 288 : 280,
          height: 560,
          child: BlocProvider.value(value: cubit, child: content),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return cubit;
}

void main() {
  testWidgets('chats are grouped by day with sticky headers', (tester) async {
    await _pumpSidebar(
      tester,
      chats: [
        _chat('a', 'Today chat'),
        _chat(
          'b',
          'Yesterday chat',
          updatedAt: _now.subtract(const Duration(days: 1)),
        ),
        _chat(
          'c',
          'Old chat',
          updatedAt: _now.subtract(const Duration(days: 5)),
        ),
      ],
    );

    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Yesterday'), findsOneWidget);
    expect(find.text('Earlier'), findsOneWidget);
    expect(find.text('Today chat'), findsOneWidget);
    expect(find.text('Old chat'), findsOneWidget);
  });

  testWidgets('rows show the host under the title', (tester) async {
    final now = DateTime.now();
    await _pumpSidebar(
      tester,
      hosts: [
        Host(
          id: HostRepository.localHostId,
          name: 'Local',
          kind: HostKind.local,
          createdAt: now,
          updatedAt: now,
        ),
        Host(
          id: 'ssh1',
          name: 'build-box',
          kind: HostKind.ssh,
          createdAt: now,
          updatedAt: now,
        ),
      ],
      chats: [
        _chat('a', 'Remote chat', hostId: 'ssh1'),
        _chat('b', 'Local chat'),
      ],
    );

    expect(find.text('Remote chat'), findsOneWidget);
    expect(find.text('build-box'), findsOneWidget);
    expect(find.text('Local chat'), findsOneWidget);
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(localHostTitle(l10n)), findsOneWidget);
    expect(find.byIcon(localHostIcon()), findsOneWidget);
  });

  testWidgets('sidebar header shows the app name', (tester) async {
    await _pumpSidebar(
      tester,
      chats: const [],
      onCollapse: () => _collapseCount++,
    );

    expect(find.text('ProbablyWorks'), findsOneWidget);
  });

  testWidgets('empty list shows the empty state', (tester) async {
    await _pumpSidebar(tester, chats: const []);

    expect(find.text('No chats yet. Create one to start.'), findsOneWidget);
  });

  testWidgets('collapse button reports the tap', (tester) async {
    var collapsed = 0;
    await _pumpSidebar(
      tester,
      chats: [_chat('a', 'Alpha')],
      onCollapse: () => collapsed++,
    );

    await tester.tap(find.byTooltip('Collapse sidebar'));
    await tester.pump();

    expect(collapsed, 1);
  });

  testWidgets('collapsed rail reports the expand tap', (tester) async {
    var expanded = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: WorkspaceRail(
            activeTab: WorkspaceTab.chats,
            onExpand: () => expanded++,
            onNewChat: () => _newChatCount++,
            onOpenTab: _openedTabs.add,
          ),
        ),
      ),
    );

    await tester.tap(find.byTooltip('Open sidebar'));
    await tester.pump();

    expect(expanded, 1);
  });

  testWidgets('shows other screens and marks chats open on them', (
    tester,
  ) async {
    final cubit = await _pumpSidebar(
      tester,
      chats: [_chat('a', 'Alpha'), _chat('b', 'Beta')],
      sessions: [
        _presence('s1', current: true),
        _presence('s2', activeChatId: 'a', focused: true),
      ],
    );

    expect(cubit.state.sessions, hasLength(2));
    expect(cubit.state.otherOnlineSessions, hasLength(1));
    expect(find.text('Projects'), findsOneWidget);
    expect(find.text('1 other screen'), findsOneWidget);
    expect(
      find.byTooltip(
        'Open on other screens: ProbablyWorks 2.0.0 · linux · #s2',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('1 other screen'));
    await tester.pumpAndSettle();

    expect(find.text('Connected screens'), findsOneWidget);
    expect(find.text('ProbablyWorks · 2.0.0 · linux'), findsNWidgets(2));
    expect(find.textContaining('Viewing: Alpha'), findsOneWidget);
    expect(find.textContaining('This screen'), findsOneWidget);
  });

  testWidgets('moves the workspace from another section', (tester) async {
    final api = _FakeApi(
      [_chat('a', 'Alpha')],
      const [],
      sessions: [
        _presence('s1', current: true),
        _presence(
          's2',
          capabilities: const DeviceCapabilities(
            handoff: true,
            workspace: true,
          ),
        ),
      ],
      handoffSupported: true,
      workspaceHandoffSupported: true,
    );

    await _pumpSidebar(
      tester,
      chats: [_chat('a', 'Alpha')],
      selectedChatId: 'a',
      activeTab: WorkspaceTab.projects,
      api: api,
    );

    // Список экранов открыт на проекте, но чат из вкладки чатов всё равно
    // можно перенести вместе с активным разделом.
    await tester.tap(find.text('1 other screen'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open workspace here'));
    await tester.pumpAndSettle();

    expect(api.requested, hasLength(1));
    expect(api.requested.single.chatId, 'a');
    expect(api.requested.single.workspace, isTrue);
  });

  testWidgets('sidebar tabs report the tapped section', (tester) async {
    final opened = <WorkspaceTab>[];
    await _pumpSidebar(tester, chats: const [], onOpenTab: opened.add);

    await tester.tap(find.text('Settings'));
    await tester.pump();

    expect(opened, [WorkspaceTab.settings]);
  });

  testWidgets('agent row shows running turns and opens the section', (
    tester,
  ) async {
    final opened = <WorkspaceTab>[];
    await _pumpSidebar(
      tester,
      chats: const [],
      onOpenTab: opened.add,
      runningCount: 2,
    );

    expect(find.text('Agent'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    await tester.tap(find.text('Agent'));
    await tester.pump();

    expect(opened, [WorkspaceTab.agent]);
  });

  testWidgets('inbox row shows pending decisions and opens the section', (
    tester,
  ) async {
    var opened = 0;
    await _pumpSidebar(
      tester,
      chats: const [],
      onOpenInbox: () => opened++,
      inboxCount: 3,
    );

    expect(find.text('Inbox'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);

    await tester.tap(find.text('Inbox'));
    await tester.pump();

    expect(opened, 1);
  });

  group('golden', () {
    setUpAll(GoldenFonts.load);

    final now = DateTime.now();
    final goldenChats = [
      _chat('a', 'Refactor the auth flow'),
      _chat('b', 'Fix flaky timeline test', hostId: 'ssh1'),
      _chat(
        'c',
        'Plan the Q4 roadmap',
        updatedAt: now.subtract(const Duration(days: 1)),
      ),
      _chat(
        'd',
        'Release notes draft',
        updatedAt: now.subtract(const Duration(days: 5)),
        hostId: 'ssh1',
      ),
    ];
    final goldenHosts = [
      Host(
        id: 'ssh1',
        name: 'build-box',
        kind: HostKind.ssh,
        createdAt: now,
        updatedAt: now,
      ),
    ];

    for (final brightness in Brightness.values) {
      testWidgets('workspace sidebar ${brightness.name}', (tester) async {
        await tester.binding.setSurfaceSize(const Size(300, 580));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await _pumpSidebar(
          tester,
          chats: goldenChats,
          hosts: goldenHosts,
          selectedChatId: 'b',
          theme: brightness == Brightness.light
              ? AppTheme.light
              : AppTheme.dark,
        );
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/workspace_sidebar_${brightness.name}.png'),
        );
      });
    }
  });

  testWidgets('the resize handle does not cover the scrollbar', (tester) async {
    await _pumpSidebar(
      tester,
      chats: [
        for (var index = 0; index < 30; index++)
          _chat('c$index', 'Chat $index'),
      ],
      showResizeHandle: true,
    );

    final scrollable = tester.getRect(find.byType(Scrollable).first);
    final handle = tester.getRect(find.byType(SidebarResizeHandle));
    expect(scrollable.right, lessThanOrEqualTo(handle.left));
  });
}
