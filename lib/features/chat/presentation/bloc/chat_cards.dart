part of 'chat_bloc.dart';

/// Карточки подтверждения, вопросов и правок файлов.
///
/// Контроллер отвечает за разрешение карточек и черновики ответов; подписки
/// на события и закрытие блока остаются у блока.
final class _ChatCardController {
  _ChatCardController(this._bloc);

  final ChatBlocBase _bloc;

  ChatState get state => _bloc.state;
  bool get isClosed => _bloc.isClosed;

  ChatApi get _hub => _bloc._hub;
  ChatOutbox? get outbox => _bloc.outbox;
  String get outboxProfile => _bloc.outboxProfile;
  Map<String, Timer> get _interactionDraftTimers =>
      _bloc._interactionDraftTimers;
  Map<String, _PendingInteractionDraft> get _pendingInteractionDrafts =>
      _bloc._pendingInteractionDrafts;
  Map<String, int> get _interactionDraftRetries =>
      _bloc._interactionDraftRetries;
  Map<String, int> get _interactionDraftRevisions =>
      _bloc._interactionDraftRevisions;
  Set<String> get _locallyResolvedCards => _bloc._locallyResolvedCards;
  Set<String> get _savingInteractionDrafts => _bloc._savingInteractionDrafts;

  List<PendingAction> _outboxActions(String? chatId) =>
      _bloc._outboxActions(chatId);
  ChatState _cardsSnapshot(ChatState from, String chatId) =>
      _bloc._cardsSnapshot(from, chatId);
  InteractionDraft? _interactionDraftOf(
    ChatState from,
    InteractionDraftKind kind,
    String cardId,
  ) => _bloc._interactionDraftOf(from, kind, cardId);
  ChatState _withInteractionDraft(
    ChatState from,
    InteractionDraftKind kind,
    String cardId,
    InteractionDraft draft,
  ) => _bloc._withInteractionDraft(from, kind, cardId, draft);
  Map<String, InteractionDraftConflict> _withoutInteractionDraftConflict(
    Map<String, InteractionDraftConflict> conflicts,
    String cardId,
  ) => _bloc._withoutInteractionDraftConflict(conflicts, cardId);
  void _scheduleInteractionDraftSave(_PendingInteractionDraft pending) =>
      _bloc._scheduleInteractionDraftSave(pending);
  void _rebasePendingInteractionDraft(String cardId, int revision) =>
      _bloc._rebasePendingInteractionDraft(cardId, revision);

  Future<void> _onApproval(
    ChatApprovalAnswered event,
    Emitter<ChatState> emit,
  ) async {
    _interactionDraftTimers.remove(event.requestId)?.cancel();
    _pendingInteractionDrafts.remove(event.requestId);
    _interactionDraftRetries.remove(event.requestId);
    final chatId = state.chatId;
    _locallyResolvedCards.add(event.requestId);
    try {
      await _hub.broker.resolveApproval(event.requestId, event.decision);
    } on Object catch (error) {
      _locallyResolvedCards.remove(event.requestId);
      final store = outbox;
      if (store != null && chatId != null && isOutboxTransportFailure(error)) {
        final request = state.approvals
            .where((item) => item.id == event.requestId)
            .firstOrNull;
        // Опасное действие нельзя подтверждать «вслепую»: пока связи не было,
        // карточка могла описывать уже другой шаг. Запись сразу помечается
        // отменённой и объясняет, что нужно подключиться.
        final needsNetwork = request?.risk == ApprovalRisk.destructive;
        await store.enqueue(
          PendingAction.approval(
            id: const Uuid().v4(),
            profileId: outboxProfile,
            chatId: chatId,
            createdAt: DateTime.now().toUtc(),
            requestId: event.requestId,
            decision: event.decision,
            title: request?.toolName ?? event.requestId,
            detail: request?.summary,
            state: needsNetwork
                ? PendingActionState.cancelled
                : PendingActionState.pending,
            cancelReason: needsNetwork
                ? PendingCancelReason.requiresNetwork
                : null,
          ),
        );
        if (isClosed) return;
        emit(state.copyWith(pendingActions: _outboxActions(chatId)));
        return;
      }
      // Решение не принято: карточка остаётся, и пользователь должен узнать,
      // почему. Иначе 403 на опасное действие с недоверенного устройства
      // терялся бы в необработанном future.
      AppLog.root.warning('cannot resolve approval ${event.requestId}', error);
      if (isClosed) return;
      emit(
        state.copyWith(
          failure: error is AgentApiException ? error.userMessage : '$error',
          failureModelMissing: false,
          approvals: chatId == null
              ? null
              : _hub.broker.pendingApprovals(chatId),
        ),
      );
      return;
    }
    if (isClosed || chatId == null) return;
    emit(
      _cardsSnapshot(
        state,
        chatId,
      ).copyWith(pendingActions: _outboxActions(chatId)),
    );
  }

