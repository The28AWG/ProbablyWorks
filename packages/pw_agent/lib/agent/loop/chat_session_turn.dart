part of 'chat_session.dart';

extension _ChatSessionTurn on ChatSession {
  // ---- turn loop ---------------------------------------------------------

  /// Модель не найдена на сервере: перечитываем список, чтобы в чате сразу появилась отметка `!`.
  Future<void> _recheckCatalog() async {
    try {
      await _hub.models.refresh();
    } on Object catch (error) {
      _log.warning('catalog recheck after missing model failed: $error');
    }
  }

  Future<void> _runTurn() async {
    final turn = _turnCancel = CancelToken();
    // Ход записан до первого шага модели: падение даже на первом запросе не
    // должно оставить чат без предложения продолжить.
    await _saveCheckpoint();
    await _finishTurn(() => _loop(turn));
  }

  /// Повтор запроса после принудительного сжатия.
  ///
  /// Второй отказ по окну сжимать снова не за чем: либо сокращать было нечего,
  /// либо один результат или вложение занимает почти всё окно. В этом случае
  /// модель и пользователь получают понятную причину вместо текста провайдера.
  Future<StepResult> _retryAfterCompaction(
    _Prepared before,
    _Prepared after,
    CancelToken turn,
    AppLimits limits,
  ) async {
    try {
      return await _streamWithRetry(after.request, turn, limits);
    } on LlmFailure catch (retry) {
      if (!retry.contextLengthExceeded || turn.isCancelled) {
        Error.throwWithStackTrace(retry, StackTrace.current);
      }
      _log.warning('context overflow after compaction: ${retry.message}');
      Error.throwWithStackTrace(
        LlmFailure(
          _contextOverflowMessage(before, after),
          contextLengthExceeded: true,
        ),
        StackTrace.current,
      );
    }
  }

  /// Объяснение вместо текста провайдера, когда запрос не влезает в окно модели
  /// даже после сжатия истории.
  ///
  /// Пользователю важно понять, что дело не в сети и не в модели: сокращать
  /// нужно сам запрос. Модель видит ту же причину и следующий шаг.
  static String _contextOverflowMessage(_Prepared before, _Prepared after) {
    final estimated = ContextCompactor.estimate(
      after.request.messages,
      tools: after.request.tools,
    );
    final compacted =
        after.chat.compactedUntilSeq > before.chat.compactedUntilSeq;
    final history = compacted
        ? 'History was compacted, but what is left is still too large.'
        : 'There is nothing left to compact.';
    return 'the request does not fit the model window: about $estimated tokens '
        'against a limit of ${after.limit}. $history Shorten the message, '
        'remove or split a large attachment, or read the file in parts.';
  }

