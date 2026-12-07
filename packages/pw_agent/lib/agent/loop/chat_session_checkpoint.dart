part of 'chat_session.dart';

/// Durable turn: чекпоинт, журнал намерений и восстановление после падения.
///
/// Главное правило: продолжение не повторяет side effects вслепую. Вызов,
/// который успел начаться, не запускается заново, а его результат из журнала
/// дописывается в ленту. Опасный вызов без доказанного завершения получает
/// ошибку и требует нового решения пользователя.
extension ChatSessionCheckpoint on ChatSession {
  static const _interruptedTurnText =
      'the turn was interrupted: the application closed while the agent was '
      'working. Completed work is kept; actions that may have run are not '
      'repeated automatically.';
  static const _notRepeatedText =
      'not executed again after restart: the call may already have run. '
      'Ask the user before repeating it.';
  static const _dismissedText =
      'not executed: the interrupted turn was dismissed; the user started a '
      'new turn';

  /// Принимает оставшийся от прошлого процесса ход.
  ///
  /// Новый процесс не запускает работу сам. Статус `running` превращается в
  /// `interrupted`, проблема попадает во «Входящие», а чекпоинт остаётся до
  /// явного продолжения или отказа. Повторный вызов безопасен: уже
  /// прерванный ход не создаёт вторую проблему.
  Future<void> recoverAfterRestart() async {
    if (_running) return;
    var checkpoint = await _hub.chats.turnCheckpoint(chatId);
    final now = DateTime.now();
    if (checkpoint == null) {
      final messages = await _hub.chats.messages(chatId);
      final assistant = _unfinishedAssistant(messages);
      if (assistant == null) return;
      final waiting = await _hub.chats.waitingRuns(chatId);
      checkpoint = TurnCheckpoint(
        chatId: chatId,
        turnId: await _lastUserId(messages),
        status: TurnCheckpointStatus.interrupted,
        pendingRunIds: [for (final run in waiting) run.id],
        interruptedAt: now,
        interruption: 'the application closed during the turn',
        startedAt: messages.isEmpty ? now : messages.first.createdAt,
        updatedAt: now,
        // Лента могла быть создана до появления журнала намерений: опасный
        // вызов без записи нельзя считать невыполненным.
        writeAhead: false,
      );
      await _hub.chats.saveTurnCheckpoint(checkpoint);
      await _recordInterruptedAttention(now);
      await _appendInterruptedNotice();
    } else if (checkpoint.status == TurnCheckpointStatus.running) {
      final messages = await _hub.chats.messages(chatId);
      final hasWork =
          _unfinishedAssistant(messages) != null || checkpoint.queue.isNotEmpty;
      if (!hasWork) {
        // Процесс упал уже после финального ответа, но до очистки чекпоинта.
        // Продолжать нечего: предложение заставило бы модель ответить ещё раз.
        await _hub.chats.clearTurnCheckpoint(chatId);
        _clearRecovery();
        return;
      }
      checkpoint = checkpoint.copyWith(
        status: TurnCheckpointStatus.interrupted,
        interruptedAt: now,
        interruption: 'the application closed during the turn',
        updatedAt: now,
      );
      await _hub.chats.saveTurnCheckpoint(checkpoint);
      await _recordInterruptedAttention(now);
      await _appendInterruptedNotice();
    }
    await _acceptCheckpointOffer(checkpoint);
  }

  /// Загружает предложение продолжить при открытии чата, но не запускает ход.
  Future<void> _loadCheckpointOffer() async {
    if (_running) return;
    final checkpoint = await _hub.chats.turnCheckpoint(chatId);
    if (checkpoint == null) {
      // Старая база могла не иметь чекпоинта, но незакрытый шаг в ленте уже
      // есть. Такой ход тоже нельзя запускать сам: собираем предложение.
      final messages = await _hub.chats.messages(chatId);
      if (_unfinishedAssistant(messages) == null) {
        _clearRecovery();
        return;
      }
      await recoverAfterRestart();
      return;
    }
    if (checkpoint.status == TurnCheckpointStatus.running) {
      // Сессии в памяти нет, но запись говорит «выполняется»: это остаток
      // прошлого процесса, а не живой ход.
      await recoverAfterRestart();
      return;
    }
    await _acceptCheckpointOffer(checkpoint);
  }

