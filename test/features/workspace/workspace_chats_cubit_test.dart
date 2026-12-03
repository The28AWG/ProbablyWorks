import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

void main() {
  test('navigation fills the workspace without duplicates', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);

    cubit
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: 'c2',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.projects,
        activeProjectId: 'p1',
      );

    // Свежие сверху: возврат к первому чату поднимает его в начало.
    expect(cubit.state.openChatIds, ['c1', 'c2']);
    expect(cubit.state.activeChatId, 'c1');
    expect(cubit.state.activeArea, ClientWorkspaceArea.projects);
    expect(cubit.state.activeProjectId, 'p1');
  });

  test('navigation sorts chats by the last visit', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);

    cubit
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: 'c2',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      );
    expect(cubit.state.openChatIds, ['c2', 'c1']);

    cubit.observeNavigation(
      activeChatId: 'c1',
      activeArea: ClientWorkspaceArea.chats,
      activeProjectId: null,
    );
    expect(cubit.state.openChatIds, ['c1', 'c2']);
  });

  test('the thirteenth chat evicts the least recently visited', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit.rememberTitle('c0', 'Oldest');

    for (var index = 0; index <= WorkspaceChatsCubit.maxOpenChats; index++) {
      cubit.observeNavigation(
        activeChatId: 'c$index',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      );
    }

    expect(
      cubit.state.openChatIds,
      hasLength(WorkspaceChatsCubit.maxOpenChats),
    );
    expect(cubit.state.openChatIds.first, 'c12');
    expect(cubit.state.openChatIds, isNot(contains('c0')));
    expect(cubit.state.openChatTitles, isNot(contains('c0')));
  });

  test('remembers a title of a chat outside the main list', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..observeNavigation(
        activeChatId: 'side1',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..rememberTitle('side1', 'Side chat');

    expect(cubit.state.openChatTitles['side1'], 'Side chat');
    expect(cubit.state.workspace.chats.single.title, 'Side chat');
  });

  test('closing the active chat leaves the workspace without it', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: 'c2',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..closeChat('c2');

    expect(cubit.state.openChatIds, ['c1']);
    expect(cubit.state.activeChatId, isNull);
  });

  test('restoring an accepted workspace puts its active chat first', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);

    cubit.restore(
      const ClientWorkspace(
        chats: [
          ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
          ClientWorkspaceChat(id: 'c2', title: 'Review'),
          ClientWorkspaceChat(id: 'c3', title: 'Notes'),
        ],
        activeChatId: 'c2',
        activeArea: ClientWorkspaceArea.projects,
        activeProjectId: 'p1',
      ),
    );

    expect(cubit.state.openChatIds, ['c2', 'c1', 'c3']);
    // Подписи приходят вместе с handoff: полоса не ждёт загрузки списка чатов.
    expect(cubit.state.openChatTitles, {
      'c1': 'Fix the build',
      'c2': 'Review',
      'c3': 'Notes',
    });
    expect(cubit.state.activeChatId, 'c2');
    expect(cubit.state.activeArea, ClientWorkspaceArea.projects);
    expect(cubit.state.activeProjectId, 'p1');
    expect(cubit.state.hasMultipleChats, isTrue);
  });

  test('retaining known chats drops deleted ones and their titles', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..restore(
        const ClientWorkspace(
          chats: [
            ClientWorkspaceChat(id: 'c1', title: 'Fix the build'),
            ClientWorkspaceChat(id: 'c2', title: 'Review'),
          ],
          activeChatId: 'c2',
        ),
      )
      // Список уже показывал оба чата: исчезновение c2 — удаление.
      ..retainChats({'c1', 'c2'})
      ..retainChats({'c1'});

    expect(cubit.state.openChatIds, ['c1']);
    expect(cubit.state.openChatTitles, {'c1': 'Fix the build'});
    expect(cubit.state.activeChatId, isNull);
  });

  test('closing all chats keeps the active section and project', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: 'c2',
        activeArea: ClientWorkspaceArea.chats,
        activeProjectId: null,
      )
      ..rememberTitle('c2', 'Review')
      ..observeNavigation(
        activeChatId: null,
        activeArea: ClientWorkspaceArea.projects,
        activeProjectId: 'p1',
      )
      ..clearAll();

    expect(cubit.state.openChatIds, isEmpty);
    expect(cubit.state.openChatTitles, isEmpty);
    expect(cubit.state.activeChatId, isNull);
    expect(cubit.state.activeArea, ClientWorkspaceArea.projects);
    expect(cubit.state.activeProjectId, 'p1');
    expect(cubit.state.hasMultipleChats, isFalse);
  });

  test('an empty chat list does not wipe the restored workspace', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..restore(
        const ClientWorkspace(
          chats: [ClientWorkspaceChat(id: 'c1', title: 'Fix the build')],
          activeChatId: 'c1',
        ),
      )
      // Список ещё не загружен: удалять нечего.
      ..retainChats(const {});

    expect(cubit.state.openChatIds, ['c1']);
    expect(cubit.state.activeChatId, 'c1');
  });

  test('the workspace getter keeps the active section for presence', () {
    final cubit = WorkspaceChatsCubit();
    addTearDown(cubit.close);
    cubit
      ..observeNavigation(
        activeChatId: 'c1',
        activeArea: ClientWorkspaceArea.settings,
        activeProjectId: null,
      )
      ..observeNavigation(
        activeChatId: null,
        activeArea: ClientWorkspaceArea.settings,
        activeProjectId: null,
      );

    final workspace = cubit.state.workspace;

    expect(workspace.chats.map((chat) => chat.id), ['c1']);
    expect(workspace.activeChatId, isNull);
    expect(workspace.activeArea, ClientWorkspaceArea.settings);
  });
}
