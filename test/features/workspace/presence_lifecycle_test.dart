import 'package:auto_route/auto_route.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/presence_lifecycle.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Один вызов `setPresence`: так тест видит, что именно ушло на сервер.
typedef _PresenceCall = ({
  bool? focused,
  String? activeChatId,
  bool clearActiveChat,
  ClientVisibility? visibility,
  bool? activeChatAtEnd,
  List<String>? openChatIds,
  ClientWorkspaceArea? activeArea,
  String? activeProjectId,
  bool clearActiveProject,
});

/// Поддельный API присутствия: запоминает вызовы и ничего не отправляет.
final class _RecordingSessionApi implements ClientSessionApi {
  final calls = <_PresenceCall>[];
  var interactions = 0;

  _PresenceCall get last => calls.last;

  @override
  Stream<List<ClientSessionView>> get clientSessions => const Stream.empty();

  @override
  Future<List<ClientSessionView>> refreshClientSessions() async => const [];

  @override
  bool get supportsCapabilitiesUpdate => false;

  @override
  // ignore: no-empty-block, тест не проверяет обновление манифеста
  Future<void> updateCapabilities(DeviceCapabilities capabilities) async {}

  @override
  // ignore: no-empty-block, тест не проверяет закрытие чужих сессий
  Future<void> closeClientSession(String id) async {}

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
    calls.add((
      focused: focused,
      activeChatId: activeChatId,
      clearActiveChat: clearActiveChat,
      visibility: visibility,
      activeChatAtEnd: activeChatAtEnd,
      openChatIds: openChatIds,
      activeArea: activeArea,
      activeProjectId: activeProjectId,
      clearActiveProject: clearActiveProject,
    ));
  }

  @override
  void noteInteraction([DateTime? at]) => interactions++;

  @override
  // ignore: no-empty-block, тест присутствия не проверяет позицию ленты
  void setVisibleSeq(int? seq) {}

  @override
  // ignore: no-empty-block, тест присутствия не включает режим наблюдения
  Future<void> stopFollowing() async {}

  @override
  bool get supportsControl => false;

  @override
  // ignore: no-empty-block, тест не проверяет ручной выбор устройства
  Future<void> takeControl(String deviceKey) async {}

  @override
  // ignore: no-empty-block, тест не проверяет ручной выбор устройства
  Future<void> releaseControl(String deviceKey) async {}
}

/// Маршрут стека: тесту важны только имя и параметры.
final class _Route implements RouteData<dynamic> {
  _Route(this.name, [Map<String, dynamic> params = const {}])
    : params = Parameters(params);

  @override
  final String name;

  @override
  final Parameters params;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('RouteData.${invocation.memberName}');
}

/// Стек вкладки чатов: верхний маршрут меняется так же, как при навигации.
final class _FakeStack implements StackRouter {
  final _changes = ChangeNotifier();
  RouteData _top = _Route('NewChatRoute');

  @override
  RouteData get topRoute => _top;

  /// Открывает чат или стартовый экран и уведомляет подписчиков.
  void open(String name, {String? chatId}) {
    _top = _Route(name, chatId == null ? const {} : {'chatId': chatId});
    notify();
  }

  /// Уведомляет без смены маршрута: проверка защиты от лишних heartbeat.
  void notify() => _changes.notifyListeners();

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _changes.removeListener(listener);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('StackRouter.${invocation.memberName}');
}

/// Вкладки рабочей области: тесту нужны активный раздел и стек чатов.
final class _FakeTabs implements TabsRouter {
  _FakeTabs(this.chatsStack);

  final _FakeStack chatsStack;
  final _changes = ChangeNotifier();

  var _activeIndex = 0;

  @override
  int get activeIndex => _activeIndex;

  @override
  StackRouter? stackRouterOfIndex(int index) =>
      index == WorkspaceTab.chats.index ? chatsStack : null;

  /// Переключает раздел так же, как `setActiveIndex` в приложении.
  void select(WorkspaceTab tab) {
    _activeIndex = tab.index;
    _changes.notifyListeners();
  }

  @override
  void addListener(VoidCallback listener) => _changes.addListener(listener);

  @override
  void removeListener(VoidCallback listener) =>
      _changes.removeListener(listener);

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('TabsRouter.${invocation.memberName}');
}

