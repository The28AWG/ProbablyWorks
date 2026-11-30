import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

/// Тон строки пульта по фазе чата.
///
/// Общий для пульта и доски состояния: цвет означает одно и то же на обоих
/// экранах, поэтому монитор не заводит собственную палитру.
AppTone agentOverviewTone(AgentOverviewItem item) => switch (item.phase) {
  AgentOverviewPhase.waiting => AppTone.waiting,
  AgentOverviewPhase.running => AppTone.progress,
  AgentOverviewPhase.paused => AppTone.warning,
  AgentOverviewPhase.queued => AppTone.neutral,
};

/// Короткий статус для чипа.
///
/// Запрос паузы показывается в строке активности: в чипе он занял бы
/// несколько строк и вытеснил название чата.
String agentOverviewPhaseLabel(AppLocalizations l10n, AgentOverviewItem item) =>
    switch (item.phase) {
      AgentOverviewPhase.waiting => l10n.agentPhaseWaiting,
      AgentOverviewPhase.running => l10n.agentPhaseRunning,
      AgentOverviewPhase.paused => l10n.agentPhasePaused,
      AgentOverviewPhase.queued => l10n.agentPhaseQueued,
    };

/// Что агент делает в этом чате прямо сейчас.
String agentOverviewActivityText(
  AppLocalizations l10n,
  AgentOverviewItem item,
) {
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

/// Значок строки активности.
IconData agentOverviewActivityIcon(AgentOverviewItem item) {
  final tool = item.activeTool;
  if (tool != null) {
    return tool.waiting ? Icons.lock_clock_outlined : Icons.build_outlined;
  }
  if (item.paused) return Icons.pause_circle_outline;
  return Icons.auto_awesome_outlined;
}

/// Заполнение контекста последнего запроса или `null`, если данных нет.
String? agentOverviewContextUsage(
  AppLocalizations l10n,
  AgentOverviewItem item,
) {
  final used = item.promptTokens;
  final limit = item.contextLength;
  if (used == null || limit == null || limit <= 0) return null;
  return l10n.agentContext(_count(used), _count(limit));
}

/// Расход чата за день или `null`, если он ещё не считался.
String? agentOverviewCost(AppLocalizations l10n, AgentOverviewItem item) {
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
