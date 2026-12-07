/// Сессия голосовой правки черновика.
///
/// Живёт на клиенте: именно экран владеет текстом поля ввода и знает, что
/// пользователь видел до правки. Агент получает снимок и возвращает новое
/// решение, поэтому сессия переживает смену модели и работает с удалённым
/// агентом.
library;

import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:uuid/uuid.dart';

/// Текст до правки и id решения, которое привело к текущему тексту.
class _Snapshot {
  const _Snapshot({required this.text, required this.decisionId});

  final String text;
  final String decisionId;
}

/// Принятые версии черновика и история решений.
///
/// Отмена и повтор детерминированы: короткие команды «отмени» и «верни
/// обратно» не должны зависеть от ответа модели. Естественные формулировки
/// вроде «нет, это была летняя пора» уходят в редактор, который видит эту же
/// историю, включая отменённые решения.
class DictationDraftSession {
  DictationDraftSession._(this.text, this.decisions, this._undo, this._redo);

  /// Начинает сессию с готового текста поля ввода.
  factory DictationDraftSession.start(String text) =>
      DictationDraftSession._(text, const [], const [], const []);

  final String text;
  final List<DictationDecision> decisions;
  final List<_Snapshot> _undo;
  final List<_Snapshot> _redo;

  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  /// Текст до последней принятой правки. Null — правок ещё не было.
  String? get previousText => _undo.isEmpty ? null : _undo.last.text;

  /// Переезжает на текст, изменённый не решениями этой сессии.
  ///
  /// Так приходит правка с другого устройства по CRDT или ручной ввод во
  /// время диктовки. История отмены и повтора хранит полные снимки поля:
  /// после внешней правки они описывают уже другой текст, поэтому очищаются.
  /// Иначе «отмени» вернуло бы версию без чужих символов. Решения остаются,
  /// чтобы следующая фраза видела, что уже было сделано.
  DictationDraftSession rebased(String text) =>
      DictationDraftSession._(text, decisions, const [], const []);

  /// Записывает результат редактора и делает его текущей версией.
  ///
  /// Решение без изменения текста не добавляет шаг отмены и не сбрасывает
  /// повтор: пользователь мог сказать «эээ», это не новая правка.
  DictationDraftSession record(DictationEditResult result) {
    final decision = result.decision;
    if (!result.changed || result.text == text) {
      return DictationDraftSession._(
        text,
        [...decisions, decision],
        _undo,
        _redo,
      );
    }
    return DictationDraftSession._(
      result.text,
      [...decisions, decision],
      [..._undo, _Snapshot(text: text, decisionId: decision.id)],
      const [],
    );
  }

  /// Возвращает предыдущую версию. Null — отменять нечего.
  ///
  /// Отменённое решение остаётся в истории со статусом
  /// [DictationEditStatus.undone]: следующая фраза может на него сослаться.
  DictationDraftSession? undo(String rawText) {
    if (_undo.isEmpty) return null;
    final entry = _undo.last;
    return DictationDraftSession._(
      entry.text,
      [
        for (final decision in decisions)
          if (decision.id == entry.decisionId)
            decision.copyWith(status: DictationEditStatus.undone)
          else
            decision,
        _commandDecision(rawText: rawText, kind: DictationEditKind.undo),
      ],
      _undo.sublist(0, _undo.length - 1),
      [..._redo, _Snapshot(text: text, decisionId: entry.decisionId)],
    );
  }

  /// Повторяет последнюю отменённую правку. Null — повторять нечего.
  DictationDraftSession? redo(String rawText) {
    if (_redo.isEmpty) return null;
    final entry = _redo.last;
    return DictationDraftSession._(
      entry.text,
      [
        for (final decision in decisions)
          if (decision.id == entry.decisionId)
            decision.copyWith(status: DictationEditStatus.applied)
          else
            decision,
        _commandDecision(rawText: rawText, kind: DictationEditKind.redo),
      ],
      [..._undo, _Snapshot(text: text, decisionId: entry.decisionId)],
      _redo.sublist(0, _redo.length - 1),
    );
  }

  static DictationDecision _commandDecision({
    required String rawText,
    required DictationEditKind kind,
  }) => DictationDecision(
    id: const Uuid().v4(),
    rawText: rawText,
    kind: kind,
    status: DictationEditStatus.applied,
    createdAt: DateTime.now().toUtc(),
  );
}