  /// Общая оболочка хода: событие старта, ошибка, финал и уведомление.
  /// И обычный ход, и продолжение после карточки заканчиваются здесь.
  Future<void> _finishTurn(Future<TurnEnd> Function() body) async {
    _historyWarm = true;
    _turnHistory = null;
    _emit(AgentTurnStarted(chatId));
    var end = TurnEnd.completed;
    try {
      end = await body();
    } on AppFailure catch (failure) {
      end = TurnEnd.failed;
      if (failure is LlmFailure && failure.modelNotFound) {
        await _recheckCatalog();
      }
      _emit(AgentFailureRaised(chatId, failure));
    } on Object catch (error, stack) {
      _log.severe('turn crashed', error, stack);
      end = TurnEnd.failed;
      _emit(AgentFailureRaised(chatId, LlmFailure('internal error: $error')));
    } finally {
      _running = false;
      _liveText.clear();
      _liveReasoning.clear();
      _turnCancel = null;
      _stepCancel = null;
      _historyWarm = false;
      _turnHistory = null;
      // Источник остановки или паузы относится только к завершившемуся ходу:
      // следующий Stop без устройства не должен унаследовать чужую подпись.
      final stopOrigin = switch (end) {
        TurnEnd.stopped => _stopOrigin,
        TurnEnd.paused => _pauseOrigin,
        _ => null,
      };
      _stopOrigin = null;
      _pauseOrigin = null;
      final hadPauseRequest = _pauseRequested;
      _pauseRequested = false;
      // Пауза — единственный конец, после которого ход можно продолжить без
      // нового сообщения. Все остальные завершения снимают это состояние.
      _paused = end == TurnEnd.paused;
      if (end == TurnEnd.paused) {
        // Пауза тоже должна пережить падение демона: очередь и незакрытые
        // шаги остаются, а продолжение — явным действием пользователя.
        // Подпись паузы уже снята с поля, поэтому возвращаем её в чекпоинт.
        _turnOrigin = stopOrigin ?? _turnOrigin;
        await _saveCheckpoint(status: TurnCheckpointStatus.paused);
      } else {
        // Обычный конец хода не предлагает восстановление: история уже
        // содержит всё, что нужно следующему ходу. Ошибка очистки не должна
        // превращать завершённый ход в сбой: устаревший чекпоинт безопаснее
        // потерять, чем показать ложную ошибку.
        try {
          await _hub.chats.clearTurnCheckpoint(chatId);
        } on Object catch (error) {
          _log.warning('turn checkpoint cleanup skipped: $error');
        }
        _checkpoint = null;
        _recovery = null;
      }
      _turnId = null;
      _turnOrigin = null;
      _currentToolName = null;
      _checkpointStep = 0;
      if (hadPauseRequest && end != TurnEnd.paused) {
        // Запрос пришёл слишком поздно: ход успел завершиться сам. Остальные
        // окна должны убрать «Пауза запрошена», а не ждать её вечно.
        _emit(AgentPauseChanged(chatId, requested: false));
      }
      _emit(AgentTurnFinished(chatId, end, origin: stopOrigin));
      // Проблемное завершение остаётся во входящих до нового хода или
      // ручного скрытия. Обычное завершение даёт только непрочитанное.
      // Ждём запись до `whenIdle`: фоновый запускатель закрывает изолят,
      // как только ход завершён, и незаписанная проблема потерялась бы.
      await _hub.attention.turnFinished(chatId, end);
      // Ход полностью завершён: ждавший его фоновый запускатель может закрывать изолят.
      _idleTurn?.complete();
      _idleTurn = null;
    }
    // Stop пользователем уведомления не даёт: он сам знает, что остановил ход.
    switch (end) {
      case TurnEnd.completed:
        unawaited(_notify(AgentNoticeKind.turnFinished));
        // Память обновляется в фоне: ход уже завершён и ответ пользователю отдан.
        unawaited(_updateProjectMemory());
      case TurnEnd.failed:
        unawaited(_notify(AgentNoticeKind.turnFailed));
      case TurnEnd.stepLimit:
        unawaited(_notify(AgentNoticeKind.stepLimitReached));
      case TurnEnd.budget:
        unawaited(_notify(AgentNoticeKind.turnBudgetReached));
      case TurnEnd.stalled:
        unawaited(_notify(AgentNoticeKind.progressStalled));
      case TurnEnd.paused:
      // Пауза — действие пользователя: он и так знает, что ход остановлен.
      case TurnEnd.stopped:
    }
  }

  /// Карточки [items] уже в брокере: продолжение показывает их и ждёт ответа.
  /// [recovered] — запуски, которые после перезапуска живыми не являются:
  /// их результат пишется в ленту, Host повторно не вызывается.
  /// Остальные вызовы сообщения идут по плану, не дожидаясь чужого ответа.
  Future<TurnEnd?> _resumeMessage(
    String messageId,
    List<ReopenedWait> items,
    CancelToken turn, {
    Map<String, Future<ToolResult> Function()> recovered = const {},
    Map<String, Future<ToolResult> Function()> resumed = const {},
  }) async {
    final message = await _find(messageId);
    final calls = [
      if (message != null && message.role == MessageRole.assistant)
        for (final call in message.toolCalls)
          LlmToolCall(id: call.id, name: call.name, arguments: call.arguments),
    ];
    final known = {for (final call in calls) call.id};
    final waitingResumed = <String, Future<ToolResult> Function()>{};
    for (final item in items) {
      final callId = await _callIdFor(item.run);
      if (!known.contains(callId)) {
        final result = await _completeReopened(item);
        await _appendTool(callId, result);
        if (result.finish) return TurnEnd.completed;
        continue;
      }
      waitingResumed[callId] = () => _completeReopened(item);
    }
    for (final entry in recovered.entries) {
      waitingResumed.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in resumed.entries) {
      waitingResumed.putIfAbsent(entry.key, () => entry.value);
    }
    if (calls.isEmpty) return null;
    final ctx = await _toolContext(messageId);
    if (ctx == null) {
      // Иначе карточка держит ход: показать её некому, хоста нет.
      for (final entry in waitingResumed.entries) {
        await _appendTool(entry.key, await entry.value());
      }
      await _closeUnanswered(
        messageId,
        await _answeredToolCallIds(),
        'not executed: host not found',
      );
      return TurnEnd.failed;
    }
    return _scheduleCalls(
      calls,
      ctx,
      turn,
      alreadyAnswered: await _answeredToolCallIds(),
      resumed: waitingResumed,
    );
  }

