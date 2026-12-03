import 'dart:math' as math;

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

/// Кнопка боковых веток в шапке чата.
///
/// Видна только когда у чата уже есть ветки: список читается вместе с чатом.
/// Как и «Недавние чаты», раскрывается меню, а не диалог: переключение и
/// удаление не отрывают пользователя от ленты.
class SideChatsMenu extends StatefulWidget {
  const SideChatsMenu({
    required this.chats,
    required this.onOpen,
    required this.onDelete,
    super.key,
  });

  /// Ветки в порядке показа: свежие сверху.
  final List<Chat> chats;

  /// Открывает выбранную ветку.
  final ValueChanged<Chat> onOpen;

  /// Удаляет ветку после подтверждения во владельце экрана.
  final ValueChanged<Chat> onDelete;

  @override
  State<SideChatsMenu> createState() => _SideChatsMenuState();
}

class _SideChatsMenuState extends State<SideChatsMenu> {
  final _controller = MenuController();

  @override
  Widget build(BuildContext context) {
    if (widget.chats.isEmpty) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final media = MediaQuery.of(context);
    // MenuAnchor отступает от края оверлея на 8px с каждой стороны. Ширина и
    // высота ограничены ещё и безопасной областью: длинный список
    // прокручивается внутри меню, а не уходит под вырез или за экран.
    final availableWidth =
        media.size.width - media.padding.horizontal - AppSpacing.sm * 2;
    final availableHeight =
        media.size.height - media.padding.vertical - AppSpacing.sm * 2;
    final menuWidth = math.min(320.0, math.max(0.0, availableWidth));
    final menuHeight = math.min(420.0, math.max(0.0, availableHeight));
    if (menuWidth == 0 || menuHeight == 0) return const SizedBox.shrink();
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
            l10n.chatSideChats,
            style: theme.textTheme.labelMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
        for (final chat in widget.chats)
          _SideChatItem(
            chat: chat,
            style: itemStyle,
            onOpen: _open,
            onDelete: _delete,
          ),
      ],
      builder: (context, controller, child) => IconButton(
        tooltip: l10n.chatSideChats,
        icon: Badge.count(
          count: widget.chats.length,
          backgroundColor: scheme.primary,
          textColor: scheme.onPrimary,
          child: const Icon(Icons.alt_route, size: 20),
        ),
        onPressed: () =>
            controller.isOpen ? controller.close() : controller.open(),
      ),
    );
  }

  /// Переключает ветку и закрывает меню: дальше пользователь работает в ленте.
  void _open(Chat chat) {
    _controller.close();
    widget.onOpen(chat);
  }

  /// Закрывает меню перед подтверждением: диалог удаления не должен
  /// открываться поверх раскрытого списка.
  void _delete(Chat chat) {
    _controller.close();
    widget.onDelete(chat);
  }
}

/// Один пункт списка веток: переход и удаление.
class _SideChatItem extends StatelessWidget {
  const _SideChatItem({
    required this.chat,
    required this.style,
    required this.onOpen,
    required this.onDelete,
  });

  final Chat chat;
  final ButtonStyle style;
  final ValueChanged<Chat> onOpen;
  final ValueChanged<Chat> onDelete;

  void _open() => onOpen(chat);

  void _delete() => onDelete(chat);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return MenuItemButton(
      style: style,
      onPressed: _open,
      leadingIcon: Icon(
        Icons.alt_route,
        size: 18,
        color: scheme.onSurfaceVariant,
      ),
      trailingIcon: IconButton(
        tooltip: l10n.commonDelete,
        icon: const Icon(Icons.delete_outline, size: 18),
        visualDensity: VisualDensity.compact,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 28, height: 28),
        onPressed: _delete,
      ),
      child: Text(
        chat.title.isEmpty ? l10n.chatsNew : chat.title,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }
}
