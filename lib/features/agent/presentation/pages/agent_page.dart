import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/agent/presentation/bloc/agent_overview_cubit.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_shell.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/core/domain/host.dart';

/// Пульт агента: что выполняется, что ждёт решения и что стоит в очереди.
///
/// Экран не дублирует чат: строка показывает только живое состояние, а
/// открытие ведёт в существующий экран чата. Действия (остановить, пауза,
/// продолжить) идут через сервер, поэтому одно и то же видно на всех
/// устройствах.
@RoutePage(deferredLoading: true)
class AgentPage extends StatelessWidget {
  const AgentPage({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AppScaffold(
      appBar: AppBar(
        leading: context.workspaceLayout == .compact
            ? const WorkspaceLeadingButton()
            : null,
        title: Text(
          l10n.navAgent,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          BlocBuilder<AgentOverviewCubit, AgentOverviewState>(
            buildWhen: (previous, current) =>
                previous.supported != current.supported,
            builder: (context, state) => state.supported
                ? IconButton(
                    tooltip: l10n.commonRetry,
                    icon: const Icon(Icons.refresh),
                    onPressed: () =>
                        context.read<AgentOverviewCubit>().refresh(force: true),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
      maxWidth: AppLayout.tableMaxWidth,
      body: BackendStatusBuilder(
        builder: (context, status) {
          if (status == AgentStatus.offline) {
            return const BackendOfflineView();
          }
          return BlocBuilder<AgentOverviewCubit, AgentOverviewState>(
            builder: (context, state) => _AgentBody(state: state),
          );
        },
      ),
    );
  }
}

class _AgentBody extends StatelessWidget {
  const _AgentBody({required this.state});

  final AgentOverviewState state;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (!state.supported) {
      return AppEmptyState(
        icon: Icons.radar_outlined,
        title: l10n.agentUnavailableTitle,
        message: l10n.agentUnavailable,
      );
    }
    final items = state.overview.items;
    if (state.loading && items.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = state.error;
    if (items.isEmpty) {
      return Column(
        children: [
          if (error != null)
            AppBanner(
              message: l10n.agentError,
              icon: Icons.error_outline,
              tone: AppTone.danger,
              action: TextButton(
                onPressed: () => context.read<AgentOverviewCubit>().refresh(),
                child: Text(l10n.commonRetry),
              ),
            ),
          Expanded(
            child: AppEmptyState(
              icon: Icons.radar_outlined,
              title: l10n.agentEmptyTitle,
              message: l10n.agentEmptyMessage,
            ),
          ),
        ],
      );
    }

    final hosts = {
      for (final host in context.watch<ChatListCubit>().state.hosts)
        host.id: host,
    };
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= AppBreakpoints.medium;
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            AppSpacing.lg,
            AppSpacing.xl,
            AppSpacing.xxl,
          ),
          itemCount: items.length + 1,
          separatorBuilder: (_, index) =>
              SizedBox(height: index == 0 ? AppSpacing.md : AppSpacing.sm),
          itemBuilder: (context, index) {
            if (index == 0) {
              return _Summary(overview: state.overview, error: error);
            }
            final item = items[index - 1];
            return _AgentRow(
              key: ValueKey(item.chatId),
              item: item,
              host: hosts[item.hostId],
              wide: wide,
            );
          },
        );
      },
    );
  }
}

/// Сводка по всему пульту: сколько выполняется, ждёт и стоит в очереди.
class _Summary extends StatelessWidget {
  const _Summary({required this.overview, this.error});