  /// Показывает сохранённый ход и восстанавливает видимую очередь.
  Future<void> _acceptCheckpointOffer(TurnCheckpoint checkpoint) async {
    _checkpoint = checkpoint;
    _turnId = checkpoint.turnId;
    _turnOrigin = checkpoint.origin;
    _checkpointStep = checkpoint.step;
    _currentToolName = checkpoint.currentToolName;
    _paused = checkpoint.status == TurnCheckpointStatus.paused;
    // Очередь должна быть видна сразу: после падения пользователь не должен
    // заново печатать то, что уже стояло в очереди. Повтор по id безопасен.
    for (final item in checkpoint.queue) {
      _queue.restore(item);
    }
    // Пауза уже показывает свой баннер «Продолжить»: второе предложение
    // восстановления выглядело бы дублем. Прерванный ход, наоборот, без
    // отдельного recovery не отличить от обычного завершения.
    _recovery = checkpoint.status == TurnCheckpointStatus.paused
        ? null
        : await _buildRecovery(checkpoint);
    _queueRevision++;
    _emit(AgentQueueChanged(chatId, _queue.items, revision: _queueRevision));
    _emitSnapshot();
  }

  /// Продолжает сохранённый ход или начинает новый, если его нет.
  Future<void> _continueFromRecoveryOrStart() async {
    if (_recovery == null && _checkpoint == null) {
      await _loadCheckpointOffer();
    }
    final checkpoint = _checkpoint;
    if (checkpoint != null &&
        checkpoint.status != TurnCheckpointStatus.running) {
      await _continueCheckpoint(checkpoint);
      return;
    }
    _pauseRequested = false;
    _pauseOrigin = null;
    _beginTurn();
    _turnId = null;
    await _saveCheckpoint();
    if (_queue.isNotEmpty) await _drainQueue(includeQueued: true);
    unawaited(_runTurn());
  }

  /// Запускает продолжение по чекпоинту.
  Future<void> _continueCheckpoint(TurnCheckpoint checkpoint) async {
    _pauseRequested = false;
    _pauseOrigin = null;
    _turnId = checkpoint.turnId;
    _turnOrigin = checkpoint.origin;
    _checkpointStep = checkpoint.step;
    _currentToolName = checkpoint.currentToolName;
    _recovery = null;
    // Повторный вход в тот же процесс уже держит очередь в памяти. После
    // падения её принёс чекпоинт; повтор по id безопасен.
    for (final item in checkpoint.queue) {
      _queue.restore(item);
    }
    _beginTurn();
    await _saveCheckpoint(status: TurnCheckpointStatus.running);
    // Очередь следующего хода вливается до первого запроса, как у обычного
    // продолжения: иначе модель получила бы вопрос без новых данных.
    if (_queue.isNotEmpty) await _drainQueue(includeQueued: true);
    final turn = _turnCancel = CancelToken();
    unawaited(
      _finishTurn(() async {
        final end = await _resumeCheckpointTurn(checkpoint, turn);
        if (end != null) return end;
        return _loop(turn);
      }),
    );
  }

