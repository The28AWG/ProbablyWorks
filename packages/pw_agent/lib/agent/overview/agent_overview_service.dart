import 'dart:async';

import 'package:logging/logging.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';

/// Живое состояние ходов, которое не хранится в базе.
///
/// Сервису пульта нельзя создавать сессии: закрытый чат с пустой очередью не
/// должен оживать только потому, что его кто-то посмотрел. [AgentHub]
/// реализует интерфейс поверх уже существующих сессий.
abstract interface class AgentOverviewLiveTurns {
  /// Чаты, у которых есть идущий или приостановленный ход либо очередь.
  Iterable<String> get activeChatIds;

  bool isRunning(String chatId);

  bool isPaused(String chatId);

  bool isPauseRequested(String chatId);

  List<QueuedPrompt> queueOf(String chatId);
}

/// Собирает пульт агента из чатов, карточек, очередей и активных запусков.
///
/// Собственной таблицы у пульта нет: иначе список чатов, входящие и пульт
/// расходились бы при каждом новом пути изменения. Снимок пересобирается по
/// событиям сессий и брокера, а тяжёлые поля (расход за день) читаются из
/// настроек только для чатов, попавших в снимок.
final class AgentOverviewService {
  AgentOverviewService(
    this._chats,
    this._settings,
    this._broker,
    this._turns, {
    required Stream<AgentEvent> events,
    this.coalesce = const Duration(milliseconds: 40),
  }) {
    _chatsSub = _chats.watchChats().listen(
      (_) => _schedule(),
      onError: _logSubscriptionError,
    );
    _eventsSub = events.listen((event) {
      // Текст ответа и снимок шага не меняют строку пульта. Остальные события
      // (ход, очередь, запуск, расход) пересобирают снимок.
      if (event is AgentTextDelta ||
          event is AgentReasoningDelta ||
          event is AgentMessageAdded ||
          event is AgentTurnSnapshot) {
        return;
      }
      _schedule();
    }, onError: _logSubscriptionError);
    _approvalSub = _broker.approvalRequests.listen(
      (_) => _schedule(),
      onError: _logSubscriptionError,
    );
    _questionSub = _broker.questions.listen(
      (_) => _schedule(),
      onError: _logSubscriptionError,
    );
    _editFilesSub = _broker.editFileChangesRequests.listen(
      (_) => _schedule(),
      onError: _logSubscriptionError,
    );
    _resolutionSub = _broker.resolutions.listen(
      (_) => _schedule(),
      onError: _logSubscriptionError,
    );
  }

  final ChatRepository _chats;
  final SettingsRepository _settings;
  final InteractionBroker _broker;
  final AgentOverviewLiveTurns _turns;

  /// Пауза склейки частых событий. В тестах можно поставить нулевую.
  final Duration coalesce;
  final _log = Logger('AgentOverviewService');
  final _changes = StreamController<AgentOverview>.broadcast();

  late final StreamSubscription<List<Chat>> _chatsSub;
  late final StreamSubscription<AgentEvent> _eventsSub;
  late final StreamSubscription<ApprovalRequest> _approvalSub;
  late final StreamSubscription<UserQuestion> _questionSub;
  late final StreamSubscription<EditFileChangesRequest> _editFilesSub;
  late final StreamSubscription<InteractionResolution> _resolutionSub;

  AgentOverview _snapshot = AgentOverview.empty;
  Future<void>? _inFlight;
  Timer? _timer;
  var _pending = false;
  var _disposed = false;

  /// Текущий снимок. Синхронный: SSE-подписчику не нужен лишний запрос.
  AgentOverview get snapshot => _snapshot;

  /// Поток новых снимков при любом значимом изменении.
  Stream<AgentOverview> get changes => _changes.stream;

  /// Читает актуальный снимок. Ожидание предыдущего пересчёта безопасно:
  /// запрос вернёт состояние не старше своего вызова.
  Future<AgentOverview> read() async {
    await _pump();
    return _snapshot;
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    await _chatsSub.cancel();
    await _eventsSub.cancel();
    await _approvalSub.cancel();
    await _questionSub.cancel();
    await _editFilesSub.cancel();
    await _resolutionSub.cancel();
    await _changes.close();
  }

  /// Склеивает частые события в один пересчёт. Один шаг модели присылает
  /// несколько событий подряд, а пульт должен обновляться кадром, а не на
  /// каждое из них.
  void _schedule() {
    if (_disposed) return;
    _timer ??= Timer(coalesce, () {
      _timer = null;
      unawaited(_pump());
    });
  }

