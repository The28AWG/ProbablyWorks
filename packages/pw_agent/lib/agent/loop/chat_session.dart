import 'dart:async';

import 'package:characters/characters.dart';
import 'package:logging/logging.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/context/context_breakdown.dart';
import 'package:pw_agent/agent/context/context_builder.dart';
import 'package:pw_agent/agent/context/context_compactor.dart';
import 'package:pw_agent/agent/context/utility_model.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/exec/command_executor.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/auto_model.dart';
import 'package:pw_agent/agent/loop/chat_title.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/loop/step_cap.dart';
import 'package:pw_agent/agent/loop/tool_scheduler.dart';
import 'package:pw_agent/agent/loop/turn_budget.dart';
import 'package:pw_agent/agent/loop/turn_progress_guard.dart';
import 'package:pw_agent/agent/policy/command_classifier.dart';
import 'package:pw_agent/agent/policy/policy_engine.dart';
import 'package:pw_agent/agent/schedule/scheduled_task.dart';
import 'package:pw_agent/agent/schedule/scheduled_task_repository.dart';
import 'package:pw_agent/agent/subagent/subagent_manager.dart';
import 'package:pw_agent/agent/tools/tool_catalog.dart';
import 'package:pw_agent/agent/tools/tool_effect.dart';
import 'package:pw_agent/agent/tools/tool_executor.dart';
import 'package:pw_agent/agent/turn/turn_changeset_logic.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/agent/workspace/workspace_context_loader.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/util/cancel_token.dart';
import 'package:pw_agent/core/util/mention_text.dart';
import 'package:pw_agent/core/util/redactor.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/core/util/workspace_path.dart';
import 'package:pw_agent/host/host_capture.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/host_runtime.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/llm_retry.dart';
import 'package:pw_agent/src/agent/loop/agent_hub.dart';
import 'package:uuid/uuid.dart';

part 'chat_session_turn.dart';
part 'chat_session_context.dart';
part 'chat_session_runtime.dart';
part 'chat_session_history.dart';
part 'chat_session_checkpoint.dart';

part 'chat_session_models.dart';

/// Ход агента одного чата: очередь ввода, цикл модели и инструментов, Stop, edit/delete-after.
/// Одновременно выполняется не более одного хода; ввод во время хода уходит в очередь.
class ChatSession {
  ChatSession(this.chatId, this._hub, [this._onEvent]) {
    _runSub = _hub.tools.runChanges
        .where((run) => run.chatId == chatId)
        .listen((run) => _emit(AgentRunChanged(chatId, run)));
    // Ожидание пользователя должно быть заметно, даже если окно приложения не в фокусе.
    _waitSub = _hub.broker.approvalRequests
        .where((r) => r.chatId == chatId)
        .listen((request) {
          final noticeId = agentNoticeId(
            kind: AgentNoticeKind.approvalNeeded,
            approvalId: request.id,
          );
          _pendingNotices.add(noticeId);
          unawaited(
            _notify(
              AgentNoticeKind.approvalNeeded,
              noticeId: noticeId,
              approvalId: request.id,
            ),
          );
        });
    _questionSub = _hub.broker.questions
        .where((q) => q.chatId == chatId)
        .listen((question) {
          final noticeId = agentNoticeId(
            kind: AgentNoticeKind.questionAsked,
            questionId: question.id,
          );
          _pendingNotices.add(noticeId);
          unawaited(
            _notify(
              AgentNoticeKind.questionAsked,
              noticeId: noticeId,
              questionId: question.id,
            ),
          );
        });
    // Карточку могли закрыть в другом окне. Уведомление с её id нужно убрать,
    // иначе нажатие в трее приведёт к уже неактуальному действию.
    _resolutionSub = _hub.broker.resolutions
        .where((resolution) => resolution.chatId == chatId)
        .listen(_onResolution);
    _changesetSub = _hub.turnChangesets.changes
        .where((cs) => cs.chatId == chatId)
        .listen((cs) => _emit(AgentTurnChangesetChanged(chatId, cs)));
  }

  final String chatId;
  final AgentHub _hub;

  /// Общий поток событий хаба. Отдельный callback, а не подписка на [events]:
  /// иначе [hasEventListeners] всегда был бы true и сессию нельзя было бы
  /// вытеснить, когда открытый чат уже закрыт.
  final void Function(AgentEvent)? _onEvent;

  final _log = Logger('ChatSession');
  final _events = StreamController<AgentEvent>.broadcast();
  final PromptQueue _queue = PromptQueue();

  /// Элементы, уже вынутые из очереди, но ещё не записанные сообщениями.
  ///
  /// Чекпоинт считает их частью очереди, пока запись не завершилась: падение
  /// между опустошением очереди и вставкой сообщения не должно потерять ввод.
  /// Повтор защищён `clientMessageId`.
  List<QueuedPrompt> _persistingQueue = const [];

