part of 'chat_bloc.dart';

/// Очередь сообщений: отправить сейчас, убрать и вернуть текст в поле.
///
/// Контроллер получает блок и меняет только очередь и отложенные действия;
/// подписки на потоки остаются у блока.
final class _ChatQueueController {
  _ChatQueueController(this._bloc);

  final ChatBlocBase _bloc;

  ChatState get state => _bloc.state;
  bool get isClosed => _bloc.isClosed;

  ChatSessionApi? get _session => _bloc._session;
  ChatOutbox? get outbox => _bloc.outbox;
  String get outboxProfile => _bloc.outboxProfile;
  List<QueuedPrompt> _visibleQueueItems({String? chatId}) =>
      _bloc._visibleQueueItems(chatId: chatId);
  List<PendingAction> _outboxActions(String? chatId) =>
      _bloc._outboxActions(chatId);
  ChatState _pushDraft(ChatState from, ChatDraft draft) =>
      _bloc._pushDraft(from, draft);

  Future<void> _onQueueSendNow(
    ChatQueueSendNow event,
    Emitter<ChatState> emit,
  ) async {
    final session = _session;
    if (session == null) return;
    try {
      await _promoteQueued(session, event.id);
    } on Object catch (error) {
      if (isOutboxTransportFailure(error)) {
        await _enqueueQueueAction(
          PendingActionKind.queuePromote,
          event.id,
          emit,
        );
        return;
      }
      // Причина уже записана в журнал: очередь остаётся прежней.
      return;
    }
    // И успех, и отказ могли изменить очередь (успех — перестановкой, отказ —
    // другим окном). Показываем снимок из сессии, не дожидаясь SSE.
    emit(
      state.copyWith(
        queue: _visibleQueueItems(),
        pendingActions: _outboxActions(state.chatId),
      ),
    );
  }

  Future<void> _onQueueRemoved(
    ChatQueueRemoved event,
    Emitter<ChatState> emit,
  ) async {
    try {
      await _takeQueued(event.id);
    } on Object catch (error) {
      if (!isOutboxTransportFailure(error)) {
        emit(state.copyWith(queue: _visibleQueueItems()));
        return;
      }
      // Удаление из очереди обратимо: сервер хранит элемент и позицию. Undo
      // доступно с любого устройства, а не только с этого экрана.
      await _enqueueQueueAction(PendingActionKind.queueRemove, event.id, emit);
      return;
    }
    emit(
      state.copyWith(
        queue: _visibleQueueItems(),
        pendingActions: _outboxActions(state.chatId),
      ),
    );
  }

  Future<void> _onQueueEdited(
    ChatQueueEdited event,
    Emitter<ChatState> emit,
  ) async {
    final original = state.queue
        .where((item) => item.id == event.id)
        .firstOrNull;
    final QueuedPrompt? item;
    try {
      // Правка возвращает текст в поле ввода. Записывать это как удаление
      // очереди нельзя: «Отменить» вернуло бы элемент вторым способом.
      item = await _takeQueued(event.id, undoable: false);
    } on Object catch (error) {
      if (!isOutboxTransportFailure(error)) {
        emit(state.copyWith(queue: _visibleQueueItems()));
        return;
      }
      // Текст уже есть в снимке очереди: возвращаем его в поле сразу, а
      // удаление на сервере уйдёт после восстановления связи. Правка не
      // должна попасть в журнал undo: элемент вернулся в поле ввода.
      await _enqueueQueueAction(
        PendingActionKind.queueRemove,
        event.id,
        emit,
        undoable: false,
      );
      final restored = original;
      if (restored == null) return;
      emit(
        _pushDraft(
          state.copyWith(pendingActions: _outboxActions(state.chatId)),
          ChatDraft(
            text: restored.text,
            attachments: state.attachments,
            mentions: restored.mentions,
          ),
        ),
      );
      return;
    }
    final fresh = state.copyWith(
      queue: _visibleQueueItems(),
      pendingActions: _outboxActions(state.chatId),
    );
    if (item == null) {
      emit(fresh);
      return;
    }
    emit(
      _pushDraft(
        fresh,
        ChatDraft(
          text: item.text,
          attachments: state.attachments,
          mentions: item.mentions,
        ),
      ),
    );
  }

  Future<void> _promoteQueued(ChatSessionApi session, String itemId) async {
    final revision = session.queueRevision;
    try {
      await session.promoteQueued(itemId, expectedRevision: revision);
    } on Object catch (error, stack) {
      if (isOutboxTransportFailure(error)) rethrow;
      AppLog.root.warning('cannot promote queued prompt', error, stack);
    }
  }

  Future<QueuedPrompt?> _takeQueued(
    String itemId, {
    bool undoable = true,
  }) async {
    final session = _session;
    if (session == null) return null;
    final revision = session.queueRevision;
    try {
      return await session.takeQueued(
        itemId,
        expectedRevision: revision,
        undoable: undoable,
      );
    } on Object catch (error, stack) {
      if (isOutboxTransportFailure(error)) rethrow;
      AppLog.root.warning('cannot take queued prompt', error, stack);
      return null;
    }
  }

  /// Сохраняет действие очереди на устройстве и показывает его в доке.
  ///
  /// «Убрать» и «изменить» должны сразу убрать элемент с экрана, даже если
  /// DELETE уйдёт позже: скрытие выводится из самого действия (см.
  /// [_visibleQueueItems]), а не запоминается в состоянии. Если элемент к тому
  /// времени исчезнет на сервере, запись объяснит отмену.
  Future<void> _enqueueQueueAction(
    PendingActionKind kind,
    String itemId,
    Emitter<ChatState> emit, {
    bool undoable = true,
  }) async {
    final store = outbox;
    final chatId = state.chatId;
    if (store == null || chatId == null || _session == null) return;
    final item = state.queue.where((entry) => entry.id == itemId).firstOrNull;
    final action = switch (kind) {
      PendingActionKind.queuePromote => PendingAction.queuePromote(
        id: const Uuid().v4(),
        profileId: outboxProfile,
        chatId: chatId,
        createdAt: DateTime.now().toUtc(),
        itemId: itemId,
        text: item?.text ?? '',
      ),
      _ => PendingAction.queueRemove(
        id: const Uuid().v4(),
        profileId: outboxProfile,
        chatId: chatId,
        createdAt: DateTime.now().toUtc(),
        itemId: itemId,
        text: item?.text ?? '',
        undoable: undoable,
      ),
    };
    await store.enqueue(action);
    if (isClosed) return;
    emit(
      state.copyWith(
        queue: _visibleQueueItems(),
        pendingActions: _outboxActions(chatId),
      ),
    );
  }
}