  /// Восстанавливает незакрытый шаг и возвращает к обычному циклу.
  ///
  /// Завершённые намерения дописываются из журнала, недоказанные опасные
  /// вызовы не выполняются, а безопасное чтение можно повторить.
  Future<TurnEnd?> _resumeCheckpointTurn(
    TurnCheckpoint checkpoint,
    CancelToken turn,
  ) async {
    final messages = await _messages();
    final assistant = _unfinishedAssistant(messages);
    if (assistant == null) return null;
    final intents = checkpoint.turnId == null
        ? const <TurnToolIntent>[]
        : await _hub.chats.toolIntents(chatId, checkpoint.turnId!);
    final intentByCall = {for (final intent in intents) intent.callId: intent};
    final runs = await _hub.chats.toolRunsForMessages([assistant.id]);
    final runByCall = <String, ToolRun>{};
    for (final run in runs) {
      runByCall[await _callIdFor(run)] = run;
    }
    final answered = _toolResultIds(messages);
    // Уже закрытые вызовы: ответы из ленты и результаты, дописанные в этом
    // проходе. `finish` не должен закрывать их второй раз и оставлять дубль.
    final handled = <String>{...answered};
    // Запуски, которые ждут решения. Карточки открываем после прохода: если
    // раньше встретится `finish`, регистрировать их уже незачем.
    final waitingRuns = <ToolRun>[];
    final recovered = <String, Future<ToolResult> Function()>{};
    final resumed = <String, Future<ToolResult> Function()>{};
    for (final callRef in assistant.toolCalls) {
      if (answered.contains(callRef.id)) continue;
      final call = LlmToolCall(
        id: callRef.id,
        name: callRef.name,
        arguments: callRef.arguments,
      );
      final intent = intentByCall[call.id];
      final run = runByCall[call.id];
      if (run != null &&
          (run.status == ToolRunStatus.waitingApproval ||
              run.status == ToolRunStatus.waitingUser)) {
        waitingRuns.add(run);
        continue;
      }
      if (intent != null) {
        switch (intent.status) {
          case TurnToolIntentStatus.done:
            final result = ToolResult(
              intent.resultText ?? '',
              isError: intent.resultError,
              finish: intent.resultFinish,
            );
            await _appendTool(call.id, result);
            handled.add(call.id);
            if (result.finish) {
              await _closeAfterFinish(call, assistant, handled);
              return TurnEnd.completed;
            }
          case TurnToolIntentStatus.skipped:
            await _appendTool(
              call.id,
              ToolResult(intent.resultText ?? 'not executed'),
            );
            handled.add(call.id);
          case TurnToolIntentStatus.running:
            if (run != null) {
              // Процесс уже не жив: StartupRecovery перевёл запуск в
              // interrupted. Повторно не вызываем даже безопасное чтение:
              // результат запуска надёжнее новой попытки.
              recovered[call.id] = () async => _recoveredResult(run);
            } else if (intent.destructive) {
              await _appendTool(
                call.id,
                const ToolResult(_notRepeatedText, isError: true),
              );
              handled.add(call.id);
            } else {
              // Чтение без следа запуска можно безопасно повторить.
              resumed[call.id] = () => _replayRead(call, assistant.id, intent);
            }
          case TurnToolIntentStatus.pending:
            // Намерение записано, но выполнение не начиналось.
            break;
        }
        continue;
      }
      if (run != null) {
        // Старый запуск без журнала намерений. Его результат — единственное
        // доказательство того, что происходило до падения.
        recovered[call.id] = () async => _recoveredResult(run);
      } else if (!checkpoint.writeAhead && _isDestructive(call)) {
        await _appendTool(
          call.id,
          const ToolResult(_notRepeatedText, isError: true),
        );
        handled.add(call.id);
      }
    }
    final waiting = <ReopenedWait>[];
    for (final run in waitingRuns) {
      waiting.add(await _hub.tools.reopenWaiting(run));
    }
    return _resumeMessage(
      assistant.id,
      waiting,
      turn,
      recovered: recovered,
      resumed: resumed,
    );
  }

  /// Закрывает вызовы после `finish`, которые уже не должны выполняться.
  Future<void> _closeAfterFinish(
    LlmToolCall finished,
    ChatMessage assistant,
    Set<String> handled,
  ) async {
    for (final call in assistant.toolCalls) {
      if (call.id == finished.id || handled.contains(call.id)) continue;
      await _appendTool(
        call.id,
        const ToolResult('not executed: the task was finished'),
      );
    }
  }

  /// Повторяет безопасное чтение, записывая намерение заново.
  Future<ToolResult> _replayRead(
    LlmToolCall call,
    String messageId,
    TurnToolIntent intent,
  ) async {
    final ctx = await _toolContext(messageId);
    if (ctx == null) {
      return const ToolResult('host not found', isError: true);
    }
    return _executeToolWithIntent(call, ctx, existing: intent);
  }

