import 'package:equatable/equatable.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';

/// Сколько живёт окно undo.
///
/// Тридцать секунд — компромисс: достаточно, чтобы заметить ошибку на другом
/// устройстве, и мало, чтобы журнал не превращался в историю данных, которых
/// пользователь уже не ждёт.
const actionUndoWindow = Duration(seconds: 30);

/// Обратимое действие, которое ещё можно отменить.
///
/// Это не журнал аудита и не история: запись живёт короткое окно, а после
/// отмены или истечения исчезает. [ActionUndo] намеренно не содержит payload:
/// клиенту нужны только подпись и срок, а снимок для отмены остаётся на
/// сервере.
enum ActionUndoKind {
  /// Мягко удалённый чат вместе со скрытыми потомками.
  chatDelete,

  /// Элемент очереди, вынутый до отправки.
  queueRemove,

  /// Скрытое проблемное завершение хода.
  attentionDismiss,

  /// Изменение настроек агента: прежнее значение сохранено в журнале.
  settingChange,
}

/// Публичная часть записи журнала действий.
final class ActionUndo extends Equatable {
  const ActionUndo({
    required this.id,
    required this.kind,
    required this.targetId,
    required this.createdAt,
    required this.expiresAt,
    this.title = '',
    this.origin,
  });

  factory ActionUndo.fromJson(Map<String, dynamic> json) => ActionUndo(
    id: json['id'] as String? ?? '',
    kind: _kindFrom(json['kind']),
    targetId: json['targetId'] as String? ?? '',
    title: json['title'] as String? ?? '',
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    expiresAt:
        DateTime.tryParse(json['expiresAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    origin: ActionOrigin.fromJson(json['origin']),
  );

  final String id;
  final ActionUndoKind kind;
  final String targetId;

  /// Человеческое имя цели: заголовок чата, ключ настройки или пустая строка.
  /// Текст для интерфейса собирает клиент по [kind].
  final String title;
  final DateTime createdAt;
  final DateTime expiresAt;

  /// Кто и с какого устройства совершил действие.
  final ActionOrigin? origin;

  /// Окно уже закрыто по часам этого процесса.
  bool isExpiredAt(DateTime now) => !expiresAt.isAfter(now);

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    'targetId': targetId,
    'title': title,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    if (origin != null) 'origin': origin!.toJson(),
  };

  /// Неизвестный тип не должен ронять список после обновления клиента или
  /// отката сервера. Такое действие просто не показывается.
  static ActionUndoKind _kindFrom(Object? raw) {
    if (raw is String) {
      for (final kind in ActionUndoKind.values) {
        if (kind.name == raw) return kind;
      }
    }
    return ActionUndoKind.settingChange;
  }

  @override
  List<Object?> get props => [
    id,
    kind,
    targetId,
    title,
    createdAt,
    expiresAt,
    origin,
  ];
}