  Future<void> _pump() {
    final current = _inFlight;
    if (current != null) {
      _pending = true;
      return current;
    }
    final future = _runLoop();
    _inFlight = future;
    return future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    });
  }

  Future<void> _runLoop() async {
    do {
      _pending = false;
      await _build();
    } while (_pending && !_disposed);
  }

  Future<void> _build() async {
    if (_disposed) return;
    try {
      await _buildSnapshot();
    } on Object catch (error, stack) {
      // Пересчёт мог быть запланирован прямо перед закрытием базы. Пульт не
      // должен ронять приложение: следующий запрос или событие попробует снова.
      _log.warning('overview rebuild failed', error, stack);
    }
  }

  Future<void> _buildSnapshot() async {
    // Читаем список при каждом пересчёте, а не берём последнее событие
    // `watchChats`: между сохранением чата и доставкой события снимок успел бы
    // показать пустой пульт. Скрытые чаты субагентов сюда не входят.
    final chats = [
      for (final chat in await _chats.allChats())
        if (chat.kind == ChatKind.main) chat,
    ];
    if (_disposed) return;

    final activeRuns = await _chats.allActiveRuns();
    if (_disposed) return;

    final byId = {for (final chat in chats) chat.id: chat};
    final activeRunByChat = <String, ToolRun>{};
    for (final run in activeRuns) {
      final current = activeRunByChat[run.chatId];
      // Несколько активных запусков бывают у фоновой команды и ожидающей
      // карточки. Показываем самый свежий: остальные видны в журнале чата.
      if (current == null || run.startedAt.isAfter(current.startedAt)) {
        activeRunByChat[run.chatId] = run;
      }
    }

    final ids = <String>{
      ..._turns.activeChatIds,
      ..._broker.waitingChatIds,
      ...activeRunByChat.keys,
    };

    final candidates = <_OverviewCandidate>[];
    for (final id in ids) {
      final chat = byId[id];
      if (chat == null) continue;
      final queue = _turns.queueOf(id);
      final pendingApprovals = _broker.pendingApprovals(id).length;
      final pendingQuestions = _broker.pendingQuestions(id).length;
      final pendingEditFileChanges = _broker.pendingEditFileChanges(id).length;
      final running = _turns.isRunning(id);
      final paused = _turns.isPaused(id);
      final activeTool = activeRunByChat[id];
      if (!running &&
          !paused &&
          queue.isEmpty &&
          pendingApprovals == 0 &&
          pendingQuestions == 0 &&
          pendingEditFileChanges == 0 &&
          activeTool == null) {
        continue;
      }
      candidates.add(
        _OverviewCandidate(
          chat: chat,
          running: running,
          paused: paused,
          pauseRequested: _turns.isPauseRequested(id),
          queue: queue,
          pendingApprovals: pendingApprovals,
          pendingQuestions: pendingQuestions,
          pendingEditFileChanges: pendingEditFileChanges,
          activeTool: activeTool,
        ),
      );
    }

    // Расход читается параллельно: у каждого чата это отдельная строка kv.
    final metrics = await Future.wait([
      for (final candidate in candidates) _metricsFor(candidate.chat.id),
    ]);
    if (_disposed) return;

    final items = <AgentOverviewItem>[
      for (var index = 0; index < candidates.length; index++)
        _itemOf(candidates[index], metrics[index]),
    ];
    _sort(items);

    if (_sameItems(_snapshot.items, items)) return;
    _snapshot = AgentOverview(revision: _snapshot.revision + 1, items: items);
    if (!_changes.isClosed) _changes.add(_snapshot);
  }

  Future<_OverviewMetrics> _metricsFor(String chatId) async {
    try {
      final usage = await _settings.readDailyUsage(chatId);
      final budget = await _settings.readDailyBudget(chatId);
      return _OverviewMetrics(usage: usage, budget: budget);
    } on Object catch (error) {
      // Расход — подсказка, а не причина не показывать работающий ход.
      _log.fine('daily usage for $chatId is unavailable: $error');
      return const _OverviewMetrics(usage: ChatDailyUsage());
    }
  }

  AgentOverviewItem _itemOf(
    _OverviewCandidate candidate,
    _OverviewMetrics metrics,
  ) {
    final chat = candidate.chat;
    return AgentOverviewItem(
      chatId: chat.id,
      hostId: chat.hostId,
      projectId: chat.projectId,
      title: chat.title,
      model: chat.model,
      running: candidate.running,
      paused: candidate.paused,
      pauseRequested: candidate.pauseRequested,
      queue: [
        for (final prompt in candidate.queue)
          AgentOverviewQueueItem.fromPrompt(prompt),
      ],
      pendingApprovals: candidate.pendingApprovals,
      pendingQuestions: candidate.pendingQuestions,
      pendingEditFileChanges: candidate.pendingEditFileChanges,
      activeTool: candidate.activeTool == null
          ? null
          : AgentOverviewTool.fromRun(candidate.activeTool!),
      promptTokens: chat.lastPromptTokens,
      completionTokens: chat.lastCompletionTokens,
      contextLength: chat.contextLength,
      dailyCostUsd: metrics.usage.costUsd,
      dailyBudgetUsd: metrics.budget,
      updatedAt: chat.updatedAt,
    );
  }

  /// Сначала решения, затем идущие ходы, паузы и очередь. Внутри группы —
  /// свежие сверху: пульт читается как список работ, а не как хронология.
  void _sort(List<AgentOverviewItem> items) {
    items.sort((a, b) {
      final byPhase = _phaseRank(a.phase).compareTo(_phaseRank(b.phase));
      if (byPhase != 0) return byPhase;
      return b.updatedAt.compareTo(a.updatedAt);
    });
  }

  static int _phaseRank(AgentOverviewPhase phase) => switch (phase) {
    AgentOverviewPhase.waiting => 0,
    AgentOverviewPhase.running => 1,
    AgentOverviewPhase.paused => 2,
    AgentOverviewPhase.queued => 3,
  };

  static bool _sameItems(List<AgentOverviewItem> a, List<AgentOverviewItem> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }

  void _logSubscriptionError(Object error) {
    _log.warning('overview subscription failed: $error');
  }
}

/// Срез одного чата до чтения расхода.
final class _OverviewCandidate {
  const _OverviewCandidate({
    required this.chat,
    required this.running,
    required this.paused,
    required this.pauseRequested,
    required this.queue,
    required this.pendingApprovals,
    required this.pendingQuestions,
    required this.pendingEditFileChanges,
    required this.activeTool,
  });

  final Chat chat;
  final bool running;
  final bool paused;
  final bool pauseRequested;
  final List<QueuedPrompt> queue;
  final int pendingApprovals;
  final int pendingQuestions;
  final int pendingEditFileChanges;
  final ToolRun? activeTool;
}

final class _OverviewMetrics {
  const _OverviewMetrics({required this.usage, this.budget});

  final ChatDailyUsage usage;
  final double? budget;
}
