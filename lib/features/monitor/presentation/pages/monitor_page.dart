import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/agent_profile_presentation.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/agent/presentation/agent_overview_presentation.dart';
import 'package:probably_works/features/monitor/presentation/bloc/monitor_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';

/// Доска состояния для планшета или телевизора.
///
/// Экран только читает: сервер помечает его сессию как `monitor`, не считает
/// присутствием пользователя и отклоняет изменения общих данных. Здесь нет
/// композера, очереди и кнопок решений — только что происходит, что ждёт и
/// что недавно завершилось. Открывается отдельным маршрутом `/monitor`.
@RoutePage(deferredLoading: true)
class MonitorPage extends StatefulWidget {
  const MonitorPage({@PathParam('profileId') this.profileId, super.key});

  /// Профиль агента из адреса. Null — открыть первый удалённый профиль.
  final String? profileId;

  @override
  State<MonitorPage> createState() => _MonitorPageState();
}

/// Почему доска не открылась. Текст выбирается в `build`, где доступна
/// локализация: `initState` не должен подписываться на inherited-виджеты.
enum _MonitorProblem { noProfile, local }

class _MonitorPageState extends State<MonitorPage> {
  MonitorCubit? _cubit;
  AgentProfile? _profile;
  _MonitorProblem? _problem;

  @override
  void initState() {
    super.initState();
    _start();
  }

  void _start() {
    final profiles = getIt<ProfileService>();
    final profile = widget.profileId == null
        ? profiles.profiles.where((item) => !item.isLocal).firstOrNull
        : profiles.byId(widget.profileId!);
    if (profile == null) {
      _problem = _MonitorProblem.noProfile;
      return;
    }
    _profile = profile;
    final api = profiles.createMonitorApi(profile);
    if (api == null) {
      _problem = _MonitorProblem.local;
      return;
    }
    _cubit = MonitorCubit(
      api,
      () => api.supportsMonitor,
      api.dispose,
      statusChanges: api.statusChanges,
      status: api.status,
      reconnects: api.reconnects,
      resumes: api.resumes,
    );
  }

  @override
  void dispose() {
    unawaited(_cubit?.close());
    super.dispose();
  }

  /// Возвращает пользователя из доски состояния в полную рабочую область.
  Future<void> _openWorkspace(AgentProfile profile) async {
    await context.router.root.replace(WorkspaceRoute(profileId: profile.id));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cubit = _cubit;
    final problem = switch (_problem) {
      _MonitorProblem.noProfile => l10n.monitorNoProfile,
      _MonitorProblem.local => l10n.monitorLocalUnsupported,
      null => null,
    };
    return AppScaffold(
      appBar: AppBar(
        title: Text(
          l10n.monitorTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (cubit != null)
            BlocBuilder<MonitorCubit, MonitorState>(
              bloc: cubit,
              buildWhen: (previous, current) =>
                  previous.supported != current.supported,
              builder: (context, state) => state.supported
                  ? IconButton(
                      tooltip: l10n.commonRetry,
                      icon: const Icon(Icons.refresh),
                      onPressed: () => unawaited(cubit.refresh(force: true)),
                    )
                  : const SizedBox.shrink(),
            ),
          if (_profile case final profile?)
            IconButton(
              tooltip: l10n.monitorOpenWorkspace,
              icon: const Icon(Icons.space_dashboard_outlined),
              onPressed: () => unawaited(_openWorkspace(profile)),
            ),
        ],
      ),
      maxWidth: AppLayout.tableMaxWidth,
      body: problem != null
          ? AppEmptyState(
              icon: Icons.monitor_outlined,
              title: l10n.monitorUnavailableTitle,
              message: problem,
            )
          : cubit == null
          ? const Center(child: CircularProgressIndicator())
          : BlocProvider.value(
              value: cubit,
              child: BlocBuilder<MonitorCubit, MonitorState>(
                builder: (context, state) => MonitorBoard(
                  state: state,
                  profile: _profile,
                  onRetry: () => unawaited(cubit.refresh(force: true)),
                ),
              ),
            ),
    );
  }
}

/// Содержимое доски: сводка, живые ходы и недавние завершения.
///
/// Отдельный публичный виджет, чтобы состояния доски можно было проверить
/// без живого сервера и без маршрута.
class MonitorBoard extends StatelessWidget {
  const MonitorBoard({
    required this.state,
    required this.onRetry,
    this.profile,
    super.key,
  });

