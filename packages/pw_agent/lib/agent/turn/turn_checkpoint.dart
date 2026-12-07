import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';

/// Состояние сохранённого хода.
///
/// [running] означает, что процесс ещё работает или был убит без возможности
/// записать финал. После старта демона такое состояние превращается в
/// [interrupted]: ход больше не выполняется, но его можно продолжить.
enum TurnCheckpointStatus {
  running,
  paused,
  interrupted;

  static TurnCheckpointStatus fromStorage(String value) {
    for (final status in values) {
      if (status.name == value) return status;
    }
    // Неизвестное значение читается как прерванный ход: лучше предложить
    // продолжить, чем молча потерять незавершённую работу.
    return TurnCheckpointStatus.interrupted;
  }
}

/// Сохранённый чекпоинт хода.
///
/// Запись одна на чат: одновременно идёт не больше одного хода. В ней лежит
/// всё, что нельзя восстановить из сообщений: очередь, ожидающие карточки,
/// шаг и подпись источника. Чекпоинт не является вторым источником истины:
/// результат хода всё равно остаётся в сообщениях и запусках инструментов.
final class TurnCheckpoint {
  const TurnCheckpoint({
    required this.chatId,
    required this.startedAt,
    required this.updatedAt,
    this.turnId,
    this.status = TurnCheckpointStatus.running,
    this.step = 0,
    this.currentToolName,
    this.queue = const [],
    this.pendingRunIds = const [],
    this.interruptedAt,
    this.interruption,
    this.origin,
    this.writeAhead = true,
  });

  final String chatId;

  /// Пользовательское сообщение, которым открыт ход.
  final String? turnId;
  final TurnCheckpointStatus status;

  /// Сколько шагов модели уже завершено. Нужен для подписи и диагностики.
  final int step;

  /// Инструмент, который выполнялся или ждал решения в момент чекпоинта.
  final String? currentToolName;

  /// Очередь, ещё не влитая в историю.
  final List<QueuedPrompt> queue;

  /// Запуски, которые ждут ответа пользователя (подтверждение или вопрос).
  final List<String> pendingRunIds;

  final DateTime? interruptedAt;

  /// Причина прерывания для интерфейса. Техническая строка, не перевод.
  final String? interruption;

  /// Устройство, с которого запустили или поставили ход на паузу.
  final ActionOrigin? origin;

  /// Все ли вызовы этого хода попадали в журнал намерений.
  ///
  /// false бывает только у чекпоинта, созданного из старой незавершённой
  /// ленты при обновлении: доказать, что опасный вызов не успел начаться,
  /// нельзя, поэтому такой вызов не повторяется автоматически.
  final bool writeAhead;

  /// Когда ход начался и когда чекпоинт последний раз менялся.
  final DateTime startedAt;
  final DateTime updatedAt;

  bool get canContinue => status != TurnCheckpointStatus.running;

