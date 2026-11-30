import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';

/// Показывает «Отменить» для последнего обратимого действия.
///
/// Один хост на рабочую область, а не кнопка в каждом экране: действие можно
/// отменить с любого устройства, и журнал приходит событием. Собственный
/// экран не должен хранить копию удалённого чата или элемента очереди, чтобы
/// предложить отмену.
class UndoSnackBarHost extends StatefulWidget {
  const UndoSnackBarHost({required this.api, required this.child, super.key});

  final AgentApi api;
  final Widget child;

  @override
  State<UndoSnackBarHost> createState() => _UndoSnackBarHostState();
}

class _UndoSnackBarHostState extends State<UndoSnackBarHost> {
  UndoApi? _api;
  StreamSubscription<List<ActionUndo>>? _subscription;
  final _seen = <String>{};
  String? _shownActionId;

  /// Пришло ли событие журнала после подписки.
  ///
  /// Первый снимок читается отдельным запросом; если за время ответа уже
  /// пришло событие, оно свежее, и старый снимок не должен скрыть плашку.
  var _streamReceived = false;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  @override
  void didUpdateWidget(covariant UndoSnackBarHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api) {
      // Сначала снимаем поля синхронно, потом подписываемся заново: ждать
      // отмену подписки нельзя, иначе её завершение обнулит новую.
      _detach();
      _attach();
    }
  }

  void _attach() {
    final Object value = widget.api;
    // Подписка не ждёт флага `supportsUndo`: удалённый экран узнаёт его из
    // рукопожатия, а оно может завершиться уже после первого кадра. Старый
    // сервер просто ответит 404 на снимок журнала, и плашка не появится.
    if (value is! UndoApi) return;
    final api = value;
    _api = api;
    _streamReceived = false;
    _subscription = api.undoChanges.listen((actions) {
      _streamReceived = true;
      _onActions(actions);
    });
    unawaited(_loadInitial(api));
  }

  Future<void> _loadInitial(UndoApi api) async {
    try {
      final actions = await api.pendingUndoActions();
      // Событие за время запроса свежее: не перетираем его старым снимком.
      if (_streamReceived) return;
      _onActions(actions);
    } on Object {
      // Старый сервер или обрыв: следующее событие или открытие списка
      // попробует снова. Экран не должен падать из-за журнала.
    }
  }

  void _onActions(List<ActionUndo> actions) {
    if (!mounted) return;
    if (actions.isEmpty) {
      // Действие отменили с другого экрана или окно истекло: плашка больше
      // не должна предлагать кнопку, которая ответит ошибкой.
      _seen.clear();
      if (_shownActionId != null) {
        ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
        _shownActionId = null;
      }
      return;
    }
    // Помним только текущий журнал: истёкшие id не вернутся, а набор не
    // должен расти вместе с числом действий за сессию.
    final ids = {for (final action in actions) action.id};
    _seen.removeWhere((id) => !ids.contains(id));
    final newest = actions.first;
    final isNew = !_seen.contains(newest.id);
    _seen.addAll(ids);
    if (isNew) _show(newest);
  }

  void _show(ActionUndo action) {
    final l10n = AppLocalizations.of(context);
    _shownActionId = action.id;
    AppSnackBar.show(
      context,
      _message(l10n, action),
      actionLabel: l10n.commonUndo,
      duration: const Duration(seconds: 10),
      onAction: () => unawaited(_undo(action)),
    );
  }

  Future<void> _undo(ActionUndo action) async {
    final api = _api;
    if (api == null) return;
    _shownActionId = null;
    try {
      await api.undoAction(action.id);
    } on Object catch (error) {
      if (!mounted) return;
      AppSnackBar.show(
        context,
        AppLocalizations.of(context).commonError('$error'),
      );
    }
  }

  String _message(AppLocalizations l10n, ActionUndo action) {
    final title = action.title.isEmpty ? l10n.chatsNew : action.title;
    return switch (action.kind) {
      ActionUndoKind.chatDelete => l10n.undoChatDeleted(title),
      ActionUndoKind.queueRemove => l10n.undoQueueRemoved,
      ActionUndoKind.attentionDismiss => l10n.undoAttentionDismissed(title),
      ActionUndoKind.settingChange => l10n.undoSettingsChanged,
    };
  }

  /// Снимает подписку и забывает API синхронно.
  ///
  /// Отмена подписки асинхронна, но поля очищаются сразу: иначе завершение
  /// отмены после новой подписки обнулило бы её.
  void _detach() {
    final subscription = _subscription;
    _subscription = null;
    _api = null;
    if (subscription != null) unawaited(subscription.cancel());
  }

  @override
  void dispose() {
    _detach();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
