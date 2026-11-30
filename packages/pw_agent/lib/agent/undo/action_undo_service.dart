import 'dart:async';
import 'dart:convert';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/cleanup/chat_deletion_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/action_journal_repository.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/util/char_substring.dart';
import 'package:uuid/uuid.dart';

/// Часы сервиса undo. Вынесены в typedef: injectable не разбирает
/// функциональные типы в параметрах конструктора.
typedef UndoClock = DateTime Function();

/// Хост, умеющий вернуть элемент в очередь чата.
///
/// Отдельный интерфейс, а не прямая зависимость от `AgentHub`: отмену можно
/// проверить без сборки всего агента, а сервис не обрастает методами хаба.
abstract interface class QueuedPromptRestoreHost {
  /// Возвращает элемент на место. False — чат исчез или элемент уже есть.
  Future<bool> restoreQueuedPrompt(
    String chatId,
    QueuedPrompt item, {
    int? position,
  });
}

/// Журнал обратимых действий и их отмена.
///
/// Сервис хранит только короткоживущие снимки. После окна запись удаляется, а
/// мягко удалённый чат физически очищается. Отмена работает с любого экрана:
/// действие адресуется устойчивым id журнала, а не объектом в памяти клиента.
@lazySingleton
class ActionUndoService {
  ActionUndoService(
    this._journal,
    this._chats,
    this._settings,
    this._deletion,
    this._queueHost,
  );

  static const _uuid = Uuid();

  final ActionJournalRepository _journal;
  final ChatRepository _chats;
  final SettingsRepository _settings;
  final ChatDeletionService _deletion;
  final QueuedPromptRestoreHost _queueHost;
  UndoClock _now = DateTime.now;
  final _changes = StreamController<List<ActionUndo>>.broadcast();
  final _running = <String>{};

  /// Таймеры очистки истёкших окон.
  ///
  /// Нужны, чтобы «удалённый» чат освобождал файлы и место без следующего
  /// открытия журнала: у демона без подключённых окон другого повода не будет.
  final _sweepTimers = <Timer>{};

  /// Подменяет часы в тестах. В рабочем коде используется системное время.
  void overrideClock(UndoClock clock) => _now = clock;

  /// Снимки списка доступных отмен. Свежие сверху.
  Stream<List<ActionUndo>> get changes => _changes.stream;

  /// Обратимые действия, которые ещё можно отменить.
  ///
  /// Перед чтением истёкшие записи завершаются: так мягко удалённый чат не
  /// остаётся в базе навсегда, даже если окно закрыли и больше ничего не
  /// делали.
  Future<List<ActionUndo>> pending() async {
    await sweepExpired();
    return _pending(_now().toUtc());
  }

  Future<List<ActionUndo>> _pending(DateTime now) async {
    final entries = await _journal.pending(now);
    return [for (final entry in entries) entry.action];
  }

  /// Завершает истёкшие окна: физически удаляет чаты и чистит журнал.
  ///
  /// Ошибка очистки не отменяет остальные записи: одна проблема с файлами не
  /// должна оставлять в журнале все действия. Повторная попытка будет на
  /// следующем обращении или по таймеру.
  Future<void> sweepExpired() async {
    final now = _now().toUtc();
    var changed = false;
    final expired = await _journal.expired(now);
    for (final entry in expired) {
      if (entry.action.kind != ActionUndoKind.chatDelete) {
        await _journal.delete(entry.action.id);
        changed = true;
        continue;
      }
      final roots = [
        for (final id in entry.payload['roots'] as List? ?? const [])
          if (id is String) id,
      ];
      try {
        for (final root in roots) {
          await _deletion.purge(root);
        }
        await _journal.delete(entry.action.id);
        changed = true;
      } on Object catch (error, stack) {
        AppLog.root.warning(
          'cannot purge soft-deleted chat ${entry.action.targetId}',
          error,
          stack,
        );
      }
    }
    // Отменённые записи живут только окно: после него повторная отмена всё
    // равно получает 410, а таблица не должна расти с каждой настройкой.
    if (await _journal.deleteFinished(now) > 0) changed = true;
    if (changed) await _emit();
  }