  TurnCheckpoint copyWith({
    String? chatId,
    String? turnId,
    TurnCheckpointStatus? status,
    int? step,
    String? currentToolName,
    bool clearCurrentToolName = false,
    List<QueuedPrompt>? queue,
    List<String>? pendingRunIds,
    DateTime? interruptedAt,
    bool clearInterruptedAt = false,
    String? interruption,
    bool clearInterruption = false,
    ActionOrigin? origin,
    bool clearOrigin = false,
    bool? writeAhead,
    DateTime? startedAt,
    DateTime? updatedAt,
  }) => TurnCheckpoint(
    chatId: chatId ?? this.chatId,
    turnId: turnId ?? this.turnId,
    status: status ?? this.status,
    step: step ?? this.step,
    currentToolName: clearCurrentToolName
        ? null
        : currentToolName ?? this.currentToolName,
    queue: queue ?? this.queue,
    pendingRunIds: pendingRunIds ?? this.pendingRunIds,
    interruptedAt: clearInterruptedAt
        ? null
        : interruptedAt ?? this.interruptedAt,
    interruption: clearInterruption ? null : interruption ?? this.interruption,
    origin: clearOrigin ? null : origin ?? this.origin,
    writeAhead: writeAhead ?? this.writeAhead,
    startedAt: startedAt ?? this.startedAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

/// Короткое описание прерванного хода для экрана.
///
/// Отдельно от [TurnCheckpoint], потому что клиенту не нужна очередь целиком
/// и не нужны подробности интентов. Счётчики берутся из запусков и очереди на
/// момент чтения, а не из старых полей чекпоинта.
final class TurnRecovery {
  const TurnRecovery({
    required this.chatId,
    required this.status,
    required this.step,
    required this.queueLength,
    required this.pendingApprovals,
    required this.pendingQuestions,
    this.turnId,
    this.currentToolName,
    this.interruptedAt,
    this.interruption,
    this.origin,
  });

  final String chatId;
  final TurnCheckpointStatus status;
  final String? turnId;
  final int step;
  final String? currentToolName;
  final int queueLength;
  final int pendingApprovals;
  final int pendingQuestions;
  final DateTime? interruptedAt;
  final String? interruption;
  final ActionOrigin? origin;

  bool get isInterrupted => status == TurnCheckpointStatus.interrupted;
  bool get isPaused => status == TurnCheckpointStatus.paused;

  /// Строка для сравнения снимков в UI. Объект пересоздаётся на каждый
  /// снимок, поэтому обычное равенство заставило бы экран перерисовываться.
  String get signature => [
    chatId,
    status.name,
    turnId ?? '',
    step,
    currentToolName ?? '',
    queueLength,
    pendingApprovals,
    pendingQuestions,
    interruptedAt?.toUtc().toIso8601String() ?? '',
    interruption ?? '',
  ].join('\u001f');

  Map<String, Object?> toJson() => {
    'chatId': chatId,
    'status': status.name,
    if (turnId != null) 'turnId': turnId,
    'step': step,
    if (currentToolName != null) 'currentToolName': currentToolName,
    'queueLength': queueLength,
    'pendingApprovals': pendingApprovals,
    'pendingQuestions': pendingQuestions,
    if (interruptedAt != null)
      'interruptedAt': interruptedAt!.toUtc().toIso8601String(),
    if (interruption != null) 'interruption': interruption,
    if (origin != null) 'origin': origin!.toJson(),
  };

  /// Разбирает снимок восстановления из HTTP/SSE. Неизвестное состояние
  /// считается прерванным: старый сервер такого поля не присылает вовсе.
  static TurnRecovery? fromJson(Object? value) {
    if (value is! Map) return null;
    final json = Map<String, dynamic>.from(value);
    final chatId = json['chatId'];
    if (chatId is! String || chatId.isEmpty) return null;
    final status = TurnCheckpointStatus.fromStorage(
      json['status'] is String ? json['status'] as String : '',
    );
    final at = json['interruptedAt'];
    return TurnRecovery(
      chatId: chatId,
      status: status,
      turnId: json['turnId'] is String ? json['turnId'] as String : null,
      step: json['step'] is num ? (json['step'] as num).toInt() : 0,
      currentToolName: json['currentToolName'] is String
          ? json['currentToolName'] as String
          : null,
      queueLength: json['queueLength'] is num
          ? (json['queueLength'] as num).toInt()
          : 0,
      pendingApprovals: json['pendingApprovals'] is num
          ? (json['pendingApprovals'] as num).toInt()
          : 0,
      pendingQuestions: json['pendingQuestions'] is num
          ? (json['pendingQuestions'] as num).toInt()
          : 0,
      interruptedAt: at is String ? DateTime.tryParse(at) : null,
      interruption: json['interruption'] is String
          ? json['interruption'] as String
          : null,
      origin: ActionOrigin.fromJson(json['origin']),
    );
  }
}

/// Состояние записи намерения инструмента.
///
/// [pending] — вызов записан до старта. [running] — выполнение началось, но
/// результата ещё нет. [done] — результат известен и переживёт падение.
/// [skipped] — вызов сознательно не выполнялся.
enum TurnToolIntentStatus {
  pending,
  running,
  done,
  skipped;

  static TurnToolIntentStatus fromStorage(String value) {
    for (final status in values) {
      if (status.name == value) return status;
    }
    // Неизвестная запись не должна выглядеть завершённой: продолжение
    // увидит её как начатую и не повторит опасный вызов.
    return TurnToolIntentStatus.running;
  }
}

/// Write-ahead запись одного вызова инструмента.
///
/// Строка появляется до выполнения и обновляется после него. Этого достаточно
/// для восстановления: завершённый результат можно дописать в ленту без
/// повторного вызова, а начатый опасный вызов остаётся недоказанным и требует
/// нового решения пользователя.
final class TurnToolIntent {
  const TurnToolIntent({
    required this.chatId,
    required this.turnId,
    required this.callId,
    required this.toolName,
    required this.status,
    required this.destructive,
    required this.createdAt,
    required this.updatedAt,
    this.runId,
    this.resultText,
    this.resultError = false,
    this.resultFinish = false,
  });

  final String chatId;
  final String turnId;
  final String callId;
  final String toolName;
  final TurnToolIntentStatus status;

  /// Вызов мог изменить Host, настройки или отложенные задачи.
  final bool destructive;

  final String? runId;

  /// Результат вызова уже очищен от секретов: он может попасть в ленту после
  /// падения демона без повторного выполнения инструмента.
  final String? resultText;
  final bool resultError;
  final bool resultFinish;
  final DateTime createdAt;
  final DateTime updatedAt;

  TurnToolIntent copyWith({
    String? chatId,
    String? turnId,
    String? callId,
    String? toolName,
    TurnToolIntentStatus? status,
    bool? destructive,
    String? runId,
    String? resultText,
    bool? resultError,
    bool? resultFinish,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) => TurnToolIntent(
    chatId: chatId ?? this.chatId,
    turnId: turnId ?? this.turnId,
    callId: callId ?? this.callId,
    toolName: toolName ?? this.toolName,
    status: status ?? this.status,
    destructive: destructive ?? this.destructive,
    runId: runId ?? this.runId,
    resultText: resultText ?? this.resultText,
    resultError: resultError ?? this.resultError,
    resultFinish: resultFinish ?? this.resultFinish,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}