  /// Бинарные файлы сообщений, которые ещё не ушли модели (id сообщения → файлы).
  /// Байты не хранятся в БД: живут здесь до успешного ответа модели на первый запрос хода.
  final Map<String, List<LlmFilePart>> _inlineFiles = {};
  late final StreamSubscription<ToolRun> _runSub;
  late final StreamSubscription<ApprovalRequest> _waitSub;
  late final StreamSubscription<UserQuestion> _questionSub;
  late final StreamSubscription<InteractionResolution> _resolutionSub;

  /// Карточки, для которых уведомление ещё актуально.
  ///
  /// Показ ждёт название чата из БД, поэтому закрытие карточки может прийти
  /// раньше показа. Набор не даёт показать отменённое уведомление после
  /// `cancel`.
  final _pendingNotices = <String>{};
  String? _hostStubHostId;
  String? _hostStubText;

  static const _uuid = Uuid();

  /// Сколько раз можно автоматически попросить модель продолжить ответ,
  /// обрезанный по лимиту вывода. Дальше показываем предупреждение и завершаем ход.
  static const _maxLengthContinues = 2;

  static const _lengthContinueText =
      'the previous answer was cut by the model output limit; continue it';
  static const _lengthFinalText =
      'model output limit reached; the answer may be incomplete';

  /// Текст невыполненного вызова при любом лимите хода.
  ///
  /// Модель не должна знать, почему ход остановлен: ей важно только то,
  /// что вызов не выполнен и продолжение остаётся за пользователем.
  /// Причина (шаги, бюджет, экономный провайдер) живёт в логах и интерфейсе.
  static const _notExecutedText =
      'not executed: step limit reached, the user must continue the task';

  /// Подсказка модели, когда ProgressGuard впервые заметил повтор.
  ///
  /// Это не причина остановки и не политика провайдера: модели сообщается
  /// только наблюдаемый факт — последние действия не меняют результат.
  static const _stallWarningText =
      'the last tool calls repeated the same action with the same result; '
      'change the approach or finish the task';

  bool _running = false;

  /// Ход остановлен паузой и может быть продолжен без нового сообщения.
  ///
  /// Состояние живёт в памяти сессии: после перезапуска демона история
  /// остаётся, но «продолжить» уже не отличить от нового хода. Долговечное
  /// восстановление — отдельная задача E4.
  bool _paused = false;

  /// Пауза запрошена и ждёт ближайшей границы шага.
  bool _pauseRequested = false;

  /// Устройство, с которого запросили паузу: попадает в `turnFinished`.
  ActionOrigin? _pauseOrigin;

  /// Пользовательское сообщение текущего хода. Связывает чекпоинт с ходом,
  /// к которому относятся намерения инструментов.
  String? _turnId;

  /// Устройство, с которого пришёл первый ввод текущего хода.
  ActionOrigin? _turnOrigin;

  /// Сохранённый ход, который ещё не завершён.
  ///
  /// После падения демона он читается из базы и превращается в предложение
  /// «продолжить». Начатый в этом процессе ход тоже пишется сюда, чтобы
  /// падение не потеряло очередь и ожидающие карточки.
  TurnCheckpoint? _checkpoint;

  /// Короткое описание сохранённого хода для экрана. Null — предлагать
  /// продолжение нечего.
  TurnRecovery? _recovery;

  /// Шаг модели, который уже закончился. Попадает в чекпоинт.
  int _checkpointStep = 0;

  /// Инструмент, который выполняется сейчас или ждал решения.
  String? _currentToolName;

  /// Записи чекпоинта идут последовательно: очередь и шаг меняются из разных
  /// мест, и более старый снимок не должен лечь поверх нового.
  Future<void> _checkpointChain = Future<void>.value();

  /// Повторный вход в открытие чата ждёт ту же загрузку предложения,
  /// а не создаёт вторую: иначе гонка двух открытий дважды пишет
  /// проблему и событие о прерванном ходе.
  Future<void>? _restoreInFlight;

  CancelToken? _turnCancel;
  CancelToken? _stepCancel;

  /// Откуда пришла остановка текущего хода.
  ///
  /// Хранится до [AgentTurnFinished], чтобы событие закрытия хода несло ту же
  /// подпись, что и закрытие карточек. `null` — ход остановлен без устройства
  /// (например, при закрытии приложения) или завершился сам.
  ActionOrigin? _stopOrigin;

  /// Завершается вместе с текущим ходом. Нужен платформенному запускателю:
  /// в фоновом изоляте ход оборвался бы, если вернуть управление сразу после
  /// `submit`. Null, когда ход не идёт.
  Completer<void>? _idleTurn;