  /// Мягко удаляет чат и записывает снимок одной транзакцией.
  ///
  /// Иначе падение между скрытием и записью оставило бы чат скрытым без
  /// снимка: его нечем вернуть и нечему очистить. Побочные эффекты
  /// ([ChatDeletionService.afterSoftDelete]) выполняются после коммита, чтобы
  /// остановка хода не держала транзакцию базы.
  Future<List<String>> softDeleteChat(
    String chatId, {
    required String title,
    ActionOrigin? origin,
  }) async {
    final at = _now().toUtc();
    final action = ActionUndo(
      id: _uuid.v4(),
      kind: ActionUndoKind.chatDelete,
      targetId: chatId,
      title: _clip(title),
      createdAt: at,
      expiresAt: at.add(actionUndoWindow),
      origin: origin,
    );
    late final List<String> marked;
    await _chats.transaction(() async {
      marked = await _deletion.markDeleted(chatId, at: at);
      if (marked.isEmpty) return;
      await _journal.record(
        ActionJournalEntry(
          action: action,
          payload: {
            'roots': [chatId],
            'chatIds': marked,
          },
        ),
      );
    });
    await _deletion.afterSoftDelete(chatId, marked);
    if (marked.isEmpty) return const [];
    _scheduleSweep(action);
    await _emit();
    return marked;
  }

  /// Запоминает мягкое удаление чата.
  ///
  /// [markedIds] — только строки, скрытые этим действием. Ранее удалённые
  /// потомки не входят: их окно принадлежит другому действию.
  Future<ActionUndo?> recordChatDelete({
    required String rootId,
    required List<String> markedIds,
    required String title,
    ActionOrigin? origin,
  }) async {
    if (markedIds.isEmpty) return null;
    return _record(
      kind: ActionUndoKind.chatDelete,
      targetId: rootId,
      title: title,
      payload: {
        'roots': [rootId],
        'chatIds': markedIds,
      },
      origin: origin,
    );
  }

  /// Запоминает вынутый элемент очереди вместе с его позицией.
  Future<ActionUndo?> recordQueueRemove({
    required String chatId,
    required QueuedPrompt item,
    required int position,
    ActionOrigin? origin,
  }) async {
    if (item.id.isEmpty) return null;
    return _record(
      kind: ActionUndoKind.queueRemove,
      targetId: '$chatId:${item.id}',
      title: item.text,
      payload: {'chatId': chatId, 'position': position, 'item': item.toJson()},
      origin: origin,
    );
  }

  /// Запоминает скрытое проблемное завершение хода.
  Future<ActionUndo?> recordAttentionDismiss({
    required String chatId,
    required String title,
    required ChatAttentionRecord record,
    ActionOrigin? origin,
  }) => _record(
    kind: ActionUndoKind.attentionDismiss,
    targetId: chatId,
    title: title,
    payload: {
      'chatId': chatId,
      'turn': record.turn.name,
      'occurredAt': record.occurredAt.toUtc().toIso8601String(),
    },
    origin: origin,
  );

  /// Запоминает прежнее значение настроек.
  ///
  /// [targetId] — ключ настройки или служебное имя составного раздела. В
  /// payload кладётся готовый к JSON снимок, а не ссылка на объект: значение
  /// могло быть изменено позже другим экраном.
  Future<ActionUndo?> recordSettingChange({
    required String targetId,
    required Map<String, Object?> previous,
    ActionOrigin? origin,
  }) => _record(
    kind: ActionUndoKind.settingChange,
    targetId: targetId,
    title: targetId,
    payload: {'previous': previous},
    origin: origin,
  );

  Future<ActionUndo> _record({
    required ActionUndoKind kind,
    required String targetId,
    required String title,
    required Map<String, Object?> payload,
    ActionOrigin? origin,
  }) async {
    await sweepExpired();
    final entry = _entry(
      kind: kind,
      targetId: targetId,
      title: title,
      payload: payload,
      origin: origin,
      now: _now().toUtc(),
    );
    await _journal.record(entry);
    _scheduleSweep(entry.action);
    await _emit();
    return entry.action;
  }

  /// Собирает запись журнала с общим сроком окна.
  ActionJournalEntry _entry({
    required ActionUndoKind kind,
    required String targetId,
    required String title,
    required Map<String, Object?> payload,
    required DateTime now,
    ActionOrigin? origin,
  }) => ActionJournalEntry(
    action: ActionUndo(
      id: _uuid.v4(),
      kind: kind,
      targetId: targetId,
      title: _clip(title),
      createdAt: now,
      expiresAt: now.add(actionUndoWindow),
      origin: origin,
    ),
    payload: Map<String, dynamic>.from(payload),
  );

