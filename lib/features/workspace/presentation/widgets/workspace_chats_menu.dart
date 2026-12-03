import 'dart:math' as math;

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/recent_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Кнопка «Недавние чаты» в шапке чата.
///
/// Показывает не историю и не все чаты, а набор, который пользователь открыл
/// в текущей сессии. Список раскрывается по нажатию: постоянная полоса над
/// лентой отнимала высоту и выглядела как вкладки, хотя вкладкой не была.
/// Один открытый чат кнопку не показывает: переключаться ещё не на что.
class WorkspaceChatsMenu extends StatefulWidget {
  const WorkspaceChatsMenu({super.key});

  /// Билдер для слота в шапке: виджет создаётся в кадре шапки, а не заранее
  /// на странице, если шапка так и не понадобится.
  static Widget create(BuildContext _) => const WorkspaceChatsMenu();

  @override
  State<WorkspaceChatsMenu> createState() => _WorkspaceChatsMenuState();
}

class _WorkspaceChatsMenuState extends State<WorkspaceChatsMenu> {
  final _controller = MenuController();

  @override
  Widget build(BuildContext context) => BlocBuilder<RecentChatsCubit, bool>(
    builder: (context, visible) {
      if (!visible) return const SizedBox.shrink();
      return BlocBuilder<WorkspaceChatsCubit, WorkspaceChatsState>(
        buildWhen: (previous, current) =>
            previous.openChatIds != current.openChatIds ||
            previous.openChatTitles != current.openChatTitles ||
            previous.activeChatId != current.activeChatId,
        builder: (context, state) {
          if (!state.hasMultipleChats) return const SizedBox.shrink();
          final l10n = AppLocalizations.of(context);
          final titles = context.select<ChatListCubit, Map<String, String>>(
            (cubit) => {
              for (final chat in cubit.state.chats)
                chat.id: chat.title.isEmpty ? l10n.chatsNew : chat.title,
            },
          );
          final theme = Theme.of(context);
          final scheme = theme.colorScheme;
          final media = MediaQuery.of(context);
          // MenuAnchor отступает от края оверлея на 8px с каждой стороны.
          // Ширина и высота ограничены ещё и безопасной областью: длинный
          // список прокручивается внутри меню, а не уходит под вырез или за
          // экран.
          final availableWidth =
              media.size.width - media.padding.horizontal - AppSpacing.sm * 2;
          final availableHeight =
              media.size.height - media.padding.vertical - AppSpacing.sm * 2;
          final menuWidth = math.min(280.0, math.max(0.0, availableWidth));
          final menuHeight = math.min(420.0, math.max(0.0, availableHeight));
          if (menuWidth == 0 || menuHeight == 0) {
            return const SizedBox.shrink();
          }
          final itemStyle = MenuItemButton.styleFrom(
            minimumSize: Size(menuWidth, 40),
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          );
          return MenuAnchor(
            controller: _controller,
            alignmentOffset: const Offset(0, AppSpacing.xs),
            crossAxisUnconstrained: false,
            style: MenuStyle(
              alignment: AlignmentDirectional.bottomEnd,
              padding: WidgetStateProperty.all(
                const EdgeInsets.symmetric(vertical: AppSpacing.xs),
              ),
              minimumSize: WidgetStateProperty.all(Size(menuWidth, 0)),
              maximumSize: WidgetStateProperty.all(Size(menuWidth, menuHeight)),
            ),
            menuChildren: [
              Padding(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.sm + AppSpacing.xs,
                  AppSpacing.xs,
                  AppSpacing.sm,
                  AppSpacing.xs,
                ),
                child: Text(
                  l10n.workspaceChatsTitle,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              for (final chatId in state.openChatIds)
                _RecentChatItem(
                  chatId: chatId,
                  title:
                      titles[chatId] ??
                      state.openChatTitles[chatId] ??
                      l10n.chatsNew,
                  active: state.activeChatId == chatId,
                  style: itemStyle,
                  onOpen: _openChat,
                  onClose: _closeChat,
                ),
              const Divider(height: AppSpacing.md),
              MenuItemButton(
                style: itemStyle,
                onPressed: _clearAll,
                leadingIcon: const Icon(Icons.clear_all, size: 18),
                child: Text(l10n.workspaceChatsClearAll),
              ),
            ],
            builder: (context, controller, child) => IconButton(
              tooltip: l10n.workspaceChatsTitle,
              icon: const Icon(Icons.workspaces_outline, size: 20),
              onPressed: () =>
                  controller.isOpen ? controller.close() : controller.open(),
            ),
          );
        },
      );
    },
  );

  /// Очищает список недавних и открывает стартовый экран.
  ///
  /// Сами чаты остаются в истории: «очистить» здесь значит убрать из набора
  /// недавних, а не удалить. Список закрывается до навигации, чтобы меню не
  /// осталось висеть поверх нового экрана.
  void _clearAll() {
    _controller.close();
    context.read<WorkspaceChatsCubit>().clearAll();
    openNewChat(context);
  }

  /// Переключает чат и закрывает список: дальше пользователь работает в ленте.
  void _openChat(String chatId) {
    _controller.close();
    openChat(context, chatId);
  }

  /// Закрывает чат и переводит экран на соседний, если закрыт активный.
  ///
  /// Кубит не знает про навигацию, поэтому маршрут меняет виджет. Иначе
  /// закрытый чат оставался бы на экране. Неактивный чат можно закрывать
  /// подряд, не раскрывая список заново.
  void _closeChat(String chatId) {
    final cubit = context.read<WorkspaceChatsCubit>();
    final wasActive = cubit.state.activeChatId == chatId;
    cubit.closeChat(chatId);
    if (!wasActive) return;
    _controller.close();
    final next = cubit.state.openChatIds;
    if (next.isEmpty) {
      openNewChat(context);
    } else {
      openChat(context, next.last);
    }
  }
}

/// Один пункт списка: название, переход и закрытие.
class _RecentChatItem extends StatelessWidget {
  const _RecentChatItem({
    required this.chatId,
    required this.title,
    required this.active,
    required this.style,
    required this.onOpen,
    required this.onClose,
  });

  final String chatId;
  final String title;
  final bool active;
  final ButtonStyle style;
  final ValueChanged<String> onOpen;
  final ValueChanged<String> onClose;

  void _open() => onOpen(chatId);

  void _close() => onClose(chatId);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return MenuItemButton(
      style: style,
      onPressed: _open,
      leadingIcon: Icon(
        active ? Icons.chat_bubble : Icons.chat_bubble_outline,
        size: 18,
        color: active ? scheme.primary : scheme.onSurfaceVariant,
      ),
      trailingIcon: IconButton(
        tooltip: l10n.commonClose,
        icon: const Icon(Icons.close, size: 16),
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        onPressed: _close,
      ),
      child: Text(
        title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontWeight: active ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    );
  }
}
