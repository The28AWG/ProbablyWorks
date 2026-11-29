import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Полоса открытых чатов рабочей области.
///
/// Показывает не историю и не все чаты, а набор, который пользователь держит
/// открытым. Полоса нужна после handoff рабочей области: на новом устройстве
/// сразу видно, какие чаты перенеслись, и можно переключиться, не возвращаясь
/// в список. Один открытый чат полосу не показывает: он уже на экране.
class WorkspaceChatsBar extends StatelessWidget {
  const WorkspaceChatsBar({super.key});

  @override
  Widget build(BuildContext context) =>
      BlocBuilder<WorkspaceChatsCubit, WorkspaceChatsState>(
        buildWhen: (previous, current) =>
            previous.openChatIds != current.openChatIds ||
            previous.openChatTitles != current.openChatTitles ||
            previous.activeChatId != current.activeChatId,
        builder: (context, state) {
          if (!state.hasMultipleChats) return const SizedBox.shrink();
          final titles = context.select<ChatListCubit, Map<String, String>>(
            (cubit) => {
              for (final chat in cubit.state.chats)
                chat.id: chat.title.isEmpty
                    ? AppLocalizations.of(context).chatsNew
                    : chat.title,
            },
          );
          final l10n = AppLocalizations.of(context);
          final theme = Theme.of(context);
          final cubit = context.read<WorkspaceChatsCubit>();
          return DecoratedBox(
            decoration: BoxDecoration(
              color: theme.colorScheme.surfaceContainerLow,
              border: Border(bottom: BorderSide(color: theme.dividerColor)),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.xs,
              ),
              child: Row(
                children: [
                  Tooltip(
                    message: l10n.workspaceChatsTitle,
                    child: Icon(
                      Icons.workspaces_outline,
                      size: 16,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: SizedBox(
                      height: 32,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: state.openChatIds.length,
                        separatorBuilder: (_, _) =>
                            const SizedBox(width: AppSpacing.xs),
                        itemBuilder: (context, index) {
                          final chatId = state.openChatIds[index];
                          return _WorkspaceChatChip(
                            title:
                                state.openChatTitles[chatId] ??
                                titles[chatId] ??
                                l10n.chatsNew,
                            active: state.activeChatId == chatId,
                            onOpen: () => openChat(context, chatId),
                            onClose: () => _close(context, cubit, chatId),
                          );
                        },
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );

  /// Закрывает чат и переводит экран на соседний, если закрыт активный.
  ///
  /// Кубит не знает про навигацию, поэтому маршрут меняет виджет. Иначе
  /// закрытая вкладка оставалась бы на экране, а полоса — без неё.
  void _close(BuildContext context, WorkspaceChatsCubit cubit, String chatId) {
    final wasActive = cubit.state.activeChatId == chatId;
    cubit.closeChat(chatId);
    if (!wasActive) return;
    final next = cubit.state.openChatIds;
    if (next.isEmpty) {
      openNewChat(context);
    } else {
      openChat(context, next.last);
    }
  }
}

/// Одна вкладка рабочей области: название, переход и закрытие.
class _WorkspaceChatChip extends StatelessWidget {
  const _WorkspaceChatChip({
    required this.title,
    required this.active,
    required this.onOpen,
    required this.onClose,
  });

  final String title;
  final bool active;
  final VoidCallback onOpen;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final foreground = active ? scheme.onSecondaryContainer : scheme.onSurface;
    return ClipRRect(
      borderRadius: AppRadius.smAll,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: active
              ? scheme.secondaryContainer
              : scheme.surfaceContainerHighest,
          borderRadius: AppRadius.smAll,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: onOpen,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.sm,
                  AppSpacing.xs,
                  AppSpacing.xs,
                  AppSpacing.xs,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: foreground,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
            ),
            InkWell(
              onTap: onClose,
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(
                  AppSpacing.xs,
                  AppSpacing.xs,
                  AppSpacing.sm,
                  AppSpacing.xs,
                ),
                child: Icon(
                  Icons.close,
                  size: 14,
                  color: active
                      ? scheme.onSecondaryContainer
                      : scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
