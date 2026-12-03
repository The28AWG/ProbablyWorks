import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';

/// Единый источник статуса соединения для рабочей области.
///
/// Один слушатель на весь профиль: экраны читают [BackendStatusScope], а не
/// создают собственный `StreamBuilder` на каждый `statusChanges`.
class BackendStatusHost extends StatefulWidget {
  const BackendStatusHost({required this.api, required this.child, super.key});

  final AgentApi api;
  final Widget child;

  @override
  State<BackendStatusHost> createState() => _BackendStatusHostState();
}

class _BackendStatusHostState extends State<BackendStatusHost> {
  late AgentStatus _status;
  StreamSubscription<AgentStatus>? _sub;

  @override
  void initState() {
    super.initState();
    _status = widget.api.status;
    _sub = widget.api.statusChanges.listen(_onStatus);
  }

  @override
  void didUpdateWidget(covariant BackendStatusHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.api, widget.api)) return;
    unawaited(_sub?.cancel());
    _status = widget.api.status;
    _sub = widget.api.statusChanges.listen(_onStatus);
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    super.dispose();
  }

  void _onStatus(AgentStatus status) {
    if (mounted) setState(() => _status = status);
  }

  @override
  Widget build(BuildContext context) =>
      BackendStatusScope(status: _status, child: widget.child);
}

/// Статус соединения, общий для всех экранов внутри [BackendStatusHost].
class BackendStatusScope extends InheritedWidget {
  const BackendStatusScope({
    required this.status,
    required super.child,
    super.key,
  });

  final AgentStatus status;

  static BackendStatusScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<BackendStatusScope>();

  @override
  bool updateShouldNotify(BackendStatusScope oldWidget) =>
      status != oldWidget.status;
}

/// Строит интерфейс по статусу соединения с агентом.
///
/// Сначала берёт общий [BackendStatusScope]; вне рабочей области (тесты,
/// онбординг) падает обратно на `ProfileScope`, чтобы старые экраны работали.
class BackendStatusBuilder extends StatelessWidget {
  const BackendStatusBuilder({required this.builder, super.key});

  final Widget Function(BuildContext context, AgentStatus status) builder;

  @override
  Widget build(BuildContext context) {
    final shared = BackendStatusScope.maybeOf(context);
    if (shared != null) return builder(context, shared.status);
    final scope = ProfileScope.maybeOf(context);
    if (scope == null) return builder(context, AgentStatus.online);
    return StreamBuilder<AgentStatus>(
      stream: scope.agentApi.statusChanges,
      initialData: scope.agentApi.status,
      builder: (context, snapshot) =>
          builder(context, snapshot.data ?? AgentStatus.connecting),
    );
  }
}

/// Показывает [child] только при связи с агентом, иначе — офлайн-состояние.
///
/// Для простых экранов: панель чатов, входящие, пульт. Сложные экраны
/// (настройки, оболочка) сами решают, что оставить доступным.
class OfflineGate extends StatelessWidget {
  const OfflineGate({
    required this.child,
    this.compact = false,
    this.offline,
    super.key,
  });

  final Widget child;
  final bool compact;
  final Widget? offline;

  @override
  Widget build(BuildContext context) => BackendStatusBuilder(
    builder: (context, status) => status == AgentStatus.offline
        ? (offline ?? BackendOfflineView(compact: compact))
        : child,
  );
}

/// Заглушка вместо рабочего содержимого, когда сервер агента недоступен.
class BackendOfflineView extends StatelessWidget {
  const BackendOfflineView({this.compact = false, super.key});

  /// Компактный вариант для боковой панели: без большого вертикального отступа.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scope = ProfileScope.maybeOf(context);
    final retry = scope == null
        ? null
        : FilledButton.icon(
            onPressed: () => unawaited(scope.agentApi.checkConnection()),
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(l10n.backendOfflineRetry),
          );
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? AppSpacing.sm : AppSpacing.lg,
        vertical: compact ? AppSpacing.md : AppSpacing.xl,
      ),
      child: AppEmptyState(
        icon: Icons.cloud_off_outlined,
        title: l10n.backendOfflineTitle,
        message: compact ? null : l10n.backendOfflineMessage,
        action: retry,
      ),
    );
  }
}

/// Полоса над рабочей областью: сервер пропал, но интерфейс и настройки
/// остаются доступными, чтобы выбрать или добавить другой профиль.
class BackendOfflineBanner extends StatelessWidget {
  const BackendOfflineBanner({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scope = ProfileScope.maybeOf(context);
    return AppBanner(
      title: l10n.backendOfflineTitle,
      message: l10n.backendOfflineMessage,
      icon: Icons.cloud_off_outlined,
      tone: AppTone.warning,
      action: scope == null
          ? null
          : TextButton(
              onPressed: () => unawaited(scope.agentApi.checkConnection()),
              child: Text(l10n.backendOfflineRetry),
            ),
    );
  }
}