  final AgentOverview overview;
  final String? error;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (error != null) ...[
          AppBanner(
            message: l10n.agentError,
            icon: Icons.error_outline,
            tone: AppTone.danger,
            margin: EdgeInsets.zero,
            action: TextButton(
              onPressed: () => context.read<AgentOverviewCubit>().refresh(),
              child: Text(l10n.commonRetry),
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            if (overview.runningCount > 0)
              StatusChip(
                label: l10n.agentSummaryRunning(overview.runningCount),
                tone: AppTone.progress,
                pulse: true,
              ),
            if (overview.waitingCount > 0)
              StatusChip(
                label: l10n.agentSummaryWaiting(overview.waitingCount),
                tone: AppTone.waiting,
              ),
            if (overview.queuedCount > 0)
              StatusChip(
                label: l10n.agentSummaryQueued(overview.queuedCount),
                tone: AppTone.neutral,
              ),
          ],
        ),
      ],
    );
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({
    required this.item,
    required this.wide,
    this.host,
    super.key,
  });

  final AgentOverviewItem item;
  final bool wide;
  final Host? host;

  @override
  Widget build(BuildContext context) {
    final tone = _toneOf(item);
    return AppCard(
      padding: const EdgeInsets.all(AppSpacing.md),
      accent: toneColors(context, tone).foreground,
      onTap: () => openChat(context, item.chatId),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  flex: 4,
                  child: _Identity(item: item, host: host),
                ),
                const SizedBox(width: AppSpacing.lg),
                Expanded(flex: 4, child: _Activity(item: item)),
                const SizedBox(width: AppSpacing.lg),
                Expanded(flex: 3, child: _Side(item: item)),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Identity(item: item, host: host),
                const SizedBox(height: AppSpacing.sm),
                _Activity(item: item),
                const SizedBox(height: AppSpacing.sm),
                _Side(item: item),
              ],
            ),
    );
  }

  static AppTone _toneOf(AgentOverviewItem item) => switch (item.phase) {
    AgentOverviewPhase.waiting => AppTone.waiting,
    AgentOverviewPhase.running => AppTone.progress,
    AgentOverviewPhase.paused => AppTone.warning,
    AgentOverviewPhase.queued => AppTone.neutral,
  };
}

/// Название, статус и метаданные чата.
class _Identity extends StatelessWidget {
  const _Identity({required this.item, this.host});

  final AgentOverviewItem item;
  final Host? host;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final tone = _AgentRow._toneOf(item);
    final title = item.title.trim().isEmpty ? l10n.chatsNew : item.title;
    final model = item.model;
    final contextUsage = _contextUsage(l10n, item);
    final cost = _cost(l10n, item);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            StatusDot(
              tone: tone,
              pulse: item.phase == AgentOverviewPhase.running,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            StatusChip(label: _phaseLabel(l10n, item), tone: tone),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            if (host != null)
              MetaChip(
                icon: hostDisplayIcon(host!),
                label: hostDisplayName(host!, l10n),
              )
            else
              MetaChip(icon: Icons.dns_outlined, label: item.hostId),
            if (model != null)
              MetaChip(
                icon: Icons.memory,
                label: model,
                mono: true,
                tooltip: model,
              ),
            if (contextUsage != null)
              MetaChip(
                icon: Icons.data_usage,
                label: contextUsage,
                tooltip: contextUsage,
              ),
            if (cost != null)
              MetaChip(
                icon: Icons.savings_outlined,
                label: cost,
                tooltip: cost,
              ),
          ],
        ),
      ],
    );
  }
}

/// Что делает агент и что стоит следующим.
class _Activity extends StatelessWidget {
  const _Activity({required this.item});

  final AgentOverviewItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final queue = item.queue;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(_activityIcon(item), size: 16, color: muted),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                _activityText(l10n, item),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
            ),
          ],
        ),
        if (item.activeTool?.command case final command?
            when command.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              command,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: AppTheme.monoFamily,
                color: muted,
              ),
            ),
          ),
        if (queue.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Row(
              children: [
                Icon(Icons.queue_outlined, size: 16, color: muted),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    queue.first.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(color: muted),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                MetaChip(label: l10n.agentQueueNext(queue.length)),
              ],
            ),
          ),
      ],
    );
  }
}

/// Решения и действия строки.
class _Side extends StatelessWidget {
  const _Side({required this.item});