  /// Связывает ход с пользовательским сообщением до записи намерений.
  ///
  /// Продолжение после лимита шагов и событийный ход не пишут нового
  /// сообщения, поэтому [_turnId] остаётся пустым. Намерения ключуются по
  /// `ctx.turnUserMessageId`; чекпоинт должен хранить тот же id, иначе после
  /// падения журнал не найдётся и опасный вызов выполнится заново.
  Future<void> _bindTurnId(String turnId) async {
    if (_turnId == turnId) return;
    _turnId = turnId;
    await _saveCheckpoint();
  }

  /// Выполняет вызов, сохраняя намерение до старта и результат после.
  Future<ToolResult> _executeToolWithIntent(
    LlmToolCall call,
    ToolContext ctx, {
    TurnToolIntent? existing,
  }) async {
    final turnId = _turnId ?? ctx.turnUserMessageId;
    if (turnId == null) {
      // Ход без пользовательского сообщения (служебное событие) не переживёт
      // восстановление, но обычное выполнение прерывать из-за этого нельзя.
      return _hub.tools.execute(call, ctx);
    }
    // Идентификатор хода попадает в чекпоинт до намерения: восстановление
    // ищет журнал именно по `turnId` чекпоинта.
    await _bindTurnId(turnId);
    final now = DateTime.now();
    final pending =
        existing ??
        TurnToolIntent(
          chatId: chatId,
          turnId: turnId,
          callId: call.id,
          toolName: call.name,
          status: TurnToolIntentStatus.pending,
          destructive: _isDestructiveCall(call, ctx),
          createdAt: now,
          updatedAt: now,
        );
    if (existing == null) await _hub.chats.saveToolIntent(pending);
    final running = pending.copyWith(
      status: TurnToolIntentStatus.running,
      updatedAt: now,
    );
    await _hub.chats.saveToolIntent(running);
    _currentToolName = call.name;
    await _saveCheckpoint();
    try {
      final result = await _hub.tools.execute(call, ctx);
      await _hub.chats.saveToolIntent(
        running.copyWith(
          status: TurnToolIntentStatus.done,
          // В журнале намерений не должно быть секретов: результат переживёт
          // ход в базе и будет дописан в ленту после падения демона.
          resultText: Redactor.redact(result.text),
          resultError: result.isError,
          resultFinish: result.finish,
          updatedAt: DateTime.now(),
        ),
      );
      return result;
    } on Object catch (error) {
      // Scheduler превратит это в результат вызова. Сохраняем тот же текст,
      // чтобы после падения восстановление не выполнило вызов заново.
      await _hub.chats.saveToolIntent(
        running.copyWith(
          status: TurnToolIntentStatus.done,
          resultText: Redactor.redact('tool failed: $error'),
          resultError: true,
          updatedAt: DateTime.now(),
        ),
      );
      rethrow;
    } finally {
      _currentToolName = null;
      unawaited(_saveCheckpoint());
    }
  }

  /// Записывает итог вызова, даже если он пришёл из карточки или был
  /// закрыт планировщиком без выполнения.
  Future<void> _markIntentDone(
    LlmToolCall call,
    ToolContext ctx,
    ToolResult result,
  ) async {
    final turnId = _turnId ?? ctx.turnUserMessageId;
    if (turnId == null) return;
    await _bindTurnId(turnId);
    final now = DateTime.now();
    try {
      await _hub.chats.saveToolIntent(
        TurnToolIntent(
          chatId: chatId,
          turnId: turnId,
          callId: call.id,
          toolName: call.name,
          status: TurnToolIntentStatus.done,
          destructive: _isDestructiveCall(call, ctx),
          resultText: Redactor.redact(result.text),
          resultError: result.isError,
          resultFinish: result.finish,
          createdAt: now,
          updatedAt: now,
        ),
      );
    } on Object catch (error) {
      // Итог уже лежит в ленте: без записи намерения ход завершится
      // обычно, а восстановление просто не будет знать деталей вызова.
      _log.warning('tool intent result skipped: $error');
    }
  }

