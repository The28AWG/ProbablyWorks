import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';

/// Короткий журнал обратимых действий.
///
/// Отдельный необязательный контракт: старый демон не знает undo, и экран
/// просто не показывает действие. Отмена адресуется id журнала, а не
/// объектом: окно на другом устройстве не хранит копию чата или очереди.
abstract interface class UndoApi {
  /// Умеет ли подключённый агент отменять действия.
  bool get supportsUndo;

  /// Действия, которые ещё можно отменить. Свежие сверху.
  Future<List<ActionUndo>> pendingUndoActions();

  /// Журнал изменился: действие добавилось, отменилось или истекло.
  Stream<List<ActionUndo>> get undoChanges;

  /// Отменяет действие по id.
  ///
  /// [origin] — экран, с которого нажали «Отменить»; сервер подписывает
  /// действие сам, если запрос пришёл по HTTP. Повторная отмена безопасна,
  /// истёкшая — `410 action_expired`.
  Future<void> undoAction(String id, {ActionOrigin? origin});
}