  final AgentOverviewItem item;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cubit = context.read<AgentOverviewCubit>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (item.pendingDecisions > 0)
          StatusChip(
            label: l10n.agentDecisions(item.pendingDecisions),
            tone: AppTone.waiting,
          ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            if (item.pendingDecisions > 0)
              OutlinedButton(
                onPressed: () => showWorkspaceTab(context, WorkspaceTab.inbox),
                child: Text(l10n.agentShowDecisions),
              ),
            if (item.running && !item.pauseRequested)
              TextButton(
                onPressed: () => _runAction(
                  context,
                  cubit.pause(item.chatId),
                  l10n.agentPauseFailed,
                ),
                child: Text(l10n.composerPause),
              ),
            if (item.running)
              TextButton(
                onPressed: () => _runAction(
                  context,
                  cubit.stop(item.chatId),
                  l10n.agentStopFailed,
                ),
                child: Text(l10n.composerStop),
              ),
            if (item.paused)
              FilledButton(
                onPressed: () => _runAction(
                  context,
                  cubit.resume(item.chatId),
                  l10n.agentResumeFailed,
                ),
                child: Text(l10n.chatPauseResume),
              ),
          ],
        ),
      ],
    );
  }
}

/// Выполняет действие строки и сообщает об ошибке, не закрывая экран.
Future<void> _runAction(
  BuildContext context,
  Future<bool> action,
  String failure,
) async {
  final ok = await action;
  if (!context.mounted || ok) return;
  AppSnackBar.show(context, failure);
}

/// Короткий статус для чипа. Запрос паузы показывается в строке активности:
/// в чипе он занял бы несколько строк и вытеснил название чата.
String _phaseLabel(AppLocalizations l10n, AgentOverviewItem item) =>
    switch (item.phase) {
      AgentOverviewPhase.waiting => l10n.agentPhaseWaiting,
      AgentOverviewPhase.running => l10n.agentPhaseRunning,
      AgentOverviewPhase.paused => l10n.agentPhasePaused,
      AgentOverviewPhase.queued => l10n.agentPhaseQueued,
    };

String _activityText(AppLocalizations l10n, AgentOverviewItem item) {
  final tool = item.activeTool;
  if (tool != null) {
    return switch (tool.status) {
      ToolRunStatus.waitingApproval => l10n.agentToolWaitingApproval(tool.name),
      ToolRunStatus.waitingUser => l10n.agentToolWaitingUser(tool.name),
      _ => l10n.agentToolNow(tool.name),
    };
  }
  if (item.pauseRequested) return l10n.agentPauseRequested;
  if (item.running) return l10n.agentPreparing;
  if (item.paused) return l10n.agentPhasePaused;
  return l10n.agentQueueNext(item.queueLength);
}

IconData _activityIcon(AgentOverviewItem item) {
  final tool = item.activeTool;
  if (tool != null) {
    return tool.waiting ? Icons.lock_clock_outlined : Icons.build_outlined;
  }
  if (item.paused) return Icons.pause_circle_outline;
  return Icons.auto_awesome_outlined;
}

String? _contextUsage(AppLocalizations l10n, AgentOverviewItem item) {
  final used = item.promptTokens;
  final limit = item.contextLength;
  if (used == null || limit == null || limit <= 0) return null;
  return l10n.agentContext(_count(used), _count(limit));
}

String? _cost(AppLocalizations l10n, AgentOverviewItem item) {
  final cost = item.dailyCostUsd;
  if (cost == null) return null;
  final budget = item.dailyBudgetUsd;
  return budget == null
      ? l10n.agentCost(_money(cost))
      : l10n.agentCostBudget(_money(cost), _money(budget));
}

/// Короткое число для чипа: 1 234 → 1.2k.
String _count(int value) {
  if (value < 1000) return '$value';
  final thousands = value / 1000;
  return '${thousands.toStringAsFixed(thousands >= 10 ? 0 : 1)}k';
}

String _money(double value) =>
    '\$${value.toStringAsFixed(value > 0 && value < 0.01 ? 4 : 2)}';