  final MonitorState state;
  final VoidCallback onRetry;
  final AgentProfile? profile;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (!state.supported) {
      return AppEmptyState(
        icon: Icons.monitor_outlined,
        title: l10n.monitorUnavailableTitle,
        message: l10n.monitorUnsupported,
      );
    }
    if (state.status == AgentStatus.offline &&
        state.overview.items.isEmpty &&
        state.recent.isEmpty) {
      return AppEmptyState(
        icon: Icons.cloud_off_outlined,
        title: l10n.backendOfflineTitle,
        message: l10n.backendOfflineMessage,
        action: FilledButton.icon(
          onPressed: onRetry,
          icon: const Icon(Icons.refresh, size: 18),
          label: Text(l10n.backendOfflineRetry),
        ),
      );
    }
    if (state.loading && state.overview.items.isEmpty && state.recent.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final items = state.overview.items;
    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= AppBreakpoints.medium;
        return ListView(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.xl,
            AppSpacing.lg,
            AppSpacing.xl,
            AppSpacing.xxl,
          ),
          children: [
            _MonitorHeader(state: state, profile: profile, wide: wide),
            if (state.status == AgentStatus.offline) ...[
              const SizedBox(height: AppSpacing.md),
              AppBanner(
                title: l10n.backendOfflineTitle,
                message: l10n.backendOfflineMessage,
                icon: Icons.cloud_off_outlined,
                tone: AppTone.warning,
              ),
            ],
            if (state.error != null) ...[
              const SizedBox(height: AppSpacing.md),
              AppBanner(
                message: l10n.agentError,
                icon: Icons.error_outline,
                tone: AppTone.danger,
                action: TextButton(
                  onPressed: onRetry,
                  child: Text(l10n.commonRetry),
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.lg),
            if (items.isEmpty)
              AppCard(
                child: Row(
                  children: [
                    Icon(
                      Icons.check_circle_outline,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.monitorEmptyTitle,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          const SizedBox(height: AppSpacing.xs),
                          Text(
                            l10n.monitorEmptyMessage,
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              )
            else
              for (final item in items)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.md),
                  child: _MonitorItemCard(
                    key: ValueKey(item.chatId),
                    item: item,
                    wide: wide,
                  ),
                ),
            if (state.recent.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.lg),
              Text(
                l10n.monitorRecentTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: AppSpacing.sm),
              for (final completion in state.recent)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                  child: _RecentCompletion(
                    key: ValueKey(completion.chatId),
                    completion: completion,
                  ),
                ),
            ],
          ],
        );
      },
    );
  }
}

/// Часы, профиль, сводка и напоминание, что доска только читает.
class _MonitorHeader extends StatelessWidget {
  const _MonitorHeader({required this.state, required this.wide, this.profile});

  final MonitorState state;
  final bool wide;
  final AgentProfile? profile;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final name = profile == null ? '' : agentProfileTitle(profile!, l10n);
    return AppCard(
      padding: const EdgeInsets.all(AppSpacing.lg),
      child: wide
          ? Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const _MonitorClock(),
                const SizedBox(width: AppSpacing.xl),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (name.isNotEmpty) ...[
                        Text(name, style: theme.textTheme.titleLarge),
                        const SizedBox(height: AppSpacing.xs),
                      ],
                      Text(
                        l10n.monitorReadOnly,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      _SummaryChips(overview: state.overview),
                    ],
                  ),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const _MonitorClock(),
                const SizedBox(height: AppSpacing.md),
                if (name.isNotEmpty) ...[
                  Text(name, style: theme.textTheme.titleLarge),
                  const SizedBox(height: AppSpacing.xs),
                ],
                Text(
                  l10n.monitorReadOnly,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                _SummaryChips(overview: state.overview),
              ],
            ),
    );
  }
}

class _SummaryChips extends StatelessWidget {
  const _SummaryChips({required this.overview});

  final AgentOverview overview;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Wrap(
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
        if (overview.runningCount == 0 &&
            overview.waitingCount == 0 &&
            overview.queuedCount == 0)
          StatusChip(label: l10n.monitorEmptyTitle, tone: AppTone.success),
      ],
    );
  }
}