  /// Модель, на которую ход переключился из-за fallback. Сбрасывается на новом ходе.
  String? _modelOverride;

  /// Модель, выбранная автоматически на текущий ход.
  ///
  /// Хранится до конца хода: если пересчитывать сложность на каждом шаге, то
  /// после длинного ответа или инструментов модель могла бы смениться посреди
  /// задачи, обнулив кэш префикса и поведение. Сбрасывается на новом ходе.
  String? _autoModelId;

  /// Автоматический выбор уже проверялся в этом ходе.
  ///
  /// Нужен, чтобы выключенная или неполная настройка не читалась и не писала
  /// предупреждение на каждом шаге. Сбрасывается вместе с [_autoModelId].
  bool _autoModelResolved = false;

  /// Модели, для которых в этом ходе провайдер уже вернул точный usage.
  ///
  /// Для них оценка контекста больше не показывается: иначе чип прыгал бы
  /// между оценкой и точным значением на каждом шаге. Оценка остаётся
  /// единственным источником, если провайдер usage не присылает.
  /// Сбрасывается на новом ходе и при сжатии истории.
  final Set<String> _exactUsageModels = {};

  late final StreamSubscription _changesetSub;

  /// Выполняющиеся отправки по `clientMessageId`.
  ///
  /// Повтор с тем же id ждёт исход первой попытки, а не создаёт второе
  /// сообщение: сеть могла потерять ответ уже после записи на сервере.
  final Map<String, Future<void>> _submissions = {};

  /// Идентификаторы, которые прямо сейчас записываются в БД.
  ///
  /// Элемент уже ушёл из очереди, но сообщение ещё не вставлено. Без этого
  /// набора повтор в такое окно успел бы встать в очередь заново.
  final Set<String> _persistingClientMessages = {};

  /// История, прочитанная в текущем ходе. Внутри одного хода сообщения пишет
  /// только эта сессия, поэтому повторные чтения на каждом шаге не нужны.
  /// Вне хода кэш пуст: edit/delete и внешние изменения читают базу заново.
  List<ChatMessage>? _turnHistory;

  /// Идёт ход, в котором разрешён кэш [_turnHistory].
  bool _historyWarm = false;

  /// Снимок workspace (AGENTS.md, skills) на текущий ход. Сканирование каталогов
  /// — это операции на Host, для SSH несколько сетевых round-trip на шаг.
  /// Сбрасывается в начале хода и после инструмента, который мог изменить файлы.
  WorkspaceSnapshot? _workspaceSnapshot;

  /// Снимок нужно перечитать: ход начался или файлы могли измениться.
  bool _workspaceDirty = true;

  /// MCP и плагины подключаются один раз за ход, а не на каждом шаге: их набор
  /// схем меняется только при смене настроек, а подготовка стоит времени.
  bool _servicesReadyForTurn = false;

  /// Кэш канонических путей на текущий ход. Планировщик канонизирует один и тот
  /// же путь несколько раз (проверка границ, ключ файла), а для SSH это лишние
  /// сетевые вызовы. Сбрасывается в начале хода.
  final Map<String, String?> _canonicalPathCache = {};

  /// Номер последнего изменения очереди. Клиент игнорирует устаревшие
  /// снимки, пришедшие в ответе HTTP после более нового SSE-события.
  int _queueRevision = 0;

  /// Живой текст текущего шага. Нужен клиенту, который подключился после
  /// начала ответа и не получил предыдущие дельты.
  final _liveText = StringBuffer();
  final _liveReasoning = StringBuffer();

  Stream<AgentEvent> get events => _events.stream;

  bool get isRunning => _running;

  /// Идущий сейчас ход или уже выполненное будущее, если хода нет.
  Future<void> get whenIdle => _idleTurn?.future ?? Future<void>.value();

  /// Отмечает начало хода. Заменяет прямое присваивание `_running = true`,
  /// чтобы [whenIdle] всегда знал, чего ждать.
  void _beginTurn() {
    _running = true;
    // Новый ход (в том числе продолжение после паузы) больше не «ждёт
    // продолжения»: баннер паузы снимается до первого события шага.
    _paused = false;
    // Пока идёт новый ход, прошлое проблемное завершение не показывается:
    // пользователь уже продолжил работу, а итог хода заменит старую ошибку.
    _hub.attention.turnStarted(chatId);
    _liveText.clear();
    _liveReasoning.clear();
    _idleTurn ??= Completer<void>();
    // Новый ход — свежие снимки: файлы могли измениться между ходами, а
    // подключения MCP и плагинов перечитываются один раз на ход.
    _workspaceDirty = true;
    _servicesReadyForTurn = false;
    _canonicalPathCache.clear();
  }

  List<QueuedPrompt> get queue => _queue.items;

  /// Ревизия очереди; растёт при каждом событии изменения.
  int get queueRevision => _queueRevision;