  Future<ToolResult> _completeReopened(ReopenedWait item) async {
    final decision = await item.decision;
    final ctx = await _toolContext(item.run.messageId);
    return _hub.tools.completeWaiting(item.run, decision, ctx);
  }

  Future<void> _closeUnanswered(
    String messageId,
    Set<String> answered,
    String reason,
  ) async {
    final message = await _find(messageId);
    if (message == null) return;
    final calls = [
      for (final call in message.toolCalls)
        if (!answered.contains(call.id))
          LlmToolCall(id: call.id, name: call.name, arguments: call.arguments),
    ];
    await _answerRemaining(calls, 0, reason);
  }

  Future<Set<String>> _answeredToolCallIds() async {
    final messages = await _messages();
    return {
      for (final message in messages)
        if (message.role == MessageRole.tool && message.toolCallId != null)
          message.toolCallId!,
    };
  }

  /// Id вызова для результата. Новые запуски хранят его; старые ищем по имени и аргументам.
  Future<String> _callIdFor(ToolRun run) async {
    final stored = run.toolCallId;
    if (stored != null && stored.isNotEmpty) return stored;
    final message = await _find(run.messageId);
    if (message == null) return run.id;
    for (final call in message.toolCalls) {
      if (call.name == run.toolName && call.arguments == run.argsJson) {
        return call.id;
      }
    }
    if (message.toolCalls.length == 1) return message.toolCalls.single.id;
    return run.id;
  }

  /// Контекст инструмента без сборки запроса к модели: карточка уже задана, ход ещё не у модели.
  /// Проект и профиль политики те же, что у живого хода: иначе подтверждённый после
  /// перезапуска факт некуда писать, а остальные команды батча классифицируются
  /// глобальным профилем и без доверия skills.
  Future<ToolContext?> _toolContext(String messageId) async {
    final chat = await _hub.chats.chat(chatId);
    if (chat == null) return null;
    final host = await _hub.hosts.byId(chat.hostId);
    if (host == null) return null;
    final bound = await _executionContext(chat);
    final limits = await _hub.limits();
    return ToolContext(
      chat: bound.chat,
      messageId: messageId,
      turnUserMessageId: await _turnForAssistant(messageId),
      host: host,
      runtime: _hub.runtimes.forHost(host),
      limits: limits,
      policy: bound.policy,
      onBackgroundDone: _onBackgroundDone,
      project: bound.project,
    );
  }

  /// Пользовательское сообщение, которым открыт ход с ответом [assistantMessageId].
  ///
  /// Инструменты привязываются к последнему user-сообщению с меньшим seq, чем ответ
  /// ассистента (а не к последнему влитому из очереди).
  Future<String?> _turnForAssistant(String assistantMessageId) async {
    final messages = await _messages();
    ChatMessage? assistant;
    for (final message in messages) {
      if (message.id == assistantMessageId) assistant = message;
    }
    if (assistant == null) return null;
    ChatMessage? user;
    for (final message in messages) {
      if (message.role != MessageRole.user || message.seq >= assistant.seq) {
        continue;
      }
      if (user == null || message.seq > user.seq) user = message;
    }
    return user?.id;
  }