  /// Планирует очистку истёкшего окна.
  ///
  /// Таймер не заменяет проверку при чтении журнала: процесс мог быть
  /// выключен всё окно, и тогда уборку сделает запуск.
  void _scheduleSweep(ActionUndo action) {
    final delay =
        action.expiresAt.difference(_now().toUtc()) +
        const Duration(seconds: 1);
    late final Timer timer;
    timer = Timer(delay.isNegative ? Duration.zero : delay, () {
      _sweepTimers.remove(timer);
      unawaited(_sweepQuietly());
    });
    _sweepTimers.add(timer);
  }

  Future<void> _sweepQuietly() async {
    try {
      await sweepExpired();
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot sweep expired undo actions', error, stack);
    }
  }

  /// Отменяет отложенную очистку и закрывает поток снимков.
  ///
  /// В приложении сервис живёт до выхода из процесса; метод нужен тестам,
  /// чтобы таймеры окна не переживали закрытие базы.
  void dispose() {
    for (final timer in _sweepTimers) {
      timer.cancel();
    }
    _sweepTimers.clear();
    unawaited(_changes.close());
  }

  /// Отменяет действие по id и возвращает его вид.
  ///
  /// Вид нужен вызывающему, чтобы опубликовать только затронутый снимок:
  /// восстановление чата меняет список и объём данных, настройки — снимок
  /// настроек, а очередь и входящие приходят своими событиями.
  ///
  /// Повторная отмена уже отменённого действия безопасна и возвращает null.
  /// Истёкшее действие получает `410 action_expired`: объект мог быть уже
  /// физически удалён, и обещать его возврат нельзя. Отсутствующая цель —
  /// `409 action_target_missing`, а не тихий успех.
  Future<ActionUndoKind?> undo(String id, {ActionOrigin? origin}) async {
    final entry = await _journal.byId(id);
    if (entry == null) {
      throw const AgentApiException(
        404,
        'action_not_found',
        'the action is no longer available',
      );
    }
    if (entry.isUndone) return null;
    if (entry.isExpiredAt(_now().toUtc())) {
      await sweepExpired();
      throw const AgentApiException(
        410,
        'action_expired',
        'the undo window has expired',
      );
    }
    if (!_running.add(id)) return null;
    try {
      final applied = switch (entry.action.kind) {
        ActionUndoKind.chatDelete => _undoChatDelete(entry),
        ActionUndoKind.queueRemove => _undoQueueRemove(entry),
        ActionUndoKind.attentionDismiss => _undoAttentionDismiss(entry),
        ActionUndoKind.settingChange => _undoSettingChange(entry),
      };
      if (!await applied) {
        throw const AgentApiException(
          409,
          'action_target_missing',
          'the action target is no longer available',
        );
      }
      await _journal.markUndone(id, at: _now().toUtc(), origin: origin);
      await _emit();
      return entry.action.kind;
    } finally {
      _running.remove(id);
    }
  }

  Future<bool> _undoChatDelete(ActionJournalEntry entry) async {
    final ids = [
      for (final id in entry.payload['chatIds'] as List? ?? const [])
        if (id is String) id,
    ];
    final restored = await _chats.restoreChats(ids);
    return restored > 0;
  }

  Future<bool> _undoQueueRemove(ActionJournalEntry entry) async {
    final chatId = entry.payload['chatId'] as String? ?? '';
    if (await _chats.chat(chatId) == null) return false;
    final raw = entry.payload['item'];
    if (raw is! Map) return false;
    final item = QueuedPrompt.fromJson(Map<String, dynamic>.from(raw));
    final position = switch (entry.payload['position']) {
      final num value => value.toInt(),
      _ => null,
    };
    return _queueHost.restoreQueuedPrompt(chatId, item, position: position);
  }

