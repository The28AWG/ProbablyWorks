import 'package:equatable/equatable.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/util/text_clip.dart';

/// Состояние, которое пульт агента показывает строкой.
///
/// Решение пользователя важнее самого хода: агент может работать, но уже
/// стоять на карточке подтверждения, и именно она требует внимания. Поэтому
/// [waiting] идёт первым, а [queued] остаётся для чата, у которого есть только
/// отложенные сообщения.
enum AgentOverviewPhase { waiting, running, paused, queued }

/// Элемент очереди в снимке пульта.
///
/// Текст обрезан: пульт показывает, что ждёт хода, а не заменяет собой чат.
/// Полный текст и вложения открываются в обычном экране чата.
final class AgentOverviewQueueItem extends Equatable {
  const AgentOverviewQueueItem({
    required this.id,
    required this.text,
    required this.kind,
    required this.isEvent,
  });

  factory AgentOverviewQueueItem.fromPrompt(QueuedPrompt prompt) =>
      AgentOverviewQueueItem(
        id: prompt.id,
        text: TextClip.headTail(prompt.text, maxChars: 240),
        kind: prompt.kind,
        isEvent: prompt.isEvent,
      );

  final String id;
  final String text;
  final QueuedPromptKind kind;
  final bool isEvent;

  @override
  List<Object?> get props => [id, text, kind, isEvent];
}

/// Инструмент, который агент выполняет прямо сейчас.
///
/// [argsPreview] — короткий фрагмент аргументов для строки «что делает».
/// Полный вызов и вывод остаются в журнале шагов открытого чата.
final class AgentOverviewTool extends Equatable {
  const AgentOverviewTool({
    required this.runId,
    required this.name,
    required this.status,
    required this.startedAt,
    this.command,
    this.argsPreview,
  });

  factory AgentOverviewTool.fromRun(ToolRun run) => AgentOverviewTool(
    runId: run.id,
    name: run.toolName,
    status: run.status,
    startedAt: run.startedAt,
    command: run.command,
    argsPreview: run.argsJson.isEmpty
        ? null
        : TextClip.headTail(run.argsJson, maxChars: 200),
  );

  final String runId;
  final String name;
  final ToolRunStatus status;
  final DateTime startedAt;
  final String? command;
  final String? argsPreview;

  /// Инструмент уже ждёт пользователя, а не просто выполняется.
  bool get waiting =>
      status == ToolRunStatus.waitingApproval ||
      status == ToolRunStatus.waitingUser;

  @override
  List<Object?> get props => [
    runId,
    name,
    status,
    startedAt,
    command,
    argsPreview,
  ];
}

/// Один чат на пульте агента: ход, очередь, решения и расход.
///
/// Это не копия чата, а срез живого состояния. Заголовок, хост и модель
/// приходят из записи чата, остальное — из сессии, брокера карточек и
/// активных запусков инструментов.
final class AgentOverviewItem extends Equatable {
  const AgentOverviewItem({
    required this.chatId,
    required this.hostId,
    required this.title,
    required this.running,
    required this.paused,
    required this.pauseRequested,
    required this.queue,
    required this.pendingApprovals,
    required this.pendingQuestions,
    required this.pendingEditFileChanges,
    required this.updatedAt,
    this.projectId,
    this.model,
    this.activeTool,
    this.promptTokens,
    this.completionTokens,
    this.contextLength,
    this.dailyCostUsd,
    this.dailyBudgetUsd,
  });

  final String chatId;
  final String hostId;
  final String? projectId;
  final String title;
  final String? model;

  /// Идёт ли ход прямо сейчас.
  final bool running;

  /// Ход остановлен паузой и ждёт продолжения.
  final bool paused;

  /// Пауза запрошена и сработает на границе шага.
  final bool pauseRequested;

  final List<AgentOverviewQueueItem> queue;

  final int pendingApprovals;
  final int pendingQuestions;
  final int pendingEditFileChanges;

  /// Последний активный запуск инструмента, если он есть.
  final AgentOverviewTool? activeTool;

  /// Токены последнего запроса и размер окна модели. Null — данных ещё нет.
  final int? promptTokens;
  final int? completionTokens;
  final int? contextLength;

  /// Расход чата за сегодня и дневной лимит, если он задан.
  final double? dailyCostUsd;
  final double? dailyBudgetUsd;

  final DateTime updatedAt;

  /// Сколько решений ждёт пользователя в этом чате.
  int get pendingDecisions =>
      pendingApprovals + pendingQuestions + pendingEditFileChanges;

  int get queueLength => queue.length;

  /// Что показать строкой состояния. Решение пользователя важнее хода.
  ///
  /// Фоновая команда продолжает работать, когда ход уже завершился, поэтому
  /// активный инструмент тоже делает строку «выполняется».
  AgentOverviewPhase get phase {
    if (pendingDecisions > 0) return AgentOverviewPhase.waiting;
    final tool = activeTool;
    if (running || (tool != null && !tool.waiting)) {
      return AgentOverviewPhase.running;
    }
    if (paused) return AgentOverviewPhase.paused;
    return AgentOverviewPhase.queued;
  }

  @override
  List<Object?> get props => [
    chatId,
    hostId,
    projectId,
    title,
    model,
    running,
    paused,
    pauseRequested,
    queue,
    pendingApprovals,
    pendingQuestions,
    pendingEditFileChanges,
    activeTool,
    promptTokens,
    completionTokens,
    contextLength,
    dailyCostUsd,
    dailyBudgetUsd,
    updatedAt,
  ];
}

/// Полный снимок пульта агента с монотонной ревизией.
///
/// Снимок, а не дельта: активных чатов мало, а окно после обрыва SSE не должно
/// собирать состояние из пропущенных частей. Ревизия отсекает запоздавший
/// ответ HTTP, пришедший после более свежего события.
final class AgentOverview extends Equatable {
  const AgentOverview({required this.revision, required this.items});

  static const empty = AgentOverview(revision: 0, items: []);

  final int revision;
  final List<AgentOverviewItem> items;

  /// Сколько чатов выполняет ход прямо сейчас.
  int get runningCount => items.where((item) => item.running).length;

  /// Сколько чатов ждёт решения пользователя.
  int get waitingCount =>
      items.where((item) => item.pendingDecisions > 0).length;

  /// Сколько сообщений лежит в очередях всех чатов.
  int get queuedCount => items.fold(0, (sum, item) => sum + item.queueLength);

  @override
  List<Object?> get props => [revision, items];
}