  /// Проект и политика хода. Общие для живого шага и возобновления, чтобы
  /// профиль проекта и доверие skills не зависели от того, перезапускали приложение или нет.
  Future<({Chat chat, Project? project, PolicyEngine policy})>
  _executionContext(Chat chat) async {
    var current = chat;
    var project = current.projectId == null
        ? null
        : await _hub.projectStore.byId(current.projectId!);
    if (project == null) {
      project = await _hub.projects.ensureForChat(current);
      if (project != null) {
        current = await _hub.chats.chat(chatId) ?? current;
      }
    }
    return (
      chat: current,
      project: project,
      policy: await _policyFor(current, project),
    );
  }

  /// Профиль проекта заменяет глобальный. Без проекта остаётся глобальный:
  /// у чата без папки своего профиля нет.
  Future<PolicyEngine> _policyFor(Chat chat, Project? project) async {
    final denylist = await _hub.settings.readDenylist();
    var profile = await _hub.settings.readSecurityProfile();
    final profileId = project?.policyProfileId;
    if (profileId != null) {
      final custom = await _hub.policyProfiles.byId(profileId);
      if (custom != null) profile = custom.profile;
    }
    return PolicyEngine(
      classifier: CommandClassifier(denylist: denylist, profile: profile),
      mode: chat.policyMode,
    );
  }

  /// Системное уведомление о событии этого чата. Название чата читается здесь, потому что
  /// оно принадлежит данным сессии. Сбой чтения или показа уведомление не ломает ход агента.
  ///
  /// Пока пользователь отложил чат или включил общую паузу уведомлений,
  /// уведомления молчат: он сам попросил не напоминать, а карточки и сообщения
  /// остаются в чате. Напоминание после срока и один дайджест после паузы
  /// приходят отдельными событиями сервиса внимания, поэтому эта проверка не
  /// может их подавить.
  Future<void> _notify(
    AgentNoticeKind kind, {
    String? detail,
    String? noticeId,
    String? approvalId,
    String? questionId,
    String? eventId,
  }) async {
    if (_hub.isNotificationsPaused || _hub.isAttentionSnoozed(chatId)) {
      return;
    }
    final id =
        noticeId ??
        agentNoticeId(
          kind: kind,
          chatId: chatId,
          approvalId: approvalId,
          questionId: questionId,
          eventId: eventId,
        );
    try {
      final chat = await _hub.chats.chat(chatId);
      // Карточку могли закрыть, пока читалось название.
      if (_isCardNotice(kind) && !_pendingNotices.contains(id)) return;
      await _hub.notifier.notify(
        kind: kind,
        chatTitle: chat?.title ?? '',
        detail: detail,
        chatId: chatId,
        approvalId: approvalId,
        questionId: questionId,
        noticeId: id,
      );
      // Карточку могли закрыть, пока показывалось уведомление: отмена успела
      // пройти раньше платформенного показа, поэтому убираем его повторно.
      if (_isCardNotice(kind) && !_pendingNotices.contains(id)) {
        await _cancelNotice(id);
      }
    } on Object catch (error) {
      _log.warning('notification skipped: $error');
    }
  }

  static bool _isCardNotice(AgentNoticeKind kind) =>
      kind == AgentNoticeKind.approvalNeeded ||
      kind == AgentNoticeKind.questionAsked;

  /// Убирает уведомление закрытой карточки. Решение могло прийти из другого
  /// окна: карточка в UI уже исчезла, а кнопка в трее осталась бы. Для выбора
  /// отката файлов системного уведомления нет.
  void _onResolution(InteractionResolution resolution) {
    final noticeId = switch (resolution) {
      ApprovalResolved(:final requestId) => agentNoticeId(
        kind: AgentNoticeKind.approvalNeeded,
        approvalId: requestId,
      ),
      QuestionResolved(:final questionId) => agentNoticeId(
        kind: AgentNoticeKind.questionAsked,
        questionId: questionId,
      ),
      EditFileChangesResolved() => null,
    };
    if (noticeId == null) return;
    _pendingNotices.remove(noticeId);
    unawaited(_cancelNotice(noticeId));
  }