  /// Вызов может изменить Host, настройки или отложенные задачи.
  bool _isDestructiveCall(LlmToolCall call, ToolContext ctx) {
    if (!_hub.tools.isBuiltinTool(call.name)) return true;
    final effect = toolEffectFor(
      call,
      workspace: ctx.chat.workspace,
      policy: ctx.policy,
      hostKind: ctx.host.kind,
    );
    return effect.hostWrite ||
        effect.fileWrites.isNotEmpty ||
        effect.sessionWrite ||
        effect.tasksWrite ||
        effect.hostsWrite ||
        effect.settingsWrite;
  }

  /// Проверка без контекста: нужна для старой ленты, где контекст ещё не
  /// собран. Неизвестный или внешний вызов считается опасным.
  bool _isDestructive(LlmToolCall call) {
    if (!_hub.tools.isBuiltinTool(call.name)) return true;
    // Эффект по имени и аргументам не требует Host: для восстановления
    // достаточно консервативной оценки.
    final effect = toolEffectFor(
      call,
      workspace: null,
      policy: PolicyEngine(
        classifier: CommandClassifier(denylist: const []),
        mode: PolicyMode.ask,
      ),
      hostKind: HostKind.local,
    );
    return effect.hostWrite ||
        effect.fileWrites.isNotEmpty ||
        effect.sessionWrite ||
        effect.tasksWrite ||
        effect.hostsWrite ||
        effect.settingsWrite;
  }

  /// Отказывается от сохранённого хода.
  Future<void> dismissRecovery() async {
    if (_running) {
      throw const AgentApiException(
        409,
        'chat_running',
        'the chat is still running',
      );
    }
    final checkpoint = _checkpoint ?? await _hub.chats.turnCheckpoint(chatId);
    if (checkpoint == null) {
      _clearRecovery();
      return;
    }
    await _closeDanglingCalls();
    await _hub.chats.clearTurnCheckpoint(chatId);
    await _hub.chats.clearAttention(chatId);
    _clearRecovery();
    _checkpointStep = 0;
    _currentToolName = null;
    _turnId = null;
    _turnOrigin = null;
    _paused = false;
    _emitSnapshot();
  }

  /// Новый ввод или перегенерация отменяет прерванный ход.
  Future<void> _abandonCheckpointForNewTurn() async {
    final checkpoint = _checkpoint ?? await _hub.chats.turnCheckpoint(chatId);
    if (checkpoint != null) {
      await _closeDanglingCalls();
      await _hub.chats.clearTurnCheckpoint(chatId);
      await _hub.chats.clearAttention(chatId);
    }
    _clearRecovery();
    // Поля прошлого хода не должны попасть в чекпоинт нового: иначе плашка
    // восстановления покажет чужой шаг и инструмент, а подпись источника
    // припишет новый ход прежнему устройству.
    _checkpointStep = 0;
    _currentToolName = null;
    _turnId = null;
    _turnOrigin = null;
    _paused = false;
  }

  /// Закрывает вызовы, у которых нет результата, чтобы следующий ход не
  /// унаследовал висящий tool call.
  Future<void> _closeDanglingCalls() async {
    final messages = await _hub.chats.messages(chatId);
    final assistant = _unfinishedAssistant(messages);
    if (assistant == null) return;
    final answered = _toolResultIds(messages);
    for (final call in assistant.toolCalls) {
      if (answered.contains(call.id)) continue;
      await _appendTool(call.id, const ToolResult(_dismissedText));
    }
  }

  Future<void> _recordInterruptedAttention(DateTime at) => _hub.chats
      .recordAttention(chatId, ChatAttentionTurn.interrupted, occurredAt: at);

  Future<void> _appendInterruptedNotice() async {
    try {
      await _append(MessageRole.event, text: _interruptedTurnText);
    } on Object catch (error) {
      // Событие только объясняет состояние. Чекпоинт и входящие уже
      // записаны, поэтому сбой записи строки не отменяет восстановление.
      _log.warning('interrupted turn notice skipped: $error');
    }
  }

