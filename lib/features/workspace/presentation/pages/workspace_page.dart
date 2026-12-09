import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/notifications/unread_badge_sync.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/ui/undo_snack_bar_host.dart';
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/hosts/presentation/bloc/host_browser_cubit.dart';
import 'package:probably_works/features/palette/presentation/command_palette_host.dart';
import 'package:probably_works/features/projects/presentation/bloc/projects_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/recent_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/sidebar_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/widgets/presence_lifecycle.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_shell.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Рабочая область: оболочка с вкладками «Чаты», «Хосты», «Настройки». Вкладки — вложенные маршруты,
/// поэтому выбранный чат — это путь маршрута, а не отдельное состояние экрана.
/// Раскладка (боковая панель, полоса иконок, drawer или нижняя навигация) выбирается по ширине окна в [WorkspaceShell].
@RoutePage()
class WorkspacePage extends StatefulWidget {
  const WorkspacePage({
    @PathParam('profileId') required this.profileId,
    super.key,
  });

  final String profileId;

  @override
  State<WorkspacePage> createState() => _WorkspacePageState();
}

class _WorkspacePageState extends State<WorkspacePage> {
  DictationCubit? _dictation;

  @override
  void initState() {
    super.initState();
    _bindDrafts();
    _bindDictation();
  }

  @override
  void didUpdateWidget(covariant WorkspacePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profileId != widget.profileId) {
      _bindDrafts();
      _bindDictation();
    }
  }

  @override
  void dispose() {
    unawaited(_dictation?.close());
    super.dispose();
  }

  /// Диктовка принадлежит профилю: у разных агентов свои модели и микрофон.
  void _bindDictation() {
    unawaited(_dictation?.close());
    _dictation = null;
    if (!getIt.isRegistered<MicrophoneRecorder>() ||
        !getIt.isRegistered<MicrophoneMonitor>()) {
      return;
    }
    final service = getIt<ProfileService>();
    final profile = service.byId(widget.profileId) ?? AgentProfile.local();
    _dictation = DictationCubit(
      service.speechApiFor(profile),
      getIt<MicrophoneRecorder>(),
      getIt<MicrophoneMonitor>(),
      settings: getIt.isRegistered<ClientSettings>()
          ? getIt<ClientSettings>()
          : null,
    )..load();
  }

  /// Черновики принадлежат профилю. Привязка не должна жить в `build`:
  /// побочный эффект на каждом кадре — не место для смены хранилища.
  void _bindDrafts() {
    final service = getIt<ProfileService>();
    final profile = service.byId(widget.profileId) ?? AgentProfile.local();
    getIt<ChatDraftStore>().bind(service.chatApiFor(profile).chatStore);
  }

  @override
  Widget build(BuildContext context) {
    final service = getIt<ProfileService>();
    final profile = service.byId(widget.profileId) ?? AgentProfile.local();
    final agentApi = service.agentApiFor(profile);
    final chatApi = service.chatApiFor(profile);
    final scope = ProfileScope(
      profile: profile,
      agentApi: agentApi,
      chatApi: chatApi,
      dataApi: service.dataApiFor(profile),
      hostsApi: service.hostsApiFor(profile),
      projectsApi: service.projectsApiFor(profile),
      settingsApi: service.settingsApiFor(profile),
      mcpApi: service.mcpApiFor(profile),
      pluginApi: service.pluginApiFor(profile),
      securityAuditApi: service.securityAuditApiFor(profile),
      pushApi: service.pushApiFor(profile),
      speechApi: service.speechApiFor(profile),
      child: BackendStatusHost(
        api: agentApi,
        child: MultiBlocProvider(
          providers: [
            BlocProvider(
              create: (_) => ChatListCubit(
                agentApi,
                getIt<ChatDraftStore>(),
                initialHosts: profile.isLocal
                    ? getIt<StartupHosts>().value
                    : const [],
                chatApi: chatApi,
                settings: getIt<ClientSettings>(),
                outbox: ChatOutbox(getIt<ClientSettings>()),
                outboxProfile: profile.id,
              ),
            ),
            BlocProvider(
              create: (_) => ProjectsCubit(
                service.projectsApiFor(profile),
                initialStatus: agentApi.status,
                statusChanges: agentApi.statusChanges,
              ),
            ),
            BlocProvider(
              create: (_) => SidebarCubit(
                getIt<ClientSettings>(),
                getIt<SidebarStartupWidth>().value,
              ),
            ),
            BlocProvider(create: (_) => WorkspaceChatsCubit()),
            BlocProvider(
              create: (_) => RecentChatsCubit(getIt<ClientSettings>())..load(),
            ),
            BlocProvider(
              create: (_) => HostBrowserCubit(getIt<ClientSettings>())..load(),
            ),
          ],
          child: BlocListener<ChatListCubit, ChatListState>(
            // Удалённый чат не должен оставаться фантомным пунктом списка. Пустой
            // список — ещё не загруженный: область в этот момент не чистим.
            listenWhen: (previous, current) => !_sameChatIds(
              [for (final chat in previous.chats) chat.id],
              [for (final chat in current.chats) chat.id],
            ),
            listener: (context, state) => context
                .read<WorkspaceChatsCubit>()
                .retainChats({for (final chat in state.chats) chat.id}),
            child: UnreadBadgeSync(
              child: AutoTabsRouter(
                routes: workspaceTabRoutes(agentApi.status),
                builder: (context, child) => PresenceLifecycle(
                  tabs: AutoTabsRouter.of(context),
                  sessionApi: _sessionApi(agentApi),
                  workspaceChats: context.read<WorkspaceChatsCubit>(),
                  child: UndoSnackBarHost(
                    api: agentApi,
                    child: CommandPaletteHost(
                      child: WorkspaceShell(child: child),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final dictation = _dictation;
    if (dictation == null) return scope;
    return DictationScope(cubit: dictation, child: scope);
  }
}

/// Вкладки оболочки в порядке [WorkspaceTab].
///
/// Список вынесен из `build`, чтобы порядок маршрутов и индексы
/// [WorkspaceTab] проверялись тестом: расхождение открывает не тот раздел и
/// выходит за границы списка.
List<PageRouteInfo> workspaceTabRoutes(AgentStatus status) => [
  const ChatsTabRoute(),
  const InboxRoute(),
  const AgentRoute(),
  const ProjectsTabRoute(),
  const HostsRoute(),
  SettingsRoute(
    initialGroup: status == AgentStatus.offline ? 'agents' : 'account',
  ),
];

ClientSessionApi? _sessionApi(AgentApi api) {
  final Object value = api;
  return value is ClientSessionApi ? value : null;
}

/// Сравнивает состав списка чатов по id: обновления заголовков и статусов
/// не должны запускать очистку рабочей области.
bool _sameChatIds(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    if (a[index] != b[index]) return false;
  }
  return true;
}