  Future<void> _cancelNotice(String noticeId) async {
    try {
      await _hub.notifier.cancel(noticeId);
    } on Object catch (error) {
      _log.fine('notification cancel skipped: $error');
    }
  }

  Future<TurnEnd> _loop(CancelToken turn) async {
    _modelOverride = null;
    _autoModelId = null;
    _autoModelResolved = false;
    // Новый ход — новые запросы: первый из них снова покажет оценку, пока
    // провайдер не пришлёт точный usage.
    _exactUsageModels.clear();
    final limits = await _hub.limits();
    final budget = TurnBudget(limits: limits);
    final progress = TurnProgressGuard(repeatLimit: limits.progressRepeatLimit);
    var steps = 0;
    var lengthContinues = 0;
    while (true) {
      if (turn.isCancelled) return TurnEnd.stopped;
      // Пауза действует до нового шага: текущий уже доигран. Очередь и
      // steering остаются, продолжение заберёт их из того же места.
      if (_pauseRequested) return TurnEnd.paused;
      // Шаг и очередь фиксируются до следующего запроса к модели. Падение
      // во время ответа оставит понятный чекпоинт, а не «ход без шага».
      _checkpointStep = steps;
      await _saveCheckpoint();
      await _drainQueue();

      var prepared = await _prepare(limits);
      StepResult step;
      try {
        step = await _streamWithRetry(prepared.request, turn, limits);
      } on LlmFailure catch (failure) {
        // Запрос мог не поместиться в окно модели: пробуем один раз сжатие и повторяем
        // с уже пересобранным запросом. Второй такой ошибки не глотаем, иначе ход
        // будет бесконечно сжимать и повторять одно и то же.
        if (!failure.contextLengthExceeded || turn.isCancelled) rethrow;
        _emit(AgentTextDelta(chatId, '', reset: true));
        _emit(AgentReasoningDelta(chatId, '', reset: true));
        final before = prepared;
        prepared = await _prepare(
          limits,
          forceReason: CompactionReason.overflow,
        );
        step = await _retryAfterCompaction(before, prepared, turn, limits);
      }
      for (final id in prepared.inlineIds) {
        _inlineFiles.remove(id);
      }
      final assistant =
          step.text.isEmpty && step.toolCalls.isEmpty && step.reasoning.isEmpty
          ? null
          : await _append(
              MessageRole.assistant,
              text: step.text,
              reasoning: Redactor.redact(step.reasoning),
              toolCalls: [
                for (final c in step.toolCalls)
                  ToolCallRef(id: c.id, name: c.name, arguments: c.arguments),
              ],
            );
      // Шаг уже записан в БД: живой снимок больше не должен показывать его
      // повторно клиенту, который подключится во время выполнения инструментов.
      _liveText.clear();
      _liveReasoning.clear();
      final usage = step.usage;
      if (usage != null) {
        final model = step.model ?? prepared.model;
        await _recordUsage(
          model,
          usage,
          prepared.limit,
          contextWindowKnown: prepared.contextWindowKnown,
          breakdown: ContextBreakdown.of(
            prepared.request.messages,
            tools: prepared.request.tools,
          ),
        );
        budget.add(
          promptTokens: usage.promptTokens,
          completionTokens: usage.completionTokens,
          costUsd: _costOf(model, usage),
        );
      }
      if (step.model != null && step.model != prepared.model) {
        await _append(MessageRole.event, text: 'model fallback: ${step.model}');
      }
      if (step.stopped || turn.isCancelled) return TurnEnd.stopped;
      if (step.interruptedBySendNow) continue;
      if (step.toolCalls.isEmpty) {
        if (_queue.isNotEmpty) {
          final budgetReason = budget.exceededAt(DateTime.now());
          if (budgetReason != null) {
            _log.info('turn budget reached: $budgetReason');
            return TurnEnd.budget;
          }
          // Если остались только сообщения «на следующий ход», текущий ответ
          // уже финальный: вливаем их сами, иначе следующий запрос к модели
          // ушёл бы без нового пользовательского сообщения. Ход при этом не
          // заканчивается: счётчик шагов и бюджет остаются прежними, а при их
          // исчерпании сообщение заберёт продолжение уже новым ходом.
          // При паузе ничего не трогаем — продолжение начнёт следующий ход.
          if (_pauseRequested) return TurnEnd.paused;
          if (!_queue.items.any(
            (item) => item.kind == QueuedPromptKind.steer,
          )) {
            await _drainQueue(includeQueued: true);
          }
          continue;
        }
        if (_isLengthFinish(step.finishReason)) {
          // Ответ упёрся в лимит вывода. Не выдаём его за полный: просим
          // продолжить, но не бесконечно. Событие остаётся в ленте и контексте.
          if (lengthContinues < ChatSession._maxLengthContinues) {
            lengthContinues++;
            await _append(
              MessageRole.event,
              text: ChatSession._lengthContinueText,
            );
            continue;
          }
          await _append(MessageRole.event, text: ChatSession._lengthFinalText);
        }
        await _notifyActiveSubagents();
        return TurnEnd.completed;
      }

      steps++;
      final messageId = assistant?.id ?? '';
      final model = step.model ?? prepared.model;
      final cap = effectiveStepCap(
        limits: limits,
        provider: providerDescriptorOf(model, _hub.llm.providers),
      );
      if (cap != null && steps > cap) {
        _log.info('step cap reached: $steps > $cap for $model');
        await _answerRemaining(step.toolCalls, 0, ChatSession._notExecutedText);
        return TurnEnd.stepLimit;
      }
      final budgetReason = budget.exceededAt(DateTime.now());
      if (budgetReason != null) {
        _log.info('turn budget reached: $budgetReason');
        await _answerRemaining(step.toolCalls, 0, ChatSession._notExecutedText);
        return TurnEnd.budget;
      }

      final toolCtx = ToolContext(
        chat: prepared.chat,
        messageId: messageId,
        turnUserMessageId: await _turnForAssistant(messageId),
        host: prepared.host,
        runtime: prepared.runtime,
        limits: limits,
        policy: prepared.policy,
        onBackgroundDone: _onBackgroundDone,
        project: prepared.project,
      );
      var progressStop = false;
      var progressWarn = false;
      final scheduled = await _scheduleCalls(
        step.toolCalls,
        toolCtx,
        turn,
        onCommitted: (call, result) {
          final verdict = progress.record(
            tool: call.name,
            arguments: call.arguments,
            result: result.text,
            isError: result.isError,
          );
          if (verdict == ProgressVerdict.stop) {
            progressStop = true;
          } else if (verdict == ProgressVerdict.warn) {
            progressWarn = true;
          }
        },
      );
      if (scheduled != null) {
        if (scheduled == TurnEnd.completed) await _notifyActiveSubagents();
        return scheduled;
      }
      if (progressStop) {
        _log.warning('no progress: repeated ${progress.lastAction}');
        return TurnEnd.stalled;
      }
      if (progressWarn) {
        await _append(MessageRole.event, text: ChatSession._stallWarningText);
      }
    }
  }