  /// Сохраняет чекпоинт текущего хода. Ошибки не валят ход: история и
  /// запуски инструментов остаются источником истины, а без чекпоинта
  /// восстановление просто не предложит продолжение.
  Future<void> _saveCheckpoint({TurnCheckpointStatus? status}) async {
    final previous = _checkpointChain;
    final next = () async {
      await previous;
      await _writeCheckpoint(status: status);
    }();
    _checkpointChain = next.catchError((Object error, StackTrace stack) {
      _log.warning('turn checkpoint write skipped: $error', error, stack);
    });
    await _checkpointChain;
  }

  Future<void> _writeCheckpoint({TurnCheckpointStatus? status}) async {
    final existing = _checkpoint;
    final resolved =
        status ??
        (existing?.status == TurnCheckpointStatus.paused && !_running
            ? TurnCheckpointStatus.paused
            : _running
            ? TurnCheckpointStatus.running
            : _recovery?.status);
    if (resolved == null) return;
    final now = DateTime.now();
    final queue = <QueuedPrompt>[];
    final seen = <String>{};
    for (final item in [..._persistingQueue, ..._queue.items]) {
      final key = item.id.isEmpty
          ? '${item.text}\u0000${item.isEvent}'
          : item.id;
      if (!seen.add(key)) continue;
      queue.add(item);
    }
    final waiting = await _hub.chats.waitingRuns(chatId);
    final checkpoint = TurnCheckpoint(
      chatId: chatId,
      turnId: _turnId ?? existing?.turnId,
      status: resolved,
      step: _checkpointStep,
      currentToolName: _currentToolName ?? existing?.currentToolName,
      queue: queue,
      pendingRunIds: [for (final run in waiting) run.id],
      interruptedAt: resolved == TurnCheckpointStatus.interrupted
          ? existing?.interruptedAt ?? now
          : null,
      interruption: resolved == TurnCheckpointStatus.interrupted
          ? existing?.interruption ?? 'the application closed during the turn'
          : null,
      origin: _pauseOrigin ?? _turnOrigin ?? existing?.origin,
      writeAhead: existing?.writeAhead ?? true,
      startedAt: existing?.startedAt ?? now,
      updatedAt: now,
    );
    await _hub.chats.saveTurnCheckpoint(checkpoint);
    _checkpoint = checkpoint;
    if (!_running && _recovery != null) {
      _recovery = await _buildRecovery(checkpoint);
      _emitSnapshot();
    }
  }

  Future<TurnRecovery> _buildRecovery(TurnCheckpoint checkpoint) async {
    final waiting = await _hub.chats.waitingRuns(chatId);
    return TurnRecovery(
      chatId: chatId,
      status: checkpoint.status,
      turnId: checkpoint.turnId,
      step: checkpoint.step,
      currentToolName: checkpoint.currentToolName,
      queueLength: checkpoint.queue.length,
      pendingApprovals: waiting
          .where((run) => run.status == ToolRunStatus.waitingApproval)
          .length,
      pendingQuestions: waiting
          .where((run) => run.status == ToolRunStatus.waitingUser)
          .length,
      interruptedAt: checkpoint.interruptedAt,
      interruption: checkpoint.interruption,
      origin: checkpoint.origin,
    );
  }

  Future<String?> _lastUserId(List<ChatMessage> messages) async {
    for (final message in messages.reversed) {
      if (message.role == MessageRole.user) return message.id;
    }
    return null;
  }

  void _clearRecovery() {
    _checkpoint = null;
    _recovery = null;
  }

  void _emitSnapshot() {
    _emit(
      AgentTurnSnapshot(
        chatId,
        text: _liveText.toString(),
        reasoning: _liveReasoning.toString(),
        isRunning: _running,
        paused: _paused,
        pauseRequested: _pauseRequested,
        recovery: _recovery,
      ),
    );
  }
}