  void _onQuestion(ChatQuestionAnswered event, Emitter<ChatState> emit) {
    final chatId = state.chatId;
    if (chatId == null) return;
    _interactionDraftTimers.remove(event.questionId)?.cancel();
    _pendingInteractionDrafts.remove(event.questionId);
    _interactionDraftRetries.remove(event.questionId);
    _locallyResolvedCards.add(event.questionId);
    _hub.broker.answer(event.questionId, event.text);
    emit(_cardsSnapshot(state, chatId));
  }

  /// Текст поля ответа изменился на этом экране.
  ///
  /// Состояние обновляется сразу: док может перестроиться, а текст должен
  /// остаться. На сервер уходит отложенная запись, чтобы набор не превращался
  /// в поток запросов.
  void _onInteractionDraftEdited(
    ChatInteractionDraftEdited event,
    Emitter<ChatState> emit,
  ) {
    final chatId = state.chatId;
    if (chatId == null || state.readOnly) return;
    final current = _interactionDraftOf(state, event.kind, event.cardId);
    if (current == null) return;
    // Пользователь продолжил печатать поверх конфликта: его текст и есть
    // выбор «оставить моё», но ревизию берём серверную, иначе следующая
    // запись снова получит 409.
    final conflict = state.interactionDraftConflicts[event.cardId];
    final revision = conflict?.remote.revision ?? current.revision;
    _interactionDraftRevisions[event.cardId] = revision;
    final draft = current.copyWith(
      text: event.text,
      revision: revision,
      own: true,
      updatedAt: DateTime.now().toUtc(),
    );
    emit(
      _withInteractionDraft(state, event.kind, event.cardId, draft).copyWith(
        interactionDraftConflicts: _withoutInteractionDraftConflict(
          state.interactionDraftConflicts,
          event.cardId,
        ),
      ),
    );
    _scheduleInteractionDraftSave(
      _PendingInteractionDraft(
        kind: event.kind,
        cardId: event.cardId,
        chatId: chatId,
        text: event.text,
        revision: revision,
      ),
    );
  }

  /// Пользователь оставил свой текст после конфликта.
  void _onInteractionDraftKeepLocal(
    ChatInteractionDraftKeepLocal event,
    Emitter<ChatState> emit,
  ) {
    final chatId = state.chatId;
    final conflict = state.interactionDraftConflicts[event.cardId];
    final current = _interactionDraftOf(state, event.kind, event.cardId);
    // Переданный чат принимает решения только другой экран, а следящий экран
    // вообще не участвует в решении: запись черновика сервер отклонит, и
    // повторять её бессмысленно.
    if (chatId == null || state.readOnly) return;
    if (conflict == null || current == null) return;
    // Текст берём из состояния, а не из снимка конфликта: пока пользователь
    // читал баннер, он мог продолжить печатать.
    final text = current.text;
    final draft = current.copyWith(
      revision: conflict.remote.revision,
      own: true,
      updatedAt: DateTime.now().toUtc(),
    );
    _interactionDraftRevisions[event.cardId] = conflict.remote.revision;
    emit(
      _withInteractionDraft(state, event.kind, event.cardId, draft).copyWith(
        interactionDraftConflicts: _withoutInteractionDraftConflict(
          state.interactionDraftConflicts,
          event.cardId,
        ),
      ),
    );
    _scheduleInteractionDraftSave(
      _PendingInteractionDraft(
        kind: event.kind,
        cardId: event.cardId,
        chatId: chatId,
        text: text,
        revision: conflict.remote.revision,
      ),
    );
  }

  /// Пользователь принял текст с другого устройства.
  void _onInteractionDraftAcceptRemote(
    ChatInteractionDraftAcceptRemote event,
    Emitter<ChatState> emit,
  ) {
    final conflict = state.interactionDraftConflicts[event.cardId];
    if (conflict == null) return;
    _interactionDraftTimers.remove(event.cardId)?.cancel();
    _pendingInteractionDrafts.remove(event.cardId);
    _interactionDraftRetries.remove(event.cardId);
    _interactionDraftRevisions[event.cardId] = conflict.remote.revision;
    emit(
      _withInteractionDraft(
        state,
        event.kind,
        event.cardId,
        conflict.remote,
      ).copyWith(
        interactionDraftConflicts: _withoutInteractionDraftConflict(
          state.interactionDraftConflicts,
          event.cardId,
        ),
      ),
    );
  }