  TurnSnapshot get turnSnapshot => TurnSnapshot(
    text: _liveText.toString(),
    reasoning: _liveReasoning.toString(),
    isRunning: _running,
    paused: _paused,
    pauseRequested: _pauseRequested,
    recovery: _recovery,
  );

  /// Есть ли подписчик на события этой сессии (локальный UI или API-адаптер).
  bool get hasEventListeners => _events.hasListener;

  /// Сессию можно безопасно вытеснить: она не выполняет ход, не держит очередь,
  /// карточки, вложения, фоновые процессы или субагентов и никто не слушает её
  /// события. Иначе новый экземпляр потерял бы наблюдаемое состояние.
  bool get canEvict =>
      !_running &&
      // Пауза — наблюдаемое состояние: вытеснение потеряло бы кнопку
      // «Продолжить» до нового сообщения, хотя история уже сохранена.
      !_paused &&
      _recovery == null &&
      _restoreInFlight == null &&
      !hasEventListeners &&
      _queue.isEmpty &&
      _inlineFiles.isEmpty &&
      _hub.registry.forChat(chatId).isEmpty &&
      !_hub.broker.waitingChatIds.contains(chatId) &&
      _hub.subagents.activeFor(chatId).isEmpty;

  // ---- public API --------------------------------------------------------

  /// Пока рабочая папка копируется, новый ход писал бы в исходное дерево
  /// параллельно с tar. Проверка в API — только снимок на момент запроса,
  /// поэтому запрет держится на живом состоянии хаба.
  void _throwIfHandingOff() {
    if (_hub.isHandoffInProgress(chatId)) {
      throw const AgentApiException(
        409,
        'chat_running',
        'the chat is being handed off',
      );
    }
  }