/// Крупные часы: доска должна читаться с расстояния.
class _MonitorClock extends StatefulWidget {
  const _MonitorClock();

  @override
  State<_MonitorClock> createState() => _MonitorClockState();
}

class _MonitorClockState extends State<_MonitorClock> {
  Timer? _timer;
  late DateTime _now = DateTime.now();

  @override
  void initState() {
    super.initState();
    // Минуты достаточно: секундная стрелка только мигала бы на доске.
    _timer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final localizations = MaterialLocalizations.of(context);
    final time = localizations.formatTimeOfDay(
      TimeOfDay.fromDateTime(_now),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          time,
          style: theme.textTheme.displayMedium?.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
            fontWeight: FontWeight.w300,
          ),
        ),
        Text(
          localizations.formatFullDate(_now),
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// Строка живого хода без действий.
class _MonitorItemCard extends StatelessWidget {
  const _MonitorItemCard({required this.item, required this.wide, super.key});

  final AgentOverviewItem item;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final tone = agentOverviewTone(item);
    final title = item.title.trim().isEmpty ? l10n.chatsNew : item.title;
    final contextUsage = agentOverviewContextUsage(l10n, item);
    final cost = agentOverviewCost(l10n, item);
    return AppCard(
      padding: const EdgeInsets.all(AppSpacing.lg),
      accent: toneColors(context, tone).foreground,
      child: Column(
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
                  style: theme.textTheme.headlineSmall,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              StatusChip(
                label: agentOverviewPhaseLabel(l10n, item),
                tone: tone,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: [
              Icon(
                agentOverviewActivityIcon(item),
                size: 18,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  agentOverviewActivityText(l10n, item),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
              ),
            ],
          ),
          if (item.activeTool?.command case final command?
              when command.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              command,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: AppTheme.monoFamily,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          if (item.queue.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.xs),
            Row(
              children: [
                Icon(
                  Icons.queue_outlined,
                  size: 16,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    item.queue.first.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (wide)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.md),
              child: _MonitorMeta(
                item: item,
                contextUsage: contextUsage,
                cost: cost,
              ),
            )
          else ...[
            const SizedBox(height: AppSpacing.md),
            _MonitorMeta(item: item, contextUsage: contextUsage, cost: cost),
          ],
          if (item.pendingDecisions > 0) ...[
            const SizedBox(height: AppSpacing.md),
            AppBanner(
              message: l10n.monitorDecisions(item.pendingDecisions),
              icon: Icons.lock_clock_outlined,
              tone: AppTone.waiting,
              margin: EdgeInsets.zero,
            ),
          ],
        ],
      ),
    );
  }
}

class _MonitorMeta extends StatelessWidget {
  const _MonitorMeta({
    required this.item,
    required this.contextUsage,
    required this.cost,
  });

  final AgentOverviewItem item;
  final String? contextUsage;
  final String? cost;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = item.model;
    final queue = item.queue;
    return Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      children: [
        MetaChip(icon: Icons.dns_outlined, label: item.hostId),
        if (model != null)
          MetaChip(
            icon: Icons.memory,
            label: model,
            mono: true,
            tooltip: model,
          ),
        if (queue.isNotEmpty)
          MetaChip(
            icon: Icons.queue_outlined,
            label: l10n.agentQueueNext(queue.length),
          ),
        if (item.pendingDecisions > 0)
          MetaChip(
            icon: Icons.fact_check_outlined,
            label: l10n.agentDecisions(item.pendingDecisions),
          ),
        if (contextUsage != null)
          MetaChip(
            icon: Icons.data_usage,
            label: contextUsage!,
            tooltip: contextUsage,
          ),
        if (cost != null)
          MetaChip(icon: Icons.savings_outlined, label: cost!, tooltip: cost),
      ],
    );
  }
}

/// Недавнее завершение: заголовок и время, без действий.
class _RecentCompletion extends StatelessWidget {
  const _RecentCompletion({required this.completion, super.key});

  final MonitorCompletion completion;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final time = MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay.fromDateTime(completion.at.toLocal()),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
    return AppCard(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        children: [
          Icon(
            Icons.check_circle_outline,
            size: 18,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              completion.title.trim().isEmpty
                  ? AppLocalizations.of(context).chatsNew
                  : completion.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Text(
            time,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