  Future<bool> _undoAttentionDismiss(ActionJournalEntry entry) async {
    final chatId = entry.payload['chatId'] as String? ?? '';
    if (await _chats.chat(chatId) == null) return false;
    final turn = ChatAttentionTurn.fromStorage(
      entry.payload['turn'] as String? ?? '',
    );
    if (turn == null) return false;
    final occurredAt = DateTime.tryParse(
      entry.payload['occurredAt'] as String? ?? '',
    );
    if (occurredAt == null) return false;
    final current = await _chats.attentionRecord(chatId);
    // Новый проблемный ход важнее отменённого скрытия: старый снимок не
    // должен затереть его. Пользователь и так снова увидит проблему во
    // входящих, поэтому действие считается применённым.
    if (current != null && current.occurredAt.isAfter(occurredAt)) return true;
    await _chats.recordAttention(chatId, turn, occurredAt: occurredAt);
    return true;
  }

  Future<bool> _undoSettingChange(ActionJournalEntry entry) async {
    final raw = entry.payload['previous'];
    final previous = raw is Map
        ? Map<String, Object?>.from(raw)
        : const <String, Object?>{};
    // Группа ключей: выбор модели пишет id и режим рассуждения как одно
    // действие, и отмена возвращает оба значения.
    if (entry.action.targetId.startsWith(settingsKeysPrefix)) {
      final values = previous['values'];
      if (values is! Map) return false;
      for (final value in values.entries) {
        final stored = value.value;
        await _settings.write('${value.key}', stored is String ? stored : null);
      }
      return true;
    }
    switch (entry.action.targetId) {
      case _settingsStepsKey:
        await _settings.saveStepsDisplay(
          StepsDisplay(
            group: previous['group'] != false,
            expandWhileActive: previous['expandWhileActive'] != false,
            thoughts: ThoughtsVisibility.values.byName(
              '${previous['thoughts'] ?? 'all'}',
            ),
            tools: ToolsVisibility.values.byName(
              '${previous['tools'] ?? 'all'}',
            ),
          ),
        );
      case _settingsPinnedKey:
        await _settings.savePinnedModels([
          for (final id in previous['value'] as List? ?? const [])
            if (id is String) id,
        ]);
      case _settingsLimitsKey:
        await _settings.saveLimits(
          AppLimits.fromJson(jsonEncode(previous['value'] ?? const {})),
        );
      case _settingsDenylistKey:
        await _settings.saveDenylist([
          for (final pattern in previous['value'] as List? ?? const [])
            if (pattern is String) pattern,
        ]);
      case _settingsSecurityKey:
        await _settings.saveSecurityProfile(
          SecurityProfile.decode('${previous['value'] ?? '{}'}'),
        );
      default:
        final value = previous['value'];
        await _settings.write(
          entry.action.targetId,
          value is String ? value : null,
        );
    }
    return true;
  }

  /// Служебные ключи составных разделов настроек.
  ///
  /// Отдельный префикс не пересекается с настоящими ключами kv: значение
  /// нельзя случайно прочитать как настройку.
  static const settingsStepsTarget = 'settings:steps';
  static const settingsPinnedTarget = 'settings:pinned';
  static const settingsLimitsTarget = 'settings:limits';
  static const settingsDenylistTarget = 'settings:denylist';
  static const settingsSecurityTarget = 'settings:security-profile';

  /// Префикс группы ключей, изменённых одним действием.
  static const settingsKeysPrefix = 'settings:keys:';

  /// Имя цели для группы ключей.
  ///
  /// Порядок ключей не важен: повторное изменение той же группы заменяет
  /// прежний снимок, а не копит записи.
  static String settingsKeysTarget(Iterable<String> keys) {
    final sorted = [...keys]..sort();
    return '$settingsKeysPrefix${sorted.join(',')}';
  }

  static const _settingsStepsKey = settingsStepsTarget;
  static const _settingsPinnedKey = settingsPinnedTarget;
  static const _settingsLimitsKey = settingsLimitsTarget;
  static const _settingsDenylistKey = settingsDenylistTarget;
  static const _settingsSecurityKey = settingsSecurityTarget;

  Future<void> _emit() async {
    if (_changes.isClosed) return;
    try {
      _changes.add(await _pending(_now().toUtc()));
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot publish undo actions', error, stack);
    }
  }

  static String _clip(String value) {
    const limit = 160;
    final singleLine = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    return singleLine.length <= limit
        ? singleLine
        : '${charPrefix(singleLine, limit - 1)}…';
  }
}
