import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/agent/presentation/agent_overview_presentation.dart';
import 'package:probably_works/features/agent/presentation/bloc/agent_overview_cubit.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_shell.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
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

  /// Открывает монитор вместо рабочей области на корневом стеке.
  ///
  /// Это не push поверх вкладок: скрытый workspace оставался бы живой
  /// интерактивной сессией, получал push и висел в списке экранов. Маршрут
  /// монитора закрывает её при создании собственного клиента.
  static Future<void> _openMonitor(
    BuildContext context,
    AgentProfile profile,
  ) async {
    await context.router.root.replace(MonitorRoute(profileId: profile.id));
  }

  /// Открывает узкий голосовой пульт вместо рабочей области.
  ///
  /// Пульт создаёт отдельный клиент и по той же причине, что монитор, не
  /// остаётся поверх живого workspace: скрытая оболочка продолжала бы
  /// heartbeat и получала push.
  static Future<void> _openVoice(
    BuildContext context,
    AgentProfile profile,
  ) async {
    await context.router.root.replace(VoiceRemoteRoute(profileId: profile.id));
  }

  @override
  Widget build(BuildContext context) {
    final profile = ProfileScope.maybeOf(context)?.profile;
    // В приложении кубит создаётся здесь и живёт вместе с экраном. В тестах
    // его могут передать сверху готовым: тогда второй экземпляр не нужен.
    final hasProvider =
        context
            .findAncestorWidgetOfExactType<
              BlocProvider<AgentOverviewCubit>
            >() !=
        null;
    if (hasProvider) return _AgentView(profile: profile);
    final scope = ProfileScope.maybeOf(context);
    if (scope == null) return _AgentView(profile: profile);
    return BlocProvider(
      create: (_) => AgentOverviewCubit(scope.agentApi, scope.chatApi),
      child: _AgentView(profile: profile),
    );
  }
}

/// Содержимое пульта. Отдельный виджет, чтобы кубит создавался над ним и
/// закрывался вместе с экраном.
class _AgentView extends StatelessWidget {
  const _AgentView({required this.profile});

  final AgentProfile? profile;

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
          if (profile != null && !profile!.isLocal)
            IconButton(
              tooltip: l10n.voiceRemoteTitle,
              icon: const Icon(Icons.mic_none_outlined),
              onPressed: () =>
                  unawaited(AgentPage._openVoice(context, profile!)),
            ),
          if (profile != null && !profile!.isLocal)
            IconButton(
              tooltip: l10n.monitorOpen,
              icon: const Icon(Icons.monitor_outlined),
              onPressed: () =>
                  unawaited(AgentPage._openMonitor(context, profile!)),
            ),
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
      body: OfflineGate(
        child: BlocBuilder<AgentOverviewCubit, AgentOverviewState>(
          builder: (context, state) => _AgentBody(state: state),
        ),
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
    final tone = agentOverviewTone(item);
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
    final tone = agentOverviewTone(item);
    final title = item.title.trim().isEmpty ? l10n.chatsNew : item.title;
    final model = item.model;
    final autoModel = isAutoModelId(model);
    final modelLabel = autoModel ? l10n.chatModelAuto : model;
    final contextUsage = agentOverviewContextUsage(l10n, item);
    final cost = agentOverviewCost(l10n, item);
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
            StatusChip(label: agentOverviewPhaseLabel(l10n, item), tone: tone),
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
                label: modelLabel,
                mono: !autoModel,
                tooltip: modelLabel,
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
            Icon(agentOverviewActivityIcon(item), size: 16, color: muted),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                agentOverviewActivityText(l10n, item),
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