  /// Пользовательский ввод. Во время хода: обычный — в очередь (soft drain), [sendNow] — прерывает шаг модели.
  ///
  /// [note] — служебная строка перед промптом (например, отложенная задача
  /// сработала позже срока). Пишется отдельным событием: [text] остаётся
  /// ровно тем, что было запланировано.
  ///
  /// [kind] отделяет вмешательство в текущий ход ([QueuedPromptKind.steer])
  /// от сообщения на следующий ход ([QueuedPromptKind.queue]). Без явного
  /// значения сохраняется прежнее поведение: мягкий drain на границе шага.
  ///
  /// [clientMessageId] делает отправку идемпотентной. Повтор с тем же id
  /// возвращает исход первой попытки: таймаут после успешной записи не должен
  /// запускать второй ход или создавать второе сообщение.
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? note,
    String? clientMessageId,
    ActionOrigin? origin,
  }) {
    _throwIfHandingOff();
    final id = clientMessageId?.trim();
    if (id == null || id.isEmpty) {
      return _submit(
        text,
        attachments: attachments,
        mentions: mentions,
        sendNow: sendNow,
        kind: kind,
        note: note,
        origin: origin,
      );
    }
    final running = _submissions[id];
    if (running != null) return running;
    late final Future<void> future;
    future =
        _submitOnce(
          id,
          text,
          attachments: attachments,
          mentions: mentions,
          sendNow: sendNow,
          kind: kind,
          note: note,
          origin: origin,
        ).whenComplete(() {
          if (identical(_submissions[id], future)) _submissions.remove(id);
        });
    _submissions[id] = future;
    return future;
  }

  /// Проверяет, не принято ли действие раньше, и только затем выполняет его.
  ///
  /// Проверки до и после чтения БД закрывают оба окна гонки: элемент могли
  /// только что записать или уже вставить сообщение.
  Future<void> _submitOnce(
    String clientMessageId,
    String text, {
    required List<AttachmentRef> attachments,
    required List<MentionRef> mentions,
    required bool sendNow,
    required QueuedPromptKind kind,
    required String? note,
    required ActionOrigin? origin,
  }) async {
    bool pending() =>
        _persistingClientMessages.contains(clientMessageId) ||
        _queue.items.any((item) => item.clientMessageId == clientMessageId);
    if (pending()) return;
    if (await _hub.chats.hasClientMessage(chatId, clientMessageId)) return;
    if (pending()) return;
    await _submit(
      text,
      attachments: attachments,
      mentions: mentions,
      sendNow: sendNow,
      kind: kind,
      note: note,
      clientMessageId: clientMessageId,
      origin: origin,
    );
  }

  Future<void> _submit(
    String text, {
    required List<AttachmentRef> attachments,
    required List<MentionRef> mentions,
    required bool sendNow,
    required QueuedPromptKind kind,
    required String? note,
    String? clientMessageId,
    ActionOrigin? origin,
  }) async {
    final trimmed = text.trim();
    if (trimmed.isEmpty && attachments.isEmpty) return;
    // Диапазоны упоминаний считаются по исходному тексту, а в сообщение
    // попадает trimmed-версия. Сдвигаем их на отрезанный префикс; упоминания,
    // которые вышли за границы, отбрасываем.
    final promptMentions = MentionText.shiftForTrimmed(text, trimmed, mentions);
    final prompt = QueuedPrompt.user(
      trimmed,
      attachments: [for (final a in attachments) a.redacted()],
      mentions: promptMentions,
      note: note,
      clientMessageId: clientMessageId,
      origin: origin,
      // «Отправить сейчас» прерывает шаг и вмешивается в текущий ход, поэтому
      // его элемент обязан быть steering, даже если клиент прислал queue.
      kind: sendNow ? QueuedPromptKind.steer : kind,
    );
    // Новое сообщение после паузы — это новый ход, а не продолжение старого:
    // снимаем паузу, иначе баннер «Продолжить» остался бы висеть.
    _paused = false;
    if (!_running) {
      // Сохранённый прерванный ход закрывается как невыполненный: новый ввод
      // — это отказ от продолжения, а не ещё одна попытка тех же вызовов.
      await _abandonCheckpointForNewTurn();
      _beginTurn();
      _turnId = null;
      _turnOrigin = origin;
      await _persistPrompt(prompt);
      await _saveCheckpoint();
      unawaited(_runTurn());
      return;
    }
    if (sendNow) {
      _queue.enqueueFirst(prompt);
      _stepCancel?.cancel();
    } else {
      _queue.enqueue(prompt);
    }
    _emitQueue();
  }

  /// Элемент очереди — отправить сейчас: встаёт первым, становится
  /// вмешательством в текущий ход, а текущий шаг прерывается.
  /// Если хода нет (например, после Stop), ход запускается сразу.
  ///
  /// [expectedRevision] — ревизия очереди, на которой основано действие.
  /// Если она устарела или элемента уже нет, возвращает false и ничего не
  /// меняет: окно перечитает очередь, а чужой промпт не будет отправлен.
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    _throwIfHandingOff();
    if (expectedRevision != _queueRevision) return false;
    if (!_queue.promoteById(itemId)) return false;
    _emitQueue();
    if (_running) {
      _stepCancel?.cancel();
    } else {
      await _abandonCheckpointForNewTurn();
      _beginTurn();
      _turnId = null;
      await _saveCheckpoint();
      unawaited(_runTurn());
    }
    return true;
  }

  /// Вынимает элемент очереди по id (для редактирования в поле ввода или удаления).
  ///
  /// При устаревшей [expectedRevision] или исчезнувшем элементе возвращает null,
  /// не меняя очередь: решение принимает клиент, перечитав свежий снимок.
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision != _queueRevision) return null;
    final item = _queue.takeById(itemId);
    if (item == null) return null;
    _emitQueue();
    return item;
  }

  /// Возвращает вынутый элемент очереди после undo.
  ///
  /// Действие адресуется устойчивым id, а не ревизией: окно отмены живёт
  /// дольше одного действия. Если элемент уже вернулся или его срок истёк,
  /// сервис undo сам решает, что показать пользователю; повторная вставка не
  /// создаёт дубль.
  ///
  /// Возвращает true, если элемент действительно появился в очереди.
  Future<bool> restoreQueued(QueuedPrompt item, {int? position}) async {
    _throwIfHandingOff();
    final restored = _queue.restore(item, position: position);
    if (!restored) return false;
    _emitQueue();
    return true;
  }

  /// Ручное сжатие истории (кнопка) или проверка контекста после смены модели.
  /// Не выполняется во время хода: ход сам управляет контекстом.
  Future<void> compactNow({bool force = false}) async {
    _throwIfHandingOff();
    if (_running) throw StateError('cannot compact while the agent is running');
    try {
      // Ручное сжатие вне хода: файлы могли измениться после прошлого хода,
      // поэтому снимок workspace и подключения перечитываются заново.
      _workspaceDirty = true;
      _servicesReadyForTurn = false;
      await _prepare(
        await _hub.limits(),
        forceReason: force ? CompactionReason.manual : null,
      );
    } on AppFailure catch (failure) {
      _emit(AgentFailureRaised(chatId, failure));
    }
    _emit(AgentStateChanged(chatId));
  }

  /// Stop: отменяет ход, останавливает процессы чата, снимает ожидания approve/вопросов.
  /// Очередь не дренируется: остаётся до следующего явного действия пользователя.
  /// [reason] — событие в чате с причиной (например, остановка при сворачивании на iOS).
  /// [origin] — устройство, с которого нажали Stop; подписывает закрытие
  /// карточек и событие завершения хода.
  Future<void> stop({String? reason, ActionOrigin? origin}) async {
    if (_running) _stopOrigin = origin;
    // Stop отменяет отложенную паузу: иначе следующий ход унаследовал бы
    // чужое намерение и остановился бы на первом же шаге.
    _pauseRequested = false;
    _pauseOrigin = null;
    _turnCancel?.cancel();
    _stepCancel?.cancel();
    _hub.broker.cancelChat(chatId, origin: origin);
    await _hub.registry.stopChat(chatId);
    await _hub.subagents.stopChildren(chatId);
    if (reason != null) await _append(MessageRole.event, text: reason);
    final limits = await _hub.limits();
    Timer(limits.killGrace, () {
      if (_hub.registry.forChat(chatId).isNotEmpty) {
        unawaited(_hub.registry.stopChat(chatId, force: true));
      }
    });
  }

  /// Просит остановить ход на ближайшей границе шага, сохранив выполненное.
  ///
  /// В отличие от [stop], текущий шаг модели и батч инструментов доигрываются:
  /// обрывать их означало бы потерять уже полученный результат. Пауза,
  /// запрошенная до следующего шага, не запускает его; очередь и steering
  /// остаются на месте. Продолжение — [continueAfterStepLimit] без нового
  /// сообщения.
  ///
  /// Если ход не идёт, запрос ничего не делает: паузы «на будущее» нет.
  Future<void> pause({ActionOrigin? origin}) async {
    if (!_running || _pauseRequested) return;
    _pauseRequested = true;
    _pauseOrigin = origin;
    _emit(AgentPauseChanged(chatId, requested: true));
  }

  /// Готовит сохранённый ход к показу, но не запускает его.
  ///
  /// Открытие чата загружает чекпоинт; карточки и незавершённые вызовы
  /// появятся только после явного «продолжить», чтобы после падения демона
  /// опасное действие не выполнилось за спиной пользователя.
  Future<void> restoreUnanswered() async {
    // Во время переноса ход начнётся после него: сейчас дерево копируется.
    if (_hub.isHandoffInProgress(chatId)) return;
    if (_running) return;
    await _restoreOnce(_loadCheckpointOffer);
  }

  /// Выполняет восстановление один раз: параллельные открытия и старт демона
  /// ждут общий результат, а не пишут вторую проблему и событие.
  Future<void> _restoreOnce(Future<void> Function() action) async {
    final inflight = _restoreInFlight;
    if (inflight != null) {
      await inflight;
      return;
    }
    final gate = Completer<void>();
    _restoreInFlight = gate.future;
    try {
      await action();
    } finally {
      if (!gate.isCompleted) gate.complete();
      if (identical(_restoreInFlight, gate.future)) _restoreInFlight = null;
    }
  }

  /// Есть ли шаг модели, у которого ещё не все вызовы лежат в ленте.
  ///
  /// Активный запуск для этого не обязателен: после закрытия приложения процесс
  /// уже помечен прерванным, а хвост вызовов мог не начаться.
  static Future<bool> hasUnfinishedStep(
    ChatRepository chats,
    String chatId,
  ) async {
    final messages = await chats.messages(chatId);
    return _unfinishedAssistant(messages) != null;
  }

  /// Принимает ход, оставшийся от прошлого процесса, и предлагает продолжить.
  ///
  /// Ход не выполняется сам: инструменты и очередь ждут явного действия
  /// пользователя. Прерванный ход попадает во «Входящие» как проблема, а его
  /// чекпоинт остаётся в базе до продолжения или отказа.
  Future<void> resumeAfterRestart() => _restoreOnce(recoverAfterRestart);

  /// Текст уже закончившегося запуска. Ошибка — всё, кроме обычного done
  /// без ошибки результата: прерванный процесс или неудачный ответ инструмента
  /// модель должна увидеть как сбой, а не как успех.
  ToolResult _recoveredResult(ToolRun run) {
    final failed = run.status != ToolRunStatus.done || run.resultError;
    final preview = run.resultPreview;
    if (preview != null && preview.isNotEmpty) {
      return ToolResult(preview, isError: failed);
    }
    final output = run.outputText;
    if (output != null && output.isNotEmpty) {
      return ToolResult(output, isError: failed);
    }
    return const ToolResult(
      'interrupted: the application was closed while the run was active',
      isError: true,
    );
  }

  /// Продолжить после лимита шагов, бюджета, паузы или падения демона.
  ///
  /// Все случаи завершают ход одинаково, поэтому кнопка одна: новый ход
  /// получает свежий счётчик шагов и свежий бюджет и не требует нового
  /// сообщения. Если есть чекпоинт, он восстанавливает очередь, ожидающие
  /// карточки и незавершённые вызовы: завершённые результаты не повторяются,
  /// а начатые опасные действия ждут нового решения.
  Future<void> continueAfterStepLimit() async {
    _throwIfHandingOff();
    if (_running) return;
    await _continueFromRecoveryOrStart();
  }

  /// Edit N: восстанавливает состояние «ДО» N, удаляет N и всё после, отправляет новый текст.
  ///
  /// [attachments] заменяют вложения исходного сообщения. Null оставляет прежние — так правка
  /// меняет только текст. Если агент менял файлы в этом сообщении или позже, спрашивает об откате
  /// на Host. false — сообщения нет или пользователь отказался откатывать файлы, история не меняется.
  /// true — ход с новым текстом запущен.
  Future<bool> editUserMessage(
    String messageId,
    String newText, {
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
  }) async {
    if (_running) throw StateError('cannot edit while the agent is running');
    final message = await _find(messageId);
    if (message == null || message.role != MessageRole.user) return false;
    if (!await _confirmFileChangesBeforeRewind(
      anchor: message,
      afterOnly: false,
    )) {
      return false;
    }
    await _truncate(message, fromSelf: true, restoreBefore: true);
    await submit(
      newText,
      attachments: attachments ?? message.attachments,
      mentions: mentions ?? message.mentions,
    );
    return true;
  }

  /// Regenerate: удаляет ответы последнего хода и запускает его заново.
  ///
  /// Сообщение пользователя остаётся. Если агент менял файлы, вызывается тот же
  /// неявный откат, что и при edit: без отдельной кнопки отката в интерфейсе.
  /// false — истории нет или пользователь отменил откат файлов.
  Future<bool> regenerateLast() async {
    _throwIfHandingOff();
    if (_running) {
      throw StateError('cannot regenerate while the agent is running');
    }
    final messages = await _messages();
    ChatMessage? user;
    for (final message in messages) {
      if (message.role == MessageRole.user) user = message;
    }
    if (user == null) return false;
    if (!await _confirmFileChangesBeforeRewind(
      anchor: user,
      afterOnly: false,
    )) {
      return false;
    }
    await _abandonCheckpointForNewTurn();
    await _truncate(user, fromSelf: false, restoreBefore: false);
    _beginTurn();
    _turnId = null;
    await _saveCheckpoint();
    unawaited(_runTurn());
    return true;
  }

  /// Запускает ход для промпта, который уже записан, но ход после него не
  /// начинался.
  ///
  /// Нужен повторной доставке отложенной задачи: [submit] с тем же
  /// `clientMessageId` возвращает исход первой попытки и второй ход не
  /// запускает. Если процесс упал между записью промпта и стартом хода,
  /// сообщение осталось последним и без ответа, и только этот метод доводит
  /// его до ответа.
  ///
  /// false — ход уже идёт, последнее сообщение не принадлежит запрошенной
  /// отправке или ход по нему восстанавливается отдельно.
  Future<bool> startTurnForPersistedPrompt(String clientMessageId) async {
    _throwIfHandingOff();
    if (_running) return false;
    final messages = await _messages();
    final last = messages.isEmpty ? null : messages.last;
    if (last == null ||
        last.role != MessageRole.user ||
        last.clientMessageId != clientMessageId) {
      return false;
    }
    // Незавершённый ход восстанавливает пользователь: новый ход поверх него
    // потерял бы журнал вызовов и уже сделанную работу.
    if (_unfinishedAssistant(messages) != null) return false;
    await _abandonCheckpointForNewTurn();
    _beginTurn();
    _turnId = null;
    await _saveCheckpoint();
    unawaited(_runTurn());
    return true;
  }

  /// Delete-after N: оставляет N, удаляет всё после, состояние — как после N.
  Future<void> deleteAfter(String messageId) async {
    if (_running) throw StateError('cannot delete while the agent is running');
    final message = await _find(messageId);
    if (message == null || message.role != MessageRole.user) return;
    if (!await _confirmFileChangesBeforeRewind(
      anchor: message,
      afterOnly: true,
    )) {
      return;
    }
    await _truncate(message, fromSelf: false, restoreBefore: false);
    _emit(AgentStateChanged(chatId));
  }

  /// Задачи, которые исчезнут вместе с сообщениями от [fromSeq].
  ///
  /// Связанные задачи берутся по шагам удаляемых сообщений. У строк без шага
  /// (записей, созданных до появления шагов в журнале) положение определяется
  /// временем: к переписываемой части относятся созданные позже [anchorAt].
  /// Граница строгая: при точности в секунду одинаковое время скорее значит
  /// «предыдущий ход», и такую задачу лучше сохранить.
  /// Считаются только несработавшие: остальные уже ничего не запустят.
  Future<List<String>> _pendingScheduledTaskIdsFrom(
    int fromSeq,
    DateTime anchorAt,
  ) async {
    final doomed = [
      for (final message in await _messages())
        if (message.seq >= fromSeq) message.id,
    ];
    final linked = <String>{};
    if (doomed.isNotEmpty) {
      for (final run in await _hub.chats.toolRunsForMessages(doomed)) {
        final id = ScheduledTaskRepository.taskIdOfRun(run);
        if (id != null) linked.add(id);
      }
    }
    final tasks = await _hub.scheduledTasks.forChat(chatId);
    if (tasks.isEmpty) return const [];
    // Связанные с шагами задачи — все, на кого ссылается хоть один запуск.
    final referenced = <String>{};
    for (final run in await _hub.chats.toolRunsForChat(chatId)) {
      final id = ScheduledTaskRepository.taskIdOfRun(run);
      if (id != null) referenced.add(id);
    }
    return [
      for (final task in tasks)
        if (task.status == ScheduledTaskStatus.pending &&
            (linked.contains(task.id) ||
                (!referenced.contains(task.id) &&
                    task.createdAt.isAfter(anchorAt))))
          task.id,
    ];
  }

  /// Спрашивает об откате файлов на Host и об удалении напоминаний.
  ///
  /// false — пользователь отменил, откат не удался или хвост не тронут.
  Future<bool> _confirmFileChangesBeforeRewind({
    required ChatMessage anchor,
    required bool afterOnly,
  }) async {
    final messages = await _messages();
    final allTurns = await _hub.turnChangesets.forChat(chatId);
    final turnIds = turnIdsWithPendingFileChanges(
      messages: messages,
      allTurns: allTurns,
      anchorSeq: anchor.seq,
      afterOnly: afterOnly,
    );
    final fromSeq = afterOnly ? anchor.seq + 1 : anchor.seq;
    final taskIds = await _pendingScheduledTaskIdsFrom(
      fromSeq,
      anchor.createdAt,
    );
    // Ни файлов, ни напоминаний — спрашивать не о чем.
    if (turnIds.isEmpty && taskIds.isEmpty) return true;

    final newestFirst = turnIdsNewestFirst(
      messages: messages,
      turnIds: turnIds,
    );
    final oldestFirst = List<String>.of(newestFirst.reversed);
    final shellWarning = turnIds.any(
      (turnId) => allTurns[turnId]?.nonRecoverable ?? false,
    );
    final choice = await _hub.broker.requestEditFileChanges(
      EditFileChangesRequest(
        id: _uuid.v4(),
        chatId: chatId,
        files: aggregateEditFileChanges(
          allTurns: allTurns,
          turnIdsOldestFirst: oldestFirst,
        ),
        shellMayHaveChangedFiles: shellWarning,
        scheduledTasks: taskIds.length,
      ),
    );
    if (choice == EditFileChangesChoice.cancel) return false;

    if (choice == EditFileChangesChoice.continueWithoutRollback) {
      if (turnIds.isNotEmpty) {
        await _hub.turnChangesets.markKeptOnEdit(chatId, turnIds);
      }
      return true;
    }

    // Файлов не было: восстанавливать нечего, напоминания просто удаляются
    // вместе с сообщениями.
    if (turnIds.isEmpty) return true;

    final chat = await _hub.chats.chat(chatId);
    if (chat == null) return false;
    final host = await _hub.hosts.byId(chat.hostId);
    if (host == null) return false;
    final runtime = _hub.runtimes.forHost(host);
    final cwd = commandWorkspace(host, chat.workspace);
    final result = await _hub.turnChangesets.rollbackTurnsNewestFirst(
      chatId: chatId,
      turnIdsNewestFirst: newestFirst,
      runtime: runtime,
      hostKind: host.kind,
      cwd: cwd,
    );
    if (!result.ok) {
      throw StateError(
        'file rollback failed: ${result.describe()}; '
        'history was not changed',
      );
    }
    _emit(AgentStateChanged(chatId));
    return true;
  }

  void _emit(AgentEvent event) {
    _onEvent?.call(event);
    if (!_events.isClosed) _events.add(event);
  }

  /// Сообщает открытому экрану, что чат удалён.
  ///
  /// В общий поток хаба событие не идёт: сервер публикует `chatDeleted`
  /// по маршруту удаления, а локальное окно получает его через свою сессию.
  /// Так один и тот же экран не получает событие дважды.
  void notifyDeleted() {
    if (!_events.isClosed) _events.add(AgentChatDeleted(chatId));
  }

  Future<void> dispose() async {
    await _runSub.cancel();
    await _waitSub.cancel();
    await _questionSub.cancel();
    await _resolutionSub.cancel();
    await _changesetSub.cancel();
    await _events.close();
  }

  /// Доставляет фоновое событие в чат. Если ход идёт — ставит в очередь,
  /// иначе добавляет событие и запускает новый ход.
  Future<void> deliverEvent(String text) => _deliverEvent(text);
}
