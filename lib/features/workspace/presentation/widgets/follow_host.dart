import 'package:auto_route/auto_route.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Переключает следящий экран вслед за источником.
///
/// Режим follow включается подтверждённым `mirror`-handoff: целевой экран
/// открывает тот же чат, но остаётся наблюдателем. Presence источника содержит
/// `activeChatId`, а здесь меняется маршрут, когда пользователь на источнике
/// переходит в другой чат. Позицию ленты двигает `ChatTimeline` по
/// `lastVisibleSeq`; этот виджет отвечает только за маршрут.
///
/// Виджет не рисует интерфейс: баннер наблюдения живёт в шапке чата, потому что
/// он относится к открытому чату, а не ко всей оболочке.
class FollowHost extends StatelessWidget {
  const FollowHost({super.key});

  @override
  Widget build(
    BuildContext context,
  ) => BlocListener<ChatListCubit, ChatListState>(
    // Слушаем только присутствие: список чатов меняется по другим причинам и
    // не должен переключать маршрут.
    listenWhen: (previous, current) => previous.sessions != current.sessions,
    listener: _follow,
    child: const SizedBox.shrink(),
  );

  /// Открывает чат источника, если он отличается от текущего.
  void _follow(BuildContext context, ChatListState state) {
    final target = followTargetOf(state.sessions);
    if (target == null) return;
    final tabs = AutoTabsRouter.of(context);
    if (selectedChatIdOf(tabs) == target) return;
    // `openChat` переключает вкладку чатов и заменяет верхний маршрут. Он же
    // безопасен, если стек вкладки ещё не построен: переход повторится после
    // кадра.
    openChat(context, target);
  }
}

/// Чат, за которым должен следовать текущий экран.
///
/// `null` — экран не в режиме follow, источник исчез из снимка или пользователь
/// на источнике не открыл чат. Возвращается только непустой id: вкладки
/// настроек и проектов не должны закрывать наблюдаемый чат.
String? followTargetOf(List<ClientSessionView> sessions) {
  String? sourceId;
  for (final session in sessions) {
    if (session.current) {
      sourceId = session.followSession;
      break;
    }
  }
  if (sourceId == null) return null;
  for (final session in sessions) {
    if (session.id == sourceId) {
      final chatId = session.activeChatId;
      return chatId == null || chatId.isEmpty ? null : chatId;
    }
  }
  return null;
}
