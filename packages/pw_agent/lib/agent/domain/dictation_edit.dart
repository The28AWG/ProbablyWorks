/// Правка черновика голосом.
///
/// Клиент хранит текущий черновик и историю решений, агент применяет новую
/// фразу к этому черновику и возвращает готовый текст. Модель не может
/// вернуть текст напрямую: единственный способ изменить черновик — инструмент
/// `apply_patch`, как и у памяти проекта.
library;

import 'package:equatable/equatable.dart';

/// Что означает произнесённая фраза для черновика.
enum DictationEditKind {
  /// Новая диктовка: текст добавляется к черновику.
  dictate,

  /// Команда правки: фраза меняет уже существующий текст.
  edit,

  /// Возврат к предыдущей принятой версии.
  undo,

  /// Повтор отменённой правки.
  redo,

  /// Фраза ничего не изменила.
  noop,
}

/// Состояние решения в истории.
///
/// Отменённые решения остаются в истории: следующая фраза может ссылаться на
/// них («нет, верни как было») и модель должна видеть, что именно отменили.
enum DictationEditStatus { applied, undone }

/// Одно решение редактора диктовки.
class DictationDecision extends Equatable {
  const DictationDecision({
    required this.id,
    required this.rawText,
    required this.kind,
    required this.status,
    required this.createdAt,
    this.summary = '',
  });

  /// Разбирает решение из JSON. Некорректные обязательные поля и неизвестные
  /// значения `kind`/`status` — ошибка формата: молчаливая подстановка
  /// изменила бы историю.
  factory DictationDecision.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final rawText = json['rawText'];
    final createdAt = json['createdAt'];
    final kind = DictationEditKind.values.asNameMap()['${json['kind']}'];
    final status = DictationEditStatus.values.asNameMap()['${json['status']}'];
    if (id is! String ||
        rawText is! String ||
        createdAt is! String ||
        kind == null ||
        status == null) {
      throw const FormatException('invalid dictation decision');
    }
    final parsed = DateTime.tryParse(createdAt);
    if (parsed == null) {
      throw const FormatException('invalid dictation decision timestamp');
    }
    return DictationDecision(
      id: id,
      rawText: rawText,
      kind: kind,
      status: status,
      createdAt: parsed,
      summary: json['summary'] is String ? json['summary'] as String : '',
    );
  }

  final String id;

  /// Сырой текст распознавания до нормализации.
  final String rawText;

  final DictationEditKind kind;
  final DictationEditStatus status;
  final DateTime createdAt;

  /// Короткое пояснение модели для пользователя и следующего прохода.
  ///
  /// Например, «Добавлено: как дела» или «Исправлено: летняя пора».
  final String summary;

  DictationDecision copyWith({
    String? id,
    String? rawText,
    DictationEditKind? kind,
    DictationEditStatus? status,
    DateTime? createdAt,
    String? summary,
  }) => DictationDecision(
    id: id ?? this.id,
    rawText: rawText ?? this.rawText,
    kind: kind ?? this.kind,
    status: status ?? this.status,
    createdAt: createdAt ?? this.createdAt,
    summary: summary ?? this.summary,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'rawText': rawText,
    'kind': kind.name,
    'status': status.name,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'summary': summary,
  };

  @override
  List<Object?> get props => [id, rawText, kind, status, createdAt, summary];
}

/// Запрос на применение новой фразы к черновику.
class DictationEditRequest extends Equatable {
  const DictationEditRequest({
    required this.text,
    required this.transcript,
    this.decisions = const [],
    this.previousText,
  });

  factory DictationEditRequest.fromJson(Map<String, dynamic> json) {
    final text = json['text'];
    final transcript = json['transcript'];
    final decisions = json['decisions'];
    if (text is! String || transcript is! String) {
      throw const FormatException('text and transcript are required');
    }
    if (decisions != null && decisions is! List) {
      throw const FormatException('decisions must be an array');
    }
    final previousText = json['previousText'];
    if (previousText != null && previousText is! String) {
      throw const FormatException('previousText must be a string');
    }
    return DictationEditRequest(
      text: text,
      transcript: transcript,
      decisions: [
        for (final decision in decisions as List? ?? const [])
          if (decision is Map)
            DictationDecision.fromJson(Map<String, dynamic>.from(decision))
          else
            throw const FormatException('invalid dictation decision'),
      ],
      previousText: previousText as String?,
    );
  }

  /// Текущий текст поля ввода целиком.
  final String text;

  /// Сырой текст новой фразы из распознавания речи.
  final String transcript;

  /// Последние решения, включая отменённые. Новые в конце.
  final List<DictationDecision> decisions;

  /// Текст перед последней принятой правкой. Нужен для голосового «верни
  /// предыдущий вариант», если клиент не перехватил команду сам.
  final String? previousText;

  Map<String, Object?> toJson() => {
    'text': text,
    'transcript': transcript,
    'decisions': [for (final decision in decisions) decision.toJson()],
    'previousText': previousText,
  };

  @override
  List<Object?> get props => [text, transcript, decisions, previousText];
}

/// Результат редактора: готовый черновик и запись о решении.
class DictationEditResult extends Equatable {
  const DictationEditResult({
    required this.text,
    required this.changed,
    required this.decision,
  });

  factory DictationEditResult.fromJson(Map<String, dynamic> json) {
    final text = json['text'];
    final changed = json['changed'];
    final decision = json['decision'];
    if (text is! String || changed is! bool || decision is! Map) {
      throw const FormatException('invalid dictation edit result');
    }
    return DictationEditResult(
      text: text,
      changed: changed,
      decision: DictationDecision.fromJson(Map<String, dynamic>.from(decision)),
    );
  }

  /// Новый текст черновика. При [changed] = false это исходный текст.
  final String text;

  /// Изменился ли текст. Решение при этом всё равно возвращается: модель
  /// могла распознать команду, которая уже выполнена, или осознанно ничего
  /// не менять.
  final bool changed;

  final DictationDecision decision;

  Map<String, Object?> toJson() => {
    'text': text,
    'changed': changed,
    'decision': decision.toJson(),
  };

  @override
  List<Object?> get props => [text, changed, decision];
}

/// Общие пределы редактора диктовки.
///
/// Клиент и агент проверяют их до обращения к модели, чтобы заведомо
/// отклоняемый запрос не тратил раунд. [maxDecisions] применяет только агент:
/// это размер контекста подсказки, а не всего запроса.
abstract final class DictationEditLimits {
  const DictationEditLimits._();

  /// Черновик целиком передаётся модели, поэтому у него есть предел.
  static const maxTextChars = 20000;

  /// Одна фраза не должна раздувать запрос.
  static const maxTranscriptChars = 4000;

  /// Сколько последних решений попадает в контекст модели.
  static const maxDecisions = 12;
}
