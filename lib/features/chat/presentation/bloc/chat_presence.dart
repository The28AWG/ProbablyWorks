part of 'chat_bloc.dart';

/// Присутствие экранов, передача чата и курсоры черновика.
///
/// Контроллер применяет снимки присутствия и handoff к состоянию блока;
/// сами подписки и их отмена остаются у блока.
final class _ChatPresenceController {
  _ChatPresenceController(this._bloc);

  final ChatBlocBase _bloc;

  ChatState get state => _bloc.state;
  bool get isClosed => _bloc.isClosed;

  ChatDraftStore get _drafts => _bloc._drafts;
  set _composerText(String value) => _bloc._composerText = value;
  set _composerMentions(List<MentionRef> value) =>
      _bloc._composerMentions = value;
  Map<String, ({String deviceName, String? releaseId})> get _handoffOwners =>
      _bloc._handoffOwners;
  List<ClientSessionView> get _sessionsList => _bloc._sessionsList;
  set _sessionsList(List<ClientSessionView> value) =>
      _bloc._sessionsList = value;
  int? get _capabilitiesRevision => _bloc._capabilitiesRevision;
  set _capabilitiesRevision(int? value) => _bloc._capabilitiesRevision = value;

  ClientSessionView? _currentSession() => _bloc._currentSession();
  List<ClientSessionView> _otherSessions(String? chatId) =>
      _bloc._otherSessions(chatId);
  Future<int?> _readAnchor(String chatId, int lastSeq) =>
      _bloc._readAnchor(chatId, lastSeq);
  void _emitRestoreAnchor(Emitter<ChatState> emit, int seq) =>
      _bloc._emitRestoreAnchor(emit, seq);
  Future<void> _refreshCardsForCapabilities(String chatId) =>
      _bloc._refreshCardsForCapabilities(chatId);

  void emit(ChatState next) {
    // ignore: invalid_use_of_visible_for_testing_member, состояние меняет внешний SSE-поток
    _bloc.emit(next);
  }

  /// Чужой текст уже слит хранилищем. Поле обновляется без `draftId`, чтобы
  /// не переставить каретку в конец.
  void _onRemoteDraftText(String chatId) {
    if (isClosed || state.chatId != chatId) return;
    final draft = _drafts.of(chatId);
    if (draft.text == state.draft) return;
    _composerText = draft.text;
    _composerMentions = draft.mentions;
    // ignore: invalid_use_of_visible_for_testing_member, состояние меняет внешний SSE-поток
    emit(
      state.copyWith(
        draft: draft.text,
        draftRemoteId: state.draftRemoteId + 1,
        attachments: draft.attachments,
        mentions: draft.mentions,
      ),
    );
  }

  void _onDraftCursors(List<DraftCursor> cursors) {
    if (isClosed || state.chatId == null) return;
    final chatId = state.chatId!;
    final live = [
      for (final cursor in cursors)
        if (cursor.chatId == chatId && !cursor.own) cursor,
    ];
    if (listEquals(live, state.draftCursors)) return;
    // ignore: invalid_use_of_visible_for_testing_member, состояние меняет внешний SSE-поток
    emit(state.copyWith(draftCursors: live));
  }

