import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/chats/presentation/fork_tasks_prompt.dart';
import 'package:probably_works/features/workspace/presentation/widgets/client_presence.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/short_time.dart';

/// Высота липкого заголовка группы: отступ сверху отделяет группы, текст стоит у низа.
const _groupHeaderExtent = AppSpacing.xxl + AppSpacing.sm;

/// Общий левый край списка: текст заголовков и названий совпадает с подписями навигации.
const _listInset = AppSpacing.sm + AppSpacing.md;

/// Список чатов по группам «сегодня / вчера / раньше» с контекстным меню.
/// Создание чата и навигация живут в оболочке (боковая панель, компактный экран).
class ChatListPanel extends StatelessWidget {
  const ChatListPanel({
    required this.onOpen,
    this.selectedId,
    this.onDeleted,
    this.background,
    super.key,
  });

  final void Function(String chatId) onOpen;

  /// Открытый сейчас чат: его строка выделена. Выбор приходит из маршрута, не из состояния списка.
  final String? selectedId;

  /// Чат удалён. Владелец экрана уходит с него, если он был открыт.
  final void Function(String chatId)? onDeleted;

  /// Фон липких заголовков: совпадает с фоном панели, на которой стоит список.
  final Color? background;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final headerBackground = background ?? scheme.surface;
    return BackendStatusBuilder(
      builder: (context, status) {
        if (status == AgentStatus.offline) {
          return const BackendOfflineView(compact: true);
        }
        return BlocBuilder<ChatListCubit, ChatListState>(
          buildWhen: (previous, current) =>
              previous.chats != current.chats ||
              previous.hosts != current.hosts ||
              previous.sessions != current.sessions ||
              previous.attention != current.attention ||
              previous.snoozeSupported != current.snoozeSupported ||
              previous.runningIds != current.runningIds ||
              previous.waitingIds != current.waitingIds,
          builder: (context, state) {
            if (state.chats.isEmpty) {
              return AppEmptyState(
                icon: Icons.forum_outlined,
                title: l10n.chatsEmpty,
              );
            }
            final now = DateTime.now();
            final hosts = {for (final host in state.hosts) host.id: host};
            final groups = {
              for (final bucket in DayBucket.values) bucket: <Chat>[],
            };
            for (final chat in state.chats) {
              groups[dayBucket(chat.updatedAt, now: now)]!.add(chat);
            }
            return CustomScrollView(
              slivers: [
                for (final bucket in DayBucket.values)
                  if (groups[bucket]!.isNotEmpty)
                    SliverMainAxisGroup(
                      slivers: [
                        SliverPersistentHeader(
                          pinned: true,
                          delegate: _GroupHeaderDelegate(
                            title: switch (bucket) {
                              DayBucket.today => l10n.chatsGroupToday,
                              DayBucket.yesterday => l10n.chatsGroupYesterday,
                              DayBucket.earlier => l10n.chatsGroupEarlier,
                            },
                            background: headerBackground,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                        SliverList.builder(
                          itemCount: groups[bucket]!.length,
                          itemBuilder: (context, index) {
                            final chat = groups[bucket]![index];
                            return _ChatTile(
                              chat: chat,
                              host: hosts[chat.hostId],
                              viewers: state.viewersOf(chat.id),
                              selected: chat.id == selectedId,
                              running: state.runningIds.contains(chat.id),
                              waiting: state.waitingIds.contains(chat.id),
                              snoozedUntil: state.attention
                                  .snoozeOf(chat.id)
                                  ?.until,
                              onTap: () => onOpen(chat.id),
                              onMenu: (position) => _showChatMenu(
                                context,
                                chat,
                                position,
                                onOpen: onOpen,
                                onDeleted: onDeleted,
                                snoozed:
                                    state.attention.snoozeOf(chat.id) != null,
                                snoozeSupported: state.snoozeSupported,
                              ),
                            );
                          },
                        ),
                      ],
                    ),
                SliverToBoxAdapter(child: SizedBox(height: AppSpacing.lg)),
              ],
            );
          },
        );
      },
    );
  }
}

Future<void> _showChatMenu(
  BuildContext context,
  Chat chat,
  Offset position, {
  required void Function(String chatId) onOpen,
  void Function(String chatId)? onDeleted,
  required bool snoozed,
  required bool snoozeSupported,
}) async {
  final l10n = AppLocalizations.of(context);
  final scheme = Theme.of(context).colorScheme;
  final action = await showMenu<_ChatAction>(
    context: context,
    position: RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx,
      position.dy,
    ),
    items: [
      if (snoozeSupported)
        PopupMenuItem(
          value: snoozed ? _ChatAction.unsnooze : _ChatAction.snooze,
          child: Row(
            children: [
              Icon(
                snoozed
                    ? Icons.notifications_active_outlined
                    : Icons.snooze_outlined,
                size: 18,
              ),
              const SizedBox(width: AppSpacing.sm),
              Text(
                snoozed ? l10n.chatSnoozeClear : l10n.inboxSnooze,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      if (chat.hasUnread)
        PopupMenuItem(
          value: _ChatAction.markRead,
          child: Row(
            children: [
              const Icon(Icons.mark_email_read_outlined, size: 18),
              const SizedBox(width: AppSpacing.sm),
              Text(
                l10n.chatMarkRead,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
        ),
      PopupMenuItem(
        value: _ChatAction.rename,
        child: Row(
          children: [
            const Icon(Icons.edit_outlined, size: 18),
            const SizedBox(width: AppSpacing.sm),
            Text(
              l10n.commonRename,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
      PopupMenuItem(
        value: _ChatAction.fork,
        child: Row(
          children: [
            const Icon(Icons.copy_all_outlined, size: 18),
            const SizedBox(width: AppSpacing.sm),
            Text(l10n.chatsFork, maxLines: 1, overflow: TextOverflow.ellipsis),
          ],
        ),
      ),
      PopupMenuItem(
        value: _ChatAction.delete,
        child: Row(
          children: [
            Icon(Icons.delete_outline, size: 18, color: scheme.error),
            const SizedBox(width: AppSpacing.sm),
            Text(
              l10n.commonDelete,
              style: TextStyle(color: scheme.error),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    ],
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case _ChatAction.snooze:
      // Второй шаг с теми же сроками, что и в карточке входящих: Material не
      // поддерживает подменю, а срок должен выбираться одинаково.
      final until = await showChatSnoozeMenuAt(context, position);
      if (until != null && context.mounted) {
        await context.read<ChatListCubit>().snoozeAttention(chat.id, until);
      }
    case _ChatAction.unsnooze:
      await context.read<ChatListCubit>().unsnoozeAttention(chat.id);
    case _ChatAction.markRead:
      await context.read<ChatListCubit>().markRead(chat);
    case _ChatAction.rename:
      await _renameChat(context, chat);
    case _ChatAction.fork:
      await _forkChat(context, chat, onOpen: onOpen);
    case _ChatAction.delete:
      await _deleteChat(context, chat, onDeleted: onDeleted);
  }
}

Future<void> _renameChat(BuildContext context, Chat chat) async {
  final l10n = AppLocalizations.of(context);
  final title = await ConfirmDialog.prompt(
    context,
    title: l10n.commonRename,
    cancelLabel: l10n.commonCancel,
    confirmLabel: l10n.commonRename,
    initialText: chat.title,
  );
  if (title != null && context.mounted) {
    await context.read<ChatListCubit>().rename(chat.id, title);
  }
}

/// Дублирование чата. Если в нём есть несработавшие задачи, сначала
/// спрашиваем, перенести их или отбросить: перенос спасает напоминание после
/// удаления исходного чата, отказ гарантирует, что оно не сработает дважды.
/// Выполненные задачи копируются всегда и вопроса не требуют.
Future<void> _forkChat(
  BuildContext context,
  Chat chat, {
  void Function(String chatId)? onOpen,
}) async {
  final l10n = AppLocalizations.of(context);
  final cubit = context.read<ChatListCubit>();
  final pending = await cubit.pendingScheduledTasks(chat.id);
  if (!context.mounted) return;
  var copyPendingTasks = false;
  if (pending == null) {
    // Проверить не удалось: переносим молча, чтобы не потерять напоминания,
    // о которых пользователя даже не спросили. Дубль заметен, потеря — нет.
    copyPendingTasks = true;
  } else if (pending > 0) {
    final choice = await askForkTasksChoice(context, pending);
    // Отмена — форк не начинаем: пользователь ещё не решил.
    if (choice == null) return;
    copyPendingTasks = choice;
  }
  final sourceTitle = chat.title.isEmpty ? l10n.chatsNew : chat.title;
  final forked = await cubit.fork(
    chat.id,
    title: l10n.chatForkTitle(sourceTitle),
    copyPendingTasks: copyPendingTasks,
  );
  if (forked != null && onOpen != null && context.mounted) onOpen(forked.id);
}

/// Удаление чата. Если в нём есть несработавшие задачи, говорим об этом прямо:
/// задачи уходят вместе с чатом, если не отменить действие в коротком окне.
Future<void> _deleteChat(
  BuildContext context,
  Chat chat, {
  void Function(String chatId)? onDeleted,
}) async {
  final l10n = AppLocalizations.of(context);
  final cubit = context.read<ChatListCubit>();
  final pending = await cubit.pendingScheduledTasks(chat.id);
  if (!context.mounted) return;
  // Не удалось посчитать — показываем обычный текст: обещать число, которого
  // не знаем, нельзя.
  final hasTasks = pending != null && pending > 0;
  final ok = await ConfirmDialog.confirm(
    context,
    title: l10n.commonDelete,
    message: hasTasks
        ? l10n.chatsDeleteTasksConfirm(pending)
        : l10n.chatsDeleteConfirm,
    cancelLabel: l10n.commonCancel,
    confirmLabel: l10n.commonDelete,
    destructive: true,
  );
  if (ok && context.mounted) {
    await cubit.delete(chat.id);
    onDeleted?.call(chat.id);
  }
}

enum _ChatAction { snooze, unsnooze, markRead, rename, fork, delete }

/// Заголовок группы, который остаётся у верхнего края списка при прокрутке.
class _GroupHeaderDelegate extends SliverPersistentHeaderDelegate {
  const _GroupHeaderDelegate({
    required this.title,
    required this.background,
    required this.color,
  });

  final String title;
  final Color background;
  final Color color;

  @override
  double get minExtent => _groupHeaderExtent;

  @override
  double get maxExtent => _groupHeaderExtent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => ColoredBox(
    color: background,
    child: Align(
      alignment: AlignmentDirectional.bottomStart,
      child: Padding(
        padding: const EdgeInsets.only(left: _listInset, bottom: AppSpacing.xs),
        child: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.labelMedium
              ?.copyWith(color: color),
        ),
      ),
    ),
  );

  @override
  bool shouldRebuild(covariant _GroupHeaderDelegate oldDelegate) =>
      title != oldDelegate.title ||
      background != oldDelegate.background ||
      color != oldDelegate.color;
}

/// Строка чата: одна строка названия. Справа — статус активного чата, а при наведении или фокусе
/// вместо него кнопка меню.
class _ChatTile extends StatefulWidget {
  const _ChatTile({
    required this.chat,
    required this.host,
    required this.viewers,
    required this.selected,
    required this.running,
    required this.waiting,
    required this.onTap,
    required this.onMenu,
    this.snoozedUntil,
  });

  final Chat chat;
  final Host? host;

  /// Другие экраны, на которых открыт этот чат. Пусто — показываем строку
  /// только с хостом, как раньше.
  final List<ClientSessionView> viewers;
  final bool selected;
  final bool running;
  final bool waiting;

  /// Срок «напомнить позже». Null — чат не отложен. Значок в строке
  /// объясняет, почему чат не появляется во входящих и молчит.
  final DateTime? snoozedUntil;
  final VoidCallback onTap;
  final void Function(Offset position) onMenu;

  @override
  State<_ChatTile> createState() => _ChatTileState();
}

class _ChatTileState extends State<_ChatTile> {
  var _hovered = false;
  var _rowFocused = false;
  var _menuFocused = false;
  final _menuFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    // Фокус на кнопке меню с клавиатуры должен показывать её так же, как наведение мыши.
    _menuFocus.addListener(
      () => setState(() => _menuFocused = _menuFocus.hasFocus),
    );
  }

  @override
  void dispose() {
    _menuFocus.dispose();
    super.dispose();
  }

  void _openRowMenuFromButton() {
    final box = context.findRenderObject()! as RenderBox;
    widget.onMenu(box.localToGlobal(box.size.bottomRight(Offset.zero)));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final chat = widget.chat;

    final host = widget.host;
    final hostName = host == null ? null : hostDisplayName(host, l10n);
    final hostIcon = host == null ? Icons.dns_outlined : hostDisplayIcon(host);
    final showMenu = _hovered || _rowFocused || _menuFocused;
    final active = widget.waiting || widget.running;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: 2,
        ),
        child: Material(
          color: widget.selected
              ? scheme.surfaceContainerHighest
              : Colors.transparent,
          borderRadius: AppRadius.mdAll,
          child: InkWell(
            borderRadius: AppRadius.mdAll,
            onTap: widget.onTap,
            onFocusChange: (focused) => setState(() => _rowFocused = focused),
            onSecondaryTapDown: (details) =>
                widget.onMenu(details.globalPosition),
            // Кнопка «ещё» видна только при наведении: на телефоне меню открывается долгим нажатием.
            onLongPress: _openRowMenuFromButton,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.md,
                AppSpacing.sm,
                AppSpacing.xs,
                AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          chat.title.isEmpty ? l10n.chatsNew : chat.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: widget.selected || chat.hasUnread
                                ? FontWeight.w600
                                : FontWeight.w400,
                          ),
                        ),
                        if (hostName != null ||
                            widget.viewers.isNotEmpty ||
                            widget.snoozedUntil != null) ...[
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              if (hostName != null) ...[
                                Icon(
                                  hostIcon,
                                  size: 12,
                                  color: scheme.onSurfaceVariant,
                                ),
                                const SizedBox(width: AppSpacing.xs),
                                Flexible(
                                  child: Text(
                                    hostName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      color: scheme.onSurfaceVariant,
                                    ),
                                  ),
                                ),
                              ],
                              if (hostName != null && widget.viewers.isNotEmpty)
                                const SizedBox(width: AppSpacing.sm),
                              if (widget.viewers.isNotEmpty)
                                _PresenceBadge(viewers: widget.viewers),
                              if (widget.snoozedUntil != null) ...[
                                if (hostName != null ||
                                    widget.viewers.isNotEmpty)
                                  const SizedBox(width: AppSpacing.sm),
                                _SnoozeBadge(until: widget.snoozedUntil!),
                              ],
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  SizedBox(
                    width: AppSpacing.xxl,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        if (active && !showMenu)
                          StatusDot(
                            tone: widget.waiting
                                ? AppTone.waiting
                                : AppTone.progress,
                            pulse: !widget.waiting,
                          )
                        else if (chat.hasUnread && !showMenu)
                          _UnreadBadge(count: chat.unreadCount),
                        AnimatedOpacity(
                          duration: AppDurations.fast,
                          opacity: showMenu ? 1 : 0,
                          child: IconButton(
                            focusNode: _menuFocus,
                            tooltip: l10n.commonMore,
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.more_horiz, size: 18),
                            onPressed: _openRowMenuFromButton,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Число непрочитанных сообщений в строке чата.
///
/// Пока идёт ход или ждётся решение, строка показывает статус: он важнее
/// счётчика. Unread появляется после завершения, когда пользователь уже может
/// читать ответ.
class _UnreadBadge extends StatelessWidget {
  const _UnreadBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Tooltip(
      message: l10n.chatUnreadCount(count),
      child: Container(
        constraints: const BoxConstraints(minWidth: AppSpacing.lg),
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
        decoration: BoxDecoration(
          color: scheme.primary,
          borderRadius: AppRadius.smAll,
        ),
        child: Text(
          '$count',
          textAlign: TextAlign.center,
          maxLines: 1,
          style: theme.textTheme.labelSmall?.copyWith(
            color: scheme.onPrimary,
            fontWeight: FontWeight.w600,
            height: 1.4,
          ),
        ),
      ),
    );
  }
}

/// Значок отложенного чата: срок виден по подсказке.
///
/// Отдельный значок, а не бейдж: «напомнить позже» не уменьшает важность
/// сообщений, а объясняет, почему чат молчит и не попадает во входящие.
class _SnoozeBadge extends StatelessWidget {
  const _SnoozeBadge({required this.until});

  final DateTime until;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return Tooltip(
      message: l10n.chatSnoozeTooltip(formatChatSnoozeUntil(l10n, until)),
      child: Icon(
        Icons.snooze_outlined,
        size: 12,
        color: scheme.onSurfaceVariant,
      ),
    );
  }
}

/// Значок соседнего экрана в строке чата: иконка и число.
///
/// Подсказка перечисляет устройства: по одному значку нельзя понять, телефон
/// это или второе окно десктопа, а именно это и нужно при работе с несколькими
/// экранами.
class _PresenceBadge extends StatelessWidget {
  const _PresenceBadge({required this.viewers});

  final List<ClientSessionView> viewers;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Tooltip(
      message: l10n.chatPresenceTooltipList(
        viewers.map(clientSessionTooltipLabel).join(', '),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.devices_outlined, size: 12, color: scheme.primary),
          const SizedBox(width: 2),
          Text(
            '${viewers.length}',
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
          ),
        ],
      ),
    );
  }
}
