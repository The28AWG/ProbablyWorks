part of 'chat_bloc.dart';

/// Черновик композера, вложения и конфликт с другим экраном.
///
/// Контроллер хранит поведение черновика отдельно от остальных состояний;
/// подписки на потоки и жизненный цикл остаются у блока.
final class _ChatDraftController {
  _ChatDraftController(this._bloc);

  final ChatBlocBase _bloc;

  ChatState get state => _bloc.state;
  bool get isClosed => _bloc.isClosed;

  ChatDraftStore get _drafts => _bloc._drafts;
  String get _composerText => _bloc._composerText;
  set _composerText(String value) => _bloc._composerText = value;
  List<MentionRef> get _composerMentions => _bloc._composerMentions;
  set _composerMentions(List<MentionRef> value) =>
      _bloc._composerMentions = value;
  void _saveDraft() => _bloc._saveDraft();
  ChatState _pushDraft(ChatState from, ChatDraft draft) =>
      _bloc._pushDraft(from, draft);
  void _onDraftEdited(ChatDraftEdited event, Emitter<ChatState> _) {
    final chatId = state.chatId;
    final offset = event.selectionOffset;
    if (chatId != null && offset != null) {
      _drafts.publishCursor(
        chatId,
        offset: offset,
        selectionEnd: event.selectionEnd,
      );
    }
    // Поле уведомляет и о смене выделения (например, при получении фокуса).
    // Упоминания могут измениться и без текста: сменился полный путь при том
    // же basename. Сравнение по обоим полям сохраняет это изменение.
    if (event.text == _composerText &&
        listEquals(event.mentions, _composerMentions)) {
      return;
    }
    _composerText = event.text;
    _composerMentions = event.mentions;
    _saveDraft();
  }

  void _onAttachmentsAdded(
    ChatAttachmentsAdded event,
    Emitter<ChatState> emit,
  ) {
    final room = state.limits.attachmentsPerMessage - state.attachments.length;
    if (room <= 0) return;
    emit(
      state.copyWith(
        attachments: [...state.attachments, ...event.items.take(room)],
      ),
    );
    _saveDraft();
  }

  void _onAttachmentRemoved(
    ChatAttachmentRemoved event,
    Emitter<ChatState> emit,
  ) {
    if (event.index < 0 || event.index >= state.attachments.length) return;
    emit(
      state.copyWith(
        attachments: [...state.attachments]..removeAt(event.index),
      ),
    );
    _saveDraft();
  }

  Future<void> _onConflictKeepLocal(
    ChatDraftConflictKeepLocal _,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    await _drafts.keepLocal(chatId, kind: state.draftConflict?.kind);
    final next = _drafts.conflictFor(chatId);
    emit(state.copyWith(draftConflict: next, clearDraftConflict: next == null));
  }

  void _onConflictAcceptRemote(
    ChatDraftConflictAcceptRemote _,
    Emitter<ChatState> emit,
  ) {
    final chatId = state.chatId;
    if (chatId == null) return;
    final conflict = state.draftConflict;
    _drafts.acceptRemote(chatId, kind: conflict?.kind);
    final next = _drafts.conflictFor(chatId);
    // Для черновика композера сразу показываем серверный текст. Для правок
    // сообщений источник — хранилище; достаточно убрать баннер и перерисовать.
    if (conflict?.kind == DraftConflictKind.draft) {
      final base = state.copyWith(
        draftConflict: next,
        clearDraftConflict: next == null,
      );
      emit(_pushDraft(base, _drafts.of(chatId)));
    } else {
      emit(
        state.copyWith(draftConflict: next, clearDraftConflict: next == null),
      );
    }
  }

  void _onConflictChanged(_ConflictChanged event, Emitter<ChatState> emit) {
    final next = _drafts.conflictFor(event.conflict.chatId);
    emit(state.copyWith(draftConflict: next, clearDraftConflict: next == null));
  }
}