void main() {
  test('the chats tab reports the open chat', () {
    final tabs = _FakeTabs(_FakeStack());

    expect(visibleChatIdOf(tabs), isNull);
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    expect(visibleChatIdOf(tabs), 'c1');
  });

  test('only the top chat route is selected', () {
    final tabs = _FakeTabs(_FakeStack());
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    expect(selectedChatIdOf(tabs), 'c1');

    // Дубль открыт поверх исходного чата: удаление исходного не должно
    // закрывать видимый дубль.
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c2');
    expect(selectedChatIdOf(tabs), 'c2');
  });

  test('another tab hides the still alive chat stack', () {
    final tabs = _FakeTabs(_FakeStack());
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');

    // Настройки оставляют стек чатов живым, но пользователь смотрит не на чат.
    tabs.select(WorkspaceTab.settings);
    expect(visibleChatIdOf(tabs), isNull);

    tabs.select(WorkspaceTab.chats);
    expect(visibleChatIdOf(tabs), 'c1');
  });

  testWidgets('publishes the visible chat and clears presence on dispose', (
    tester,
  ) async {
    final tabs = _FakeTabs(_FakeStack());
    final api = _RecordingSessionApi();

    await tester.pumpWidget(
      PresenceLifecycle(tabs: tabs, sessionApi: api, child: const SizedBox()),
    );
    await tester.pump();

    // Стартовый экран: открытого чата нет.
    expect(api.last.activeChatId, isNull);
    expect(api.last.clearActiveChat, isTrue);

    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    await tester.pump();
    expect(api.last.activeChatId, 'c1');
    expect(api.last.clearActiveChat, isFalse);

    // Повторное уведомление без смены маршрута не шлёт ещё один heartbeat.
    final afterOpen = api.calls.length;
    tabs.chatsStack.notify();
    await tester.pump();
    expect(api.calls, hasLength(afterOpen));

    // Уход на другую вкладку снимает активный чат.
    tabs.select(WorkspaceTab.projects);
    await tester.pump();
    expect(api.last.activeChatId, isNull);
    expect(api.last.clearActiveChat, isTrue);

    // Возврат на вкладку чатов восстанавливает присутствие.
    tabs.select(WorkspaceTab.chats);
    await tester.pump();
    expect(api.last.activeChatId, 'c1');

    // Смена профиля уничтожает экран, но не клиентскую сессию: присутствие
    // нужно снять, иначе сервер считал бы чат открытым до конца сессии.
    await tester.pumpWidget(const SizedBox());
    expect(api.last.activeChatId, isNull);
    expect(api.last.clearActiveChat, isTrue);
    expect(api.last.focused, isFalse);
  });

  testWidgets('publishes open chats and the active section', (tester) async {
    final tabs = _FakeTabs(_FakeStack());
    final api = _RecordingSessionApi();
    final chats = WorkspaceChatsCubit();
    addTearDown(chats.close);

    await tester.pumpWidget(
      PresenceLifecycle(
        tabs: tabs,
        sessionApi: api,
        workspaceChats: chats,
        child: const SizedBox(),
      ),
    );
    await tester.pump();

    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    await tester.pump();
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c2');
    await tester.pump();
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    await tester.pump();

    // Набор открытых чатов не теряет ранее открытые: handoff перенесёт оба,
    // а не только активный.
    expect(api.last.openChatIds, ['c1', 'c2']);
    expect(api.last.activeChatId, 'c1');
    expect(api.last.activeArea, ClientWorkspaceArea.chats);

    tabs.select(WorkspaceTab.agent);
    await tester.pump();
    expect(api.last.activeChatId, isNull);
    expect(api.last.activeArea, ClientWorkspaceArea.agent);

    tabs.select(WorkspaceTab.projects);
    await tester.pump();
    expect(api.last.activeChatId, isNull);
    expect(api.last.activeArea, ClientWorkspaceArea.projects);
    expect(api.last.openChatIds, ['c1', 'c2']);

    // Закрытие вкладки в полосе не меняет маршрут, но другой экран должен
    // увидеть новый набор для handoff.
    chats.closeChat('c1');
    await tester.pump();
    expect(api.last.openChatIds, ['c2']);
  });

  testWidgets('a navigation change sends presence once', (tester) async {
    final tabs = _FakeTabs(_FakeStack());
    final api = _RecordingSessionApi();
    final chats = WorkspaceChatsCubit();
    addTearDown(chats.close);

    await tester.pumpWidget(
      PresenceLifecycle(
        tabs: tabs,
        sessionApi: api,
        workspaceChats: chats,
        child: const SizedBox(),
      ),
    );
    await tester.pump();
    await tester.pump();
    api.calls.clear();

    // Кубит обновляется из той же публикации: его событие не должно вызвать
    // второй heartbeat с тем же состоянием.
    tabs.chatsStack.open(ChatRoute.name, chatId: 'c1');
    await tester.pump();

    expect(api.calls, hasLength(1));
  });
}