  Future<void> _onHandoffChanged(
    _HandoffChanged event,
    Emitter<ChatState> emit,
  ) async {
    final change = event.event;
    switch (change) {
      case ClientHandoffAccepted():
        // Точка продолжения записана в настройки до подтверждения (см.
        // ChatListCubit.acceptHandoff). Читаем её до обновления владения:
        // лента уже открытого чата должна перейти туда же, а не остаться на
        // прежнем месте. Пиксельную позицию протокол не переносит.
        final restore = change.byCurrentSession && state.chatId == change.chatId
            ? await _readAnchor(
                change.chatId,
                ChatBlocBase._lastKnownSeq(state),
              )
            : null;
        if (isClosed) return;
        if (change.mode == ClientHandoffMode.mirror) {
          // Зеркало не забирает управление, но позицию принимает так же.
          if (restore != null && state.chatId == change.chatId) {
            _emitRestoreAnchor(emit, restore);
          }
          return;
        }
        final releaseId = change.canRelease ? change.handoffId : null;
        if (change.byCurrentSession) {
          _handoffOwners.remove(change.chatId);
        } else {
          _handoffOwners[change.chatId] = (
            deviceName: change.toDeviceName,
            releaseId: releaseId,
          );
        }
        if (state.chatId != change.chatId) return;
        final next = change.byCurrentSession
            ? state.copyWith(clearHandedOffTo: true)
            : state.copyWith(
                handedOffTo: change.toDeviceName,
                handedOffHandoffId: releaseId,
                clearHandedOffHandoffId: releaseId == null,
              );
        emit(
          restore == null
              ? next
              : next.copyWith(
                  restoreAnchorSeq: restore,
                  restoreAnchorRevision: state.restoreAnchorRevision + 1,
                ),
        );
      case ClientHandoffEnded():
        _handoffOwners.remove(change.chatId);
        if (state.chatId != change.chatId) return;
        emit(state.copyWith(clearHandedOffTo: true));
      case ClientHandoffRequested():
      case ClientHandoffDeclined():
      case ClientHandoffCancelled():
        // Входящий запрос показывает оболочка, а отказ и отмена касаются
        // исходящего запроса источника. Экран чата это не меняет.
        break;
    }
  }

  /// Применяет владельца чата к состоянию экрана.
  ///
  /// Владелец приходит из снимка, который мог быть запрошен для другого чата:
  /// чужую запись к открытому экрану не применяем.
  void _applyHandoffOwner(
    ClientHandoffOwnerView? owner,
    Emitter<ChatState> emit,
  ) {
    if (owner != null && owner.chatId != state.chatId) return;
    if (owner == null || owner.ownedByCurrent) {
      _handoffOwners.remove(state.chatId);
      if (state.handedOff) emit(state.copyWith(clearHandedOffTo: true));
      return;
    }
    final releaseId = owner.canRelease ? owner.handoffId : null;
    _handoffOwners[owner.chatId] = (
      deviceName: owner.ownerDeviceName,
      releaseId: releaseId,
    );
    if (state.handedOffTo != owner.ownerDeviceName ||
        state.handedOffHandoffId != releaseId) {
      emit(
        state.copyWith(
          handedOffTo: owner.ownerDeviceName,
          handedOffHandoffId: releaseId,
          clearHandedOffHandoffId: releaseId == null,
        ),
      );
    }
  }

  void _onSessionsChanged(_SessionsChanged event, Emitter<ChatState> emit) {
    _sessionsList = event.sessions;
    // Манифест принадлежит текущему экрану: сервер мог принять обновление
    // возможностей без рукопожатия. Раньше карточка жила со статичным
    // набором, поэтому выданная камера или потерянные действия не доходили
    // до открытого чата. Снимок приходит вместе с присутствием.
    final current = _currentSession();
    final capabilities = current?.capabilities;
    final revision = current?.capabilitiesRevision ?? 0;
    final previousRevision = _capabilitiesRevision;
    final capabilitiesChanged =
        capabilities != null &&
        (capabilities != state.capabilities ||
            (previousRevision != null && revision != previousRevision));
    if (current != null) _capabilitiesRevision = revision;
    emit(
      state.copyWith(
        capabilities: capabilities ?? state.capabilities,
        clientSessions: _sessionsList,
        otherSessions: _otherSessions(state.chatId),
      ),
    );
    // Перечитываем карточки без закрытия чата: уже показанная карточка должна
    // получить diff после появления `diffView` и перестать предлагать
    // действия после потери `approvalActions`.
    final chatId = state.chatId;
    if (capabilitiesChanged && chatId != null) {
      unawaited(_refreshCardsForCapabilities(chatId));
    }
  }
}
