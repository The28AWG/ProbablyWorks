import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter/widgets.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Разделы оболочки. Порядок совпадает с вкладками [AutoTabsRouter].
enum WorkspaceTab { chats, inbox, agent, projects, hosts, settings }

/// Стек вкладки чатов. Вкладка создаётся при старте и живёт, пока открыта оболочка, поэтому стек есть всегда.
StackRouter? _chatsStack(TabsRouter tabs) =>
    tabs.stackRouterOfIndex(WorkspaceTab.chats.index);

/// Стек вкладки проектов: список и карточка проекта.
StackRouter? _projectsStack(TabsRouter tabs) =>
    tabs.stackRouterOfIndex(WorkspaceTab.projects.index);

/// Id чата, который открыт в стеке вкладки чатов. `null`, если открыт стартовый экран или другой раздел.
String? selectedChatIdOf(TabsRouter tabs) {
  final top = _chatsStack(tabs)?.topRoute;
  if (top == null || top.name != ChatRoute.name) return null;
  return top.params.getString('chatId');
}

/// Чат, который пользователь видит прямо сейчас: только на активной вкладке
/// чатов. Стек вкладки остаётся живым при переходе в настройки, но открытым
/// чатом для присутствия он уже не считается.
String? visibleChatIdOf(TabsRouter tabs) =>
    tabs.activeIndex == WorkspaceTab.chats.index
    ? selectedChatIdOf(tabs)
    : null;

/// Id проекта, открытого в стеке вкладки проектов. `null`, если открыт список или другой раздел.
String? selectedProjectIdOf(TabsRouter tabs) {
  final top = _projectsStack(tabs)?.topRoute;
  if (top == null || top.name != ProjectRoute.name) return null;
  return top.params.getString('projectId');
}

/// Переключает раздел. Вкладка чатов сохраняет открытый чат, как и остальные вкладки.
void showWorkspaceTab(BuildContext context, WorkspaceTab tab) =>
    AutoTabsRouter.of(context).setActiveIndex(tab.index);

/// Id открытого чата во вкладке чатов, даже если сейчас открыт другой раздел.
///
/// Null — открыт стартовый экран или оболочки нет (например, онбординг).
String? workspaceOpenChatId(BuildContext context) {
  if (ProfileScope.maybeOf(context) == null) return null;
  return selectedChatIdOf(AutoTabsRouter.of(context));
}

/// Заменяет открытый чат стартовым экраном, не переключая активный раздел.
///
/// Нужно массовой очистке истории: если удалён чат, который остался в стеке
/// вкладки, возвращаться на него нельзя.
void resetOpenChat(BuildContext context) {
  if (ProfileScope.maybeOf(context) == null) return;
  final stack = _chatsStack(AutoTabsRouter.of(context));
  if (stack == null || stack.topRoute.name == NewChatRoute.name) return;
  unawaited(stack.replace(const NewChatRoute()));
}

/// Открывает чат из списка или боковой панели. Стек вкладки чатов всегда содержит один экран: стартовый
/// экран или чат, поэтому новый выбор заменяет текущий, а не копится в истории.
void openChat(BuildContext context, String chatId, {String? messageId}) {
  final tabs = AutoTabsRouter.of(context)
    ..setActiveIndex(WorkspaceTab.chats.index);
  if (_replaceChat(tabs, chatId, messageId)) return;
  // Вкладка чатов могла ещё не построить стек. После кадра он появится.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    _replaceChat(tabs, chatId, messageId);
  });
}

bool _replaceChat(TabsRouter tabs, String chatId, String? messageId) {
  final stack = _chatsStack(tabs);
  if (stack == null) return false;
  final top = stack.topRoute;
  if (messageId == null &&
      top.name == ChatRoute.name &&
      top.params.getString('chatId') == chatId) {
    return true;
  }
  unawaited(stack.replace(ChatRoute(chatId: chatId, messageId: messageId)));
  return true;
}

/// Стартовый экран нового чата. Чат появится в списке после первой отправки и откроется на этом же месте.
///
/// Вкладку активируем до проверки стека: при первом переходе с другой вкладки
/// стек чатов может появиться только после кадра, и раньше кнопка «Новый чат»
/// молча ничего не делала.
void openNewChat(BuildContext context) {
  final tabs = AutoTabsRouter.of(context)
    ..setActiveIndex(WorkspaceTab.chats.index);
  if (_replaceNewChat(tabs)) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    _replaceNewChat(tabs);
  });
}

bool _replaceNewChat(TabsRouter tabs) {
  final stack = _chatsStack(tabs);
  if (stack == null) return false;
  if (stack.topRoute.name == NewChatRoute.name) return true;
  unawaited(stack.replace(const NewChatRoute()));
  return true;
}

/// Открывает карточку проекта из чата или списка. Стек вкладки проектов пересобирается:
/// список остаётся под карточкой, поэтому «назад» возвращает к проектам.
///
/// Вкладка проектов создаётся лениво: при первом переходе её стек появляется
/// только после кадра. Раньше в этом случае функция молча выходила, и команда
/// «Память проекта» ничего не делала.
void openProject(BuildContext context, String projectId) {
  final tabs = AutoTabsRouter.of(context)
    ..setActiveIndex(WorkspaceTab.projects.index);
  if (_replaceProject(tabs, projectId)) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    _replaceProject(tabs, projectId);
  });
}

/// Пересобирает стек вкладки проектов. Возвращает false, если вкладка ещё не
/// построена и стек появится позже.
bool _replaceProject(TabsRouter tabs, String projectId) {
  final stack = _projectsStack(tabs);
  if (stack == null) return false;
  final top = stack.topRoute;
  if (top.name == ProjectRoute.name &&
      top.params.getString('projectId') == projectId) {
    return true;
  }
  unawaited(
    stack.replaceAll([
      const ProjectsRoute(),
      ProjectRoute(projectId: projectId),
    ]),
  );
  return true;
}

/// Восстанавливает рабочую область, принятую с другого экрана.
///
/// Порядок важен: сначала выбирается активный чат в стеке чатов, затем
/// открывается активный раздел. Если сразу переключиться на проекты, замена
/// чата в невидимом стеке всё равно сработает, а пользователь увидит проект.
/// Открытые чаты в списке недавних уже лежат в `WorkspaceChatsCubit`: там их набор
/// переживёт переключение разделов.
void openWorkspace(BuildContext context, ClientWorkspace workspace) {
  final chatId = workspace.activeChatId;
  if (chatId != null && chatId.isNotEmpty) {
    openChat(context, chatId);
  }
  switch (workspace.activeArea ?? ClientWorkspaceArea.chats) {
    case ClientWorkspaceArea.chats:
      if (chatId == null || chatId.isEmpty) openNewChat(context);
    case ClientWorkspaceArea.inbox:
      showWorkspaceTab(context, WorkspaceTab.inbox);
    case ClientWorkspaceArea.agent:
      showWorkspaceTab(context, WorkspaceTab.agent);
    case ClientWorkspaceArea.projects:
      final projectId = workspace.activeProjectId;
      if (projectId != null && projectId.isNotEmpty) {
        openProject(context, projectId);
      } else {
        showWorkspaceTab(context, WorkspaceTab.projects);
      }
    case ClientWorkspaceArea.hosts:
      showWorkspaceTab(context, WorkspaceTab.hosts);
    case ClientWorkspaceArea.settings:
      showWorkspaceTab(context, WorkspaceTab.settings);
  }
}