  /// Мягко напоминает, что часть работы ещё идёт в фоне. Ход не блокируем.
  Future<void> _notifyActiveSubagents() async {
    final active = _hub.subagents.activeFor(chatId);
    if (active.isEmpty) return;
    await _append(
      MessageRole.event,
      text:
          '${active.length} subagent(s) are still running; '
          'their results will arrive as events.',
    );
  }

  /// Батч вызовов одного шага. null — все результаты записаны, цикл модели продолжается.
  Future<TurnEnd?> _scheduleCalls(
    List<LlmToolCall> calls,
    ToolContext ctx,
    CancelToken turn, {
    Set<String> alreadyAnswered = const {},
    Map<String, Future<ToolResult> Function()> resumed = const {},
    void Function(LlmToolCall call, ToolResult result)? onCommitted,
  }) async {
    final workspace = commandWorkspace(ctx.host, ctx.chat.workspace);
    final end = await ToolScheduler.run(
      calls: calls,
      workspace: workspace,
      policy: ctx.policy,
      hostKind: ctx.host.kind,
      cancel: turn,
      canonicalize: (path) =>
          _canonicalToolPath(ctx.runtime, path, cwd: workspace),
      alreadyAnswered: alreadyAnswered,
      resumed: resumed,
      execute: (call) => _executeToolWithIntent(call, ctx),
      commit: (call, result) async {
        await _appendTool(call.id, result);
        // Результат мог прийти из уже подтверждённой карточки или из
        // планировщика, который закрыл вызов без выполнения. Журнал
        // намерений должен знать итог в любом случае.
        await _markIntentDone(call, ctx, result);
        // Инструмент мог изменить AGENTS.md или skills: снимок workspace
        // перечитается на следующем шаге, а не останется устаревшим.
        if (_mayChangeWorkspace(call.name)) {
          _workspaceDirty = true;
          // Путь мог быть перемещён или удалён: канонические ключи устарели.
          _canonicalPathCache.clear();
        }
        onCommitted?.call(call, result);
      },
    );
    return switch (end) {
      ToolScheduleEnd.done => null,
      ToolScheduleEnd.finish => TurnEnd.completed,
      ToolScheduleEnd.cancelled => TurnEnd.stopped,
    };
  }

