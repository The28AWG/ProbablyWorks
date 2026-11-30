import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/core/db/app_database.dart';

/// Запись журнала вместе со снимком для отмены.
///
/// Наружу отдаётся только [action], а [payload] остаётся деталью сервера:
/// клиент не должен уметь собрать отмену самостоятельно.
final class ActionJournalEntry {
  const ActionJournalEntry({
    required this.action,
    required this.payload,
    this.undoneAt,
    this.undoneBy,
  });

  final ActionUndo action;
  final Map<String, dynamic> payload;
  final DateTime? undoneAt;
  final ActionOrigin? undoneBy;

  bool isExpiredAt(DateTime now) => action.isExpiredAt(now);
  bool get isUndone => undoneAt != null;
}

/// Хранилище короткого журнала действий.
///
/// Строки переживают перезапуск: удалённый чат нельзя вернуть, если его
/// мягкое удаление и снимок для отмены жили только в памяти. Истёкшие записи
/// удаляет [ActionUndoService]; репозиторий только хранит и фильтрует их.
@lazySingleton
class ActionJournalRepository {
  ActionJournalRepository(this._db);

  final AppDatabase _db;

  $ActionJournalEntriesTable get _table => _db.actionJournalEntries;

  /// Добавляет запись и снимает прежние действия с той же целью.
  ///
  /// Второе изменение того же объекта за окно заменяет первое: иначе отмена
  /// старого снимка затёрла бы более свежее значение. Снимок удаления чата не
  /// заменяется: очистка дерева идемпотентна, а пометка прежнего снимка
  /// отменённым оставила бы скрытый чат без очистки после окна.
  Future<void> record(ActionJournalEntry entry) => _db.transaction(() async {
    if (entry.action.kind != ActionUndoKind.chatDelete) {
      await (_db.delete(_table)..where(
            (t) =>
                t.kind.equals(entry.action.kind.name) &
                t.targetId.equals(entry.action.targetId) &
                t.undoneAt.isNull(),
          ))
          .go();
    }
    await _db
        .into(_table)
        .insertOnConflictUpdate(
          ActionJournalEntriesCompanion.insert(
            id: entry.action.id,
            kind: entry.action.kind.name,
            targetId: Value(entry.action.targetId),
            title: Value(entry.action.title),
            payload: Value(jsonEncode(entry.payload)),
            origin: Value(
              entry.action.origin == null
                  ? null
                  : jsonEncode(entry.action.origin!.toJson()),
            ),
            createdAt: entry.action.createdAt,
            expiresAt: entry.action.expiresAt,
            undoneAt: Value(entry.undoneAt),
            undoneBy: Value(
              entry.undoneBy == null
                  ? null
                  : jsonEncode(entry.undoneBy!.toJson()),
            ),
          ),
        );
  });

  /// Действия, которые ещё можно отменить. Свежие сверху.
  Future<List<ActionJournalEntry>> pending(DateTime now) async {
    final rows =
        await (_db.select(_table)
              ..where(
                (t) => t.undoneAt.isNull() & t.expiresAt.isBiggerThanValue(now),
              )
              ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]))
            .get();
    return [for (final row in rows) _entry(row)];
  }

  /// Запись по id, включая уже отменённую: повторная отмена должна получить
  /// понятный отказ, а не «действие не найдено».
  Future<ActionJournalEntry?> byId(String id) async {
    final row = await (_db.select(
      _table,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    return row == null ? null : _entry(row);
  }

  /// Истёкшие записи, которые ещё не отменены.
  ///
  /// По ним сервис завершает мягкое удаление чата и удаляет саму запись.
  Future<List<ActionJournalEntry>> expired(DateTime now) async {
    final rows =
        await (_db.select(_table)..where(
              (t) =>
                  t.undoneAt.isNull() & t.expiresAt.isSmallerOrEqualValue(now),
            ))
            .get();
    return [for (final row in rows) _entry(row)];
  }

  /// Удаляет уже отменённые записи после истечения окна.
  ///
  /// Повторная отмена после окна и так получает `410`, поэтому хранить
  /// строку дольше срока незачем: иначе таблица росла бы с каждой настройкой.
  Future<int> deleteFinished(DateTime now) =>
      (_db.delete(_table)..where(
            (t) =>
                t.undoneAt.isNotNull() & t.expiresAt.isSmallerOrEqualValue(now),
          ))
          .go();

  /// Помечает действие отменённым. Повторная отмена уже отменённого —
  /// безопасный no-op, чтобы запоздавший запрос не ломал экран.
  Future<void> markUndone(
    String id, {
    required DateTime at,
    ActionOrigin? origin,
  }) async {
    await (_db.update(_table)..where((t) => t.id.equals(id))).write(
      ActionJournalEntriesCompanion(
        undoneAt: Value(at),
        undoneBy: Value(origin == null ? null : jsonEncode(origin.toJson())),
      ),
    );
  }

  /// Удаляет запись после физической очистки цели.
  Future<void> delete(String id) =>
      (_db.delete(_table)..where((t) => t.id.equals(id))).go();

  ActionJournalEntry _entry(ActionJournalRow row) {
    final origin = _origin(row.origin);
    return ActionJournalEntry(
      action: ActionUndo(
        id: row.id,
        kind:
            ActionUndoKind.values.asNameMap()[row.kind] ??
            ActionUndoKind.settingChange,
        targetId: row.targetId,
        title: row.title,
        createdAt: row.createdAt,
        expiresAt: row.expiresAt,
        origin: origin,
      ),
      payload: _payload(row.payload),
      undoneAt: row.undoneAt,
      undoneBy: _origin(row.undoneBy),
    );
  }

  static Map<String, dynamic> _payload(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } on FormatException {
      // Повреждённый payload не должен ронять список действий. Такая запись
      // не отменяется, а истекает вместе с остальными.
    }
    return const {};
  }

  static ActionOrigin? _origin(String? raw) {
    if (raw == null) return null;
    try {
      return ActionOrigin.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }
}