  /// Черновик карточки изменился на другом экране.
  void _onInteractionDraftChanged(
    _InteractionDraftChanged event,
    Emitter<ChatState> emit,
  ) {
    final change = event.change;
    if (state.chatId != change.chatId) return;
    final current = _interactionDraftOf(state, change.kind, change.cardId);
    if (current == null) return;
    if (change.draft.revision <= current.revision) return;
    final conflict = state.interactionDraftConflicts[change.cardId];
    if (conflict != null) {
      // Пока пользователь выбирает, серверная версия может обновиться ещё
      // раз. Баннер должен показывать последнюю, иначе «взять другое» вернёт
      // устаревший текст.
      if (change.draft.revision <= conflict.remote.revision) return;
      _interactionDraftRevisions[change.cardId] = change.draft.revision;
      emit(
        state.copyWith(
          interactionDraftConflicts: {
            ...state.interactionDraftConflicts,
            change.cardId: InteractionDraftConflict(
              kind: change.kind,
              cardId: change.cardId,
              local: conflict.local,
              remote: change.draft,
            ),
          },
        ),
      );
      return;
    }
    // Локальный текст ещё не подтверждён сервером. Чужое событие в этот
    // момент — конфликт, а не повод затереть набранное. Своё эхо лишь
    // двигает ревизию.
    final dirty =
        _pendingInteractionDrafts.containsKey(change.cardId) ||
        _savingInteractionDrafts.contains(change.cardId);
    if (dirty) {
      // Своё эхо приходит и тогда, когда отдельного признака автора нет:
      // в локальном режиме все окна делят один процесс. Совпавший текст —
      // не повод показывать конфликт, даже если его прислал другой экран.
      if (change.draft.own || change.draft.text == current.text) {
        final rebased = current.copyWith(revision: change.draft.revision);
        _interactionDraftRevisions[change.cardId] = change.draft.revision;
        _rebasePendingInteractionDraft(change.cardId, change.draft.revision);
        emit(_withInteractionDraft(state, change.kind, change.cardId, rebased));
        return;
      }
      _interactionDraftTimers.remove(change.cardId)?.cancel();
      _pendingInteractionDrafts.remove(change.cardId);
      _interactionDraftRetries.remove(change.cardId);
      _interactionDraftRevisions[change.cardId] = change.draft.revision;
      emit(
        state.copyWith(
          interactionDraftConflicts: {
            ...state.interactionDraftConflicts,
            change.cardId: InteractionDraftConflict(
              kind: change.kind,
              cardId: change.cardId,
              local: current,
              remote: change.draft,
            ),
          },
        ),
      );
      return;
    }
    _interactionDraftRevisions[change.cardId] = change.draft.revision;
    emit(
      _withInteractionDraft(
        state,
        change.kind,
        change.cardId,
        change.draft,
      ).copyWith(
        interactionDraftConflicts: _withoutInteractionDraftConflict(
          state.interactionDraftConflicts,
          change.cardId,
        ),
      ),
    );
  }

  /// Запись черновика принята сервером.
  void _onInteractionDraftSaved(
    _InteractionDraftSaved event,
    Emitter<ChatState> emit,
  ) {
    if (state.chatId != event.chatId) return;
    final current = _interactionDraftOf(
      state,
      event.pending.kind,
      event.cardId,
    );
    if (current == null) return;
    if (event.draft.revision <= current.revision) {
      _interactionDraftRevisions[event.cardId] = current.revision;
      _rebasePendingInteractionDraft(event.cardId, current.revision);
      return;
    }
    // Пока запрос летел, пользователь мог напечатать больше. Текст не
    // откатываем, но ревизию двигаем: следующая запись должна приниматься.
    final merged = current.text == event.draft.text
        ? event.draft
        : current.copyWith(revision: event.draft.revision);
    _interactionDraftRevisions[event.cardId] = merged.revision;
    _rebasePendingInteractionDraft(event.cardId, merged.revision);
    emit(
      _withInteractionDraft(state, event.pending.kind, event.cardId, merged),
    );
  }

  /// Сервер отклонил запись по устаревшей ревизии.
  void _onInteractionDraftConflictFound(
    _InteractionDraftConflictFound event,
    Emitter<ChatState> emit,
  ) {
    if (state.chatId != event.pending.chatId) return;
    final current = _interactionDraftOf(
      state,
      event.pending.kind,
      event.pending.cardId,
    );
    if (current == null) return;
    _interactionDraftTimers.remove(event.pending.cardId)?.cancel();
    _pendingInteractionDrafts.remove(event.pending.cardId);
    _interactionDraftRetries.remove(event.pending.cardId);
    _interactionDraftRevisions[event.pending.cardId] = event.remote.revision;
    emit(
      state.copyWith(
        interactionDraftConflicts: {
          ...state.interactionDraftConflicts,
          event.pending.cardId: InteractionDraftConflict(
            kind: event.pending.kind,
            cardId: event.pending.cardId,
            local: current,
            remote: event.remote,
          ),
        },
      ),
    );
  }

  void _onEditFileChanges(
    ChatEditFileChangesAnswered event,
    Emitter<ChatState> emit,
  ) {
    final chatId = state.chatId;
    if (chatId == null) return;
    _locallyResolvedCards.add(event.requestId);
    _hub.broker.resolveEditFileChanges(event.requestId, event.choice);
    emit(_cardsSnapshot(state, chatId));
  }
}