  /// Ключ файла на этом Host: `~` и симлинки раскрыты. null — планировщик
  /// не отличает путь от остальных файлов и не пускает запись рядом с ним.
  ///
  /// Ответ кэшируется на ход: один и тот же путь планировщик проверяет
  /// несколько раз, а для SSH каждый вызов — сетевой round-trip. Кэш
  /// сбрасывается в [_beginTurn], потому что файлы между ходами могли измениться.
  Future<String?> _canonicalToolPath(
    HostRuntime runtime,
    String path, {
    required String cwd,
  }) async {
    final key = '$cwd\u0000$path';
    if (_canonicalPathCache.containsKey(key)) {
      return _canonicalPathCache[key];
    }
    String? canonical;
    try {
      final run = await captureOp(runtime, CanonicalPathOp(path), cwd: cwd);
      canonical = run.ok ? _singleLine(run.stdout) : null;
    } on Object {
      canonical = null;
    }
    // Ошибку и пустой ответ не кэшируем: следующий вызов может пройти после
    // временного сбоя Host, а закэшированный null навсегда сделал бы путь
    // неоднозначным до конца хода.
    if (canonical != null) _canonicalPathCache[key] = canonical;
    return canonical;
  }

  /// Одна непустая строка из вывода или null. Многострочный ответ не годится
  /// в ключ файла: планировщик не сможет отличить путь от остальных.
  static String? _singleLine(String stdout) {
    final text = stdout.trim();
    if (text.isEmpty || text.contains('\n')) return null;
    return text;
  }

  Future<void> _appendTool(String callId, ToolResult result) => _append(
    MessageRole.tool,
    text: Redactor.redact(result.text),
    toolCallId: callId,
  );

  /// Может ли вызов изменить файлы workspace: AGENTS.md, skills или другие
  /// файлы, которые попадают в снимок контекста.
  ///
  /// Плагины и MCP — внешний код, поэтому их вызовы инвалидируют снимок
  /// консервативно: даже если конкретный инструмент только читает, лишнее
  /// перечитывание дешевле, чем устаревшие инструкции. Субагент тоже может
  /// менять файлы, поэтому `delegate_task` и `wait_subagent` входят в список.
  static bool _mayChangeWorkspace(String name) =>
      _mutatingTools.contains(name) ||
      name.startsWith('plugin_') ||
      name.startsWith('mcp_');

  /// Инструменты, после которых снимок workspace (AGENTS.md, skills) может
  /// устареть. Список намеренно шире точного: лишнее перечитывание снимка
  /// дешевле, чем устаревшие инструкции в контексте.
  static const _mutatingTools = {
    ToolNames.writeFile,
    ToolNames.editFile,
    ToolNames.applyPatch,
    ToolNames.deleteFile,
    ToolNames.movePath,
    ToolNames.copyPath,
    ToolNames.makeDir,
    ToolNames.runCommand,
    ToolNames.stopRun,
    ToolNames.delegateTask,
    ToolNames.waitSubagent,
  };
}
