import 'dart:async';

import 'package:bloc/bloc.dart';
import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';
import 'package:probably_works/app/ui/run_terminal_binding.dart';
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/core/platform/app_platform.dart';
import 'package:probably_works/core/settings/chat_anchor_store.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_list_updates.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_stream.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/agent/api/guest_handoff_api.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/context/context_breakdown.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:uuid/uuid.dart';

part 'chat_bloc_event.dart';
part 'chat_bloc_state.dart';

// ---- bloc -------------------------------------------------------------------

/// UI-состояние одного чата. Данные истины — в БД; состояние держит только то, что нужно отрисовать сейчас.
/// Обработка событий по одному: каждое следующее ждёт окончания предыдущего.
EventTransformer<T> _sequential<T>() =>
    (events, mapper) => events.asyncExpand(mapper);

class ChatBloc extends Bloc<ChatEvent, ChatState> {
  /// [seedChat] — чат из уже загруженного списка. Он попадает в начальное состояние сразу, до первого
  /// кадра: шапка, композер и модель видны без ожидания, а лента грузится в своей области.
  ChatBloc(
    this._hub,
    this._bus,
    this._drafts, {
    Chat? seedChat,
    List<Host> seedHosts = const [],
    this.onChatCreated,
    ChatState? initialState,
    ModelRuntimeSource? modelRuntime,
    this._settings,
    this.outbox,
    this.outboxProfile = ChatOutbox.defaultProfile,
    DeviceCapabilities capabilities = DeviceCapabilities.legacy,
  }) : _runtimeOverride = modelRuntime,
       super(
         initialState ??
             _seedState(
               _hub,
               _drafts,
               seedChat,
               seedHosts,
             ).copyWith(capabilities: capabilities),
       ) {
    _composerText = state.draft;
    _composerMentions = state.mentions;
    on<ChatOpenEvent>(_onOpenEvent, transformer: _sequential());
    on<ChatDraftEdited>(_onDraftEdited);
    on<ChatAttachmentsAdded>(_onAttachmentsAdded);
    on<ChatAttachmentRemoved>(_onAttachmentRemoved);
    on<ChatSubmitted>(_onSubmitted);
    on<ChatPendingActionCancelled>(_onPendingActionCancelled);
    on<ChatStopped>((_, _) async {
      // Наблюдатель не останавливает общий ход: это действие изменило бы чат,
      // которым управляет другой экран.
      if (state.readOnly) return;
      _locallyStopped = state.isRunning;
      await _session?.stop();
    });
    on<ChatPauseRequested>((_, emit) async {
      // Наблюдатель не управляет общим ходом: пауза изменила бы чат, которым
      // владеет другой экран, как и Stop.
      if (state.readOnly || !state.isRunning) return;
      emit(state.copyWith(pauseRequested: true));
      await _session?.pause();
    });
    on<ChatDraftConflictKeepLocal>(_onConflictKeepLocal);
    on<ChatDraftConflictAcceptRemote>(_onConflictAcceptRemote);
    on<_ConflictChanged>(_onConflictChanged);
    on<_SessionsChanged>(_onSessionsChanged);
    on<_HandoffChanged>(_onHandoffChanged, transformer: _sequential());
    on<_HandoffOwnerChanged>(
      (event, emit) => _applyHandoffOwner(event.owner, emit),
    );
    on<ChatContinued>((_, _) async => _session?.continueAfterStepLimit());
    on<ChatRecoveryDismissed>((_, emit) async {
      await _session?.dismissRecovery();
      if (isClosed) return;
      emit(state.copyWith(clearRecovery: true, paused: false));
      await _reload(emit);
    });
    on<ChatRegenerateRequested>((_, _) async {
      await _session?.regenerateLast();
    });
    on<ChatForkRequested>(_onFork);
    on<ChatSideChatRequested>(_onSideChat);
    on<ChatApprovalAnswered>(_onApproval);
    on<ChatQuestionAnswered>(_onQuestion);
    on<ChatInteractionDraftEdited>(_onInteractionDraftEdited);
    on<ChatInteractionDraftKeepLocal>(_onInteractionDraftKeepLocal);
    on<ChatInteractionDraftAcceptRemote>(_onInteractionDraftAcceptRemote);
    on<_InteractionDraftChanged>(_onInteractionDraftChanged);
    on<_InteractionDraftSaved>(_onInteractionDraftSaved);
    on<_InteractionDraftConflictFound>(_onInteractionDraftConflictFound);
    on<ChatMessageEdited>(_onEdited);
    on<ChatDeletedAfter>(_onDeletedAfter);
    on<ChatModelChanged>(_onModelChanged);
    on<ChatReasoningChanged>(_onReasoningChanged);
    on<ChatModelPinToggled>(_onModelPinToggled);
    on<ChatPolicyChanged>(_onPolicyChanged);
    on<ChatHostChanged>(_onHostChanged);
    on<ChatHostHandoffApplied>(_onHostHandoffApplied);
    on<ChatWorkspaceChanged>(_onWorkspaceChanged);
    on<ChatWorkspaceTrusted>(_onTrusted);
    on<ChatRunStopRequested>(_onRunStop);
    on<ChatRunControlTakeRequested>(_onRunControlTake);
    on<ChatRunControlReleaseRequested>(_onRunControlRelease);
    on<ChatEditFileChangesAnswered>(_onEditFileChanges);
    on<ChatQueueSendNow>(_onQueueSendNow);
    on<ChatQueueRemoved>(_onQueueRemoved);
    on<ChatQueueEdited>(_onQueueEdited);
    on<ChatCompactRequested>(_onCompactRequested);
    on<ChatReadRequested>(_onReadRequested);
    on<ChatDailyBudgetChanged>(_onDailyBudgetChanged);
    on<_SessionEvent>(_onSessionEvent);
    on<_OutboxChanged>(_onOutboxChanged);
    on<_Reconnect>(_onReconnect);
    on<_LiveChunk>(_onLiveChunk);
    on<_LiveFlush>(_onLiveFlush);
    on<_Refresh>(_onRefresh);
    on<_ResolutionReceived>(_onResolutionReceived);
    on<ChatActionNoticeDismissed>(
      (event, emit) => emit(
        state.copyWith(
          actionNotices: [
            for (final notice in state.actionNotices)
              if (notice.id != event.noticeId) notice,
          ],
        ),
      ),
    );
    on<_ActionNoticeExpired>((event, emit) {
      _actionNoticeTimers.remove(event.noticeId)?.cancel();
      emit(
        state.copyWith(
          actionNotices: [
            for (final notice in state.actionNotices)
              if (notice.id != event.noticeId) notice,
          ],
        ),
      );
    });
    on<_StepsChanged>(_onStepsChanged);
    on<_PinnedChanged>(_onPinnedChanged);
    on<_DefaultModelChanged>(_onDefaultModelChanged);
    on<_CatalogChanged>((event, emit) {
      final limit = _contextLimitOf(
        state.chat,
        event.catalog,
        state.defaultModelId,
      );
      emit(
        state.copyWith(
          catalog: event.catalog,
          contextLimit: limit,
          clearContextLimit: limit == null,
          contextWindowKnown: limit != null,
        ),
      );
    });
    on<_HostsChanged>(
      (event, emit) => emit(state.copyWith(hosts: event.hosts)),
    );
    on<_SideChatsChanged>((event, emit) {
      if (state.chatId != event.chatId) return;
      emit(state.copyWith(sideChats: event.chats));
    });
    // Переподключение важно и до открытия чата: снимок владельца читается по
    // событию, а пропустить его из-за порядка подписок нельзя.
    if (_hub case final ChatReconnectApi reconnect) {
      _reconnectSub = reconnect.reconnects.listen(
        (_) => add(const _Reconnect()),
      );
      _resumeSub = reconnect.resumes.listen((_) {
        // Поток догнал журнал: загруженный чат обновят повторённые события.
        // Снимок чата в журнал не попадает. Если же снимок не успел прийти до
        // обрыва, без перечитывания экран остался бы пустым.
        if (!_chatLoaded) {
          add(const _Reconnect());
          return;
        }
        // Полные CRDT-снимки не журналируются (они слишком тяжёлые и частые),
        // поэтому открытый черновик перечитываем отдельно: иначе набранное
        // другим устройством во время короткого обрыва не появилось бы.
        final chatId = state.chatId;
        if (chatId != null && !state.unsaved) {
          unawaited(_refreshDraft(chatId));
        }
      });
    }
    _outboxSub = outbox?.changes.listen((_) => add(const _OutboxChanged()));
  }

  final ChatApi _hub;
  final LiveOutputBus _bus;
  final ChatDraftStore _drafts;

  /// Очередь действий устройства, переживающая потерю связи.
  ///
  /// Null в тестах и сценариях без локальных настроек. Ошибка записи очереди
  /// не мешает чату работать: действие просто останется в памяти окна.
  final ChatOutbox? outbox;

  /// Профиль агента, к которому относится очередь. Приходит из `ProfileScope`:
  /// у разных агентов свои чаты и свои отложенные действия.
  final String outboxProfile;

  StreamSubscription<void>? _outboxSub;

  /// Возможности текущего устройства для карточек и событий.
  ///
  /// Это тот же манифест, который уходит в рукопожатии. Блок не решает, что
  /// можно отправить серверу, — он лишь скрывает поверхности, которых нет на
  /// экране. Геттер читает состояние: сервер может обновить манифест بدون
  /// перезапуска, и открытая карточка должна увидеть новый набор.
  DeviceCapabilities get capabilities => state.capabilities;

  /// Локальные настройки клиента: подсказка имени текущего устройства.
  ///
  /// Null в тестах и сценариях без платформенного хранилища. Ошибка чтения
  /// или записи не мешает переименованию на сервере.
  final ClientSettings? _settings;

  /// Локальная позиция ленты по чатам. Null без платформенного хранилища.
  ///
  /// Экземпляр общий со списком чатов для тех же настроек: иначе запись из
  /// списка (принятый handoff) не была бы видна открытому блоку.
  late final ChatAnchorStore? _anchors = _settings == null
      ? null
      : ChatAnchorStore(_settings);

  /// Подмена runtime для виджет-тестов, где за `ChatApi` стоит пустышка.
  final ModelRuntimeSource? _runtimeOverride;

  /// Вызывается, когда новый чат записан в БД после первой отправки: экран переключает выбор на него.
  final void Function(String chatId)? onChatCreated;

  /// Текст поля ввода, как его знает блок: обновляется из [ChatDraftEdited] без перерисовки.
  String _composerText = '';

  /// Последний `seq`, который уже отправлен серверу на прочтение. Нужен,
  /// чтобы прокрутка и новые сообщения не слали один и тот же запрос.
  int _lastReadRequested = 0;

  /// Упоминания поля ввода. Живут рядом с текстом и не эмитятся на каждый
  /// сдвиг диапазона: контроллер в UI — источник истины для текущего кадра.
  List<MentionRef> _composerMentions = const [];

  /// Отложенные записи черновиков ответов на карточки, по id карточки.
  ///
  /// Текст отправляется не на каждый символ: поле обновляется сразу, а
  /// сервер получает последнюю версию через короткую паузу. Карточка может
  /// исчезнуть или чат — переключиться, поэтому в записи хранится снимок
  /// chatId и ревизии, а не ссылка на текущее состояние.
  final _interactionDraftTimers = <String, Timer>{};
  final _pendingInteractionDrafts = <String, _PendingInteractionDraft>{};

  /// Карточки, запись которых уже ушла на сервер. Пока ответа нет, локальный
  /// текст считается несохранённым: чужое событие не должно его молча
  /// затереть.
  final _savingInteractionDrafts = <String>{};
  final _interactionDraftRetries = <String, int>{};

  /// Последняя ревизия, известная по ответу сервера или его событию.
  ///
  /// Нужна записи, которая стартовала до того, как блок обработал ответ
  /// предыдущей: ожидаемая ревизия берётся отсюда, а не только из снимка
  /// состояния. Иначе собственное продолжение получало бы `409` и
  /// выглядело конфликтом с самим собой.
  final _interactionDraftRevisions = <String, int>{};

  static const _interactionDraftDelay = Duration(milliseconds: 500);

  /// Таймеры удаления подписей о чужих действиях, по id подписи.
  ///
  /// Подпись живёт ограниченное время: это объяснение закрытой карточки, а не
  /// постоянный журнал. Таймер не держит блок после закрытия чата.
  final _actionNoticeTimers = <String, Timer>{};

  /// Карточки, решение по которым только что принято с этого экрана.
  ///
  /// Собственное действие не нужно подписывать устройством. Сравнение с
  /// присутствием может опоздать: снимок соседних экранов приходит отдельно,
  /// поэтому локальный след надёжнее для той же сессии.
  final _locallyResolvedCards = <String>{};

  /// Stop нажат на этом экране: событие завершения не должно получить подпись.
  var _locallyStopped = false;

  static const _actionNoticeLifetime = Duration(seconds: 30);

  /// Подписки на сессию выбранного чата; меняются при смене чата.
  ChatSessionApi? _session;
  StreamSubscription<AgentEvent>? _sessionSub;
  StreamSubscription<LiveChunk>? _liveSub;
  StreamSubscription<ApprovalRequest>? _approvalSub;
  StreamSubscription<UserQuestion>? _questionSub;
  StreamSubscription<EditFileChangesRequest>? _editFileChangesSub;
  StreamSubscription<InteractionResolution>? _resolutionSub;
  StreamSubscription<InteractionDraftChange>? _interactionDraftSub;
  StreamSubscription<DraftConflict>? _conflictSub;
  StreamSubscription<List<ClientSessionView>>? _sessionsSub;
  StreamSubscription<ClientHandoffEvent>? _handoffSub;
  List<ClientSessionView> _sessionsList = const [];

  /// Последняя применённая ревизия манифеста текущей сессии.
  ///
  /// Нужна, чтобы перечитать карточки после появления `diffView` или потери
  /// `approvalActions`, но не дёргать сервер на каждый снимок присутствия.
  /// Null — снимка ещё не было: первый снимок не считается сменой и не
  /// требует лишнего перечитывания.
  int? _capabilitiesRevision;

  /// Чаты, управление которыми передано другому экрану: имя экрана для
  /// баннера и id передачи для возврата управления.
  ///
  /// Id есть только у участника передачи: третий экран видит чат только для
  /// чтения, а снять чужую передачу сервер ему не разрешит. Собирается из
  /// снимка и событий handoff, а не из состояния открытого чата: событие о
  /// чужом чате приходит и тогда, когда он не открыт, а переключение на
  /// переданный чат не должно открывать его для записи.
  final _handoffOwners = <String, ({String deviceName, String? releaseId})>{};

  /// Общие подписки блока (каталог, хосты, журнал шагов): живут, пока открыт блок, и не зависят от чата.
  var _sharedWatching = false;
  StreamSubscription<ModelCatalogState>? _catalogSub;
  StreamSubscription<void>? _reconnectSub;
  StreamSubscription<void>? _resumeSub;

  /// Снимок открытого чата уже прочитан.
  ///
  /// Нужно короткому продолжению потока: повторенные события обновляют
  /// загруженный чат, но не заменяют снимок, который не дошёл до обрыва.
  var _chatLoaded = false;
  StreamSubscription<List<Host>>? _hostsSub;
  final _stepsSubs = <StreamSubscription<String?>>[];
  StreamSubscription<String?>? _pinsSub;
  StreamSubscription<String?>? _defaultModelSub;
  StreamSubscription<String?>? _defaultReasoningSub;
  StreamSubscription<String>? _draftSub;
  StreamSubscription<String>? _draftTextSub;
  StreamSubscription<List<DraftCursor>>? _draftCursorSub;
  final Map<String, StringBuffer> _pendingLive = {};
  Timer? _liveTimer;

  /// Текст ответа, рассуждение и живой вывод. Меняется часто и не входит в
  /// `ChatState`: иначе каждый токен перестраивал бы весь экран.
  final _stream = ValueNotifier(ChatStreamState.empty);

  /// Эфемерное состояние чата для ленты и живого вывода.
  ValueListenable<ChatStreamState> get chatStream => _stream;

  static const _liveThrottle = Duration(milliseconds: 100);

  /// Каталог моделей профиля для диалога выбора в композере.
  ModelCatalogSource get modelCatalog => _hub.models;

  /// Состояние загрузки моделей: чип композера и док слушают его отдельно,
  /// чтобы прогресс не перестраивал ленту.
  ModelRuntimeSource get modelRuntime => _runtimeOverride ?? _hub.models;

  /// Живой терминал запуска вместе с lease для этого экрана.
  ///
  /// `null` — запуск не в PTY, уже завершён или экран не должен показывать
  /// терминал. Локальный встроенный запуск не несёт lease: управление у
  /// текущего окна.
  RunTerminalBinding? terminalFor(String runId) {
    final chatId = state.chatId;
    if (chatId == null) return null;
    final run = state.runs.where((item) => item.id == runId).firstOrNull;
    final control = run?.control;
    final terminal = _hub.registry.terminal(chatId, runId, control: control);
    if (terminal == null || (control != null && !control.terminal)) return null;
    // Следящий экран только наблюдает: сервер отклонит claim и release с
    // `follow_mode_read_only`, поэтому кнопки не показываем. Строка lease при
    // этом остаётся и объясняет, на каком устройстве управление.
    final mayControl = !state.following;
    return RunTerminalBinding(
      terminal: terminal,
      control: control,
      onTakeControl: mayControl && control != null && control.isFree
          ? () => add(ChatRunControlTakeRequested(runId))
          : null,
      onRequestControl:
          mayControl &&
              control != null &&
              !control.isFree &&
              !control.ownedByCurrent
          ? () => add(ChatRunControlTakeRequested(runId, request: true))
          : null,
      onReleaseControl: mayControl && control != null && control.ownedByCurrent
          ? ({required handoffToRequester}) => add(
              ChatRunControlReleaseRequested(
                runId,
                handoffToRequester: handoffToRequester,
              ),
            )
          : null,
    );
  }

  /// Состояние на время смены чата. Композер (чат для настроек, модель, папка, хосты, черновик) и каталог
  /// остаются от прежнего чата, пока не придут данные нового: без пустого кадра и мелькания. Лента,
  /// подтверждения и вопросы относятся к старому чату и сбрасываются.
  ChatState _switchState(ChatOpened event) {
    _lastReadRequested = 0;
    // Черновик нового чата берём из памяти или из списка: поле ввода сразу показывает его текст.
    _drafts.prime(event.chatId, event.seedChat);
    final limit = _contextLimitOf(
      event.seedChat,
      state.catalog,
      state.defaultModelId,
    );
    return _pushDraft(
      ChatState(
        chatId: event.chatId,
        // Настройки нового чата к другому чату не относятся: при переключении их не показываем.
        chat: event.seedChat ?? (state.unsaved ? null : state.chat),
        hosts: event.seedHosts.isEmpty ? state.hosts : event.seedHosts,
        catalog: state.catalog,
        limits: state.limits,
        pinnedModels: state.pinnedModels,
        stepsDisplay: state.stepsDisplay,
        defaultModelId: state.defaultModelId,
        defaultReasoning: state.defaultReasoning,
        // Лимит предыдущего чата к новому не относится: его посчитает
        // _onOpened по загруженному чату и каталогу.
        contextLimit: limit,
        contextWindowKnown: limit != null,
        draftId: state.draftId,
        isRunning: _session?.isRunning ?? false,
        paused: _session?.turnSnapshot.paused ?? false,
        pauseRequested: _session?.turnSnapshot.pauseRequested ?? false,
        recovery: _session?.turnSnapshot.recovery,
        queue: _visibleQueueItems(chatId: event.chatId),
        pendingActions: _outboxActions(event.chatId),
        approvals: _hub.broker.pendingApprovals(event.chatId),
        questions: _hub.broker.pendingQuestions(event.chatId),
        // Возможности принадлежат устройству, а не чату: смена чата их не
        // меняет, но начальное состояние могло прийти из теста.
        capabilities: state.capabilities,
        editFileChanges: _hub.broker.pendingEditFileChanges(event.chatId),
        draftConflict: _drafts.conflictFor(event.chatId),
        clientSessions: _sessionsList,
        otherSessions: _otherSessions(event.chatId),
        // Передача управления — свойство чата, а не открытого экрана: если
        // вернуться в переданный чат, он сразу должен остаться только для
        // чтения, а не ждать ответа снимка.
        handedOffTo: _handoffOwners[event.chatId]?.deviceName,
        handedOffHandoffId: _handoffOwners[event.chatId]?.releaseId,
        loading: true,
      ),
      _drafts.of(event.chatId),
    );
  }

  /// Кладёт черновик в поле ввода: текст и вложения. ChatBody переписывает поле, когда меняется [draftId].
  ChatState _pushDraft(ChatState from, ChatDraft draft) {
    _composerText = draft.text;
    _composerMentions = draft.mentions;
    return from.copyWith(
      draft: draft.text,
      draftId: from.draftId + 1,
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
  }

  /// Текущий черновик (текст из блока и вложения) — в память и, с задержкой, в БД.
  void _saveDraft() {
    final chatId = state.chatId;
    if (chatId == null) return;
    _drafts.update(
      chatId,
      ChatDraft(
        text: _composerText,
        attachments: state.attachments,
        mentions: _composerMentions,
      ),
    );
  }

  /// Начальное состояние из уже известных данных (список чатов и каталог в памяти). Только чтения,
  /// без сети и без БД: блок стартует с правильной шапкой, черновиком и композером.
  static ChatState _seedState(
    ChatApi hub,
    ChatDraftStore drafts,
    Chat? chat,
    List<Host> hosts,
  ) {
    // Новый чат: всё уже в памяти (хосты, настройки), поэтому первый кадр строит готовый экран.
    if (chat == null) return _newChatState(hub, hosts, draftId: 0);
    drafts.prime(chat.id, chat);
    final draft = drafts.of(chat.id);
    final session = hub.session(chat.id);
    final limit = _contextLimitOf(
      chat,
      hub.models.state,
      hub.settings.cached(SettingsRepository.keyDefaultModel),
    );
    return ChatState(
      chatId: chat.id,
      chat: chat,
      hosts: hosts,
      catalog: hub.models.state,
      // Последний точный размер контекста из БД: чип виден сразу после
      // открытия чата, не дожидаясь нового запроса.
      promptTokens: chat.lastPromptTokens,
      contextLimit: limit,
      contextWindowKnown: limit != null,
      defaultReasoning: hub.settings.cachedReasoning(
        SettingsRepository.keyDefaultReasoning,
      ),
      approvals: hub.broker.pendingApprovals(chat.id),
      questions: hub.broker.pendingQuestions(chat.id),
      isRunning: session.isRunning,
      paused: session.turnSnapshot.paused,
      pauseRequested: session.turnSnapshot.pauseRequested,
      recovery: session.turnSnapshot.recovery,
      queue: session.queue,
      draft: draft.text,
      attachments: draft.attachments,
      mentions: draft.mentions,
      draftCursors: drafts.cursorsOf(chat.id),
      loading: true,
    );
  }

  @override
  Future<void> close() async {
    _liveTimer?.cancel();
    _clearActionNotices();
    for (final timer in _interactionDraftTimers.values) {
      timer.cancel();
    }
    _interactionDraftTimers.clear();
    // Последняя правка не должна исчезнуть при закрытии экрана. Ответ не
    // нужен: карточка могла уже закрыться, а сеть — пропасть.
    await _flushInteractionDrafts();
    for (final sub in _stepsSubs) {
      await sub.cancel();
    }
    await _pinsSub?.cancel();
    await _defaultModelSub?.cancel();
    await _defaultReasoningSub?.cancel();
    await _draftSub?.cancel();
    await _draftTextSub?.cancel();
    await _draftCursorSub?.cancel();
    await _sessionSub?.cancel();
    await _liveSub?.cancel();
    await _approvalSub?.cancel();
    await _questionSub?.cancel();
    await _editFileChangesSub?.cancel();
    await _resolutionSub?.cancel();
    await _interactionDraftSub?.cancel();
    await _conflictSub?.cancel();
    await _sessionsSub?.cancel();
    await _handoffSub?.cancel();
    await _outboxSub?.cancel();
    await _reconnectSub?.cancel();
    await _resumeSub?.cancel();
    await _catalogSub?.cancel();
    await _hostsSub?.cancel();
    // Закрытие чата сохраняет его черновик сразу, не дожидаясь задержки записи.
    final chatId = state.chatId;
    if (chatId != null) await _drafts.clearCursor(chatId);
    await _drafts.flush();
    _stream.dispose();
    return super.close();
  }

  /// Открытия идут по очереди: поздний ответ БД от предыдущего открытия не перезапишет более позднее.
  Future<void> _onOpenEvent(ChatOpenEvent event, Emitter<ChatState> emit) =>
      switch (event) {
        ChatOpened() => _onOpened(event, emit),
        ChatDraftOpened() => _onDraftOpened(event, emit),
      };

  /// Общие подписки блока: каталог моделей, хосты и настройки журнала шагов. Ставятся один раз,
  /// до первого чтения, чтобы изменение между чтением и подпиской не терялось.
  void _watchShared() {
    if (_sharedWatching) return;
    _sharedWatching = true;
    // Хосты общие для всех чатов: список в композере обновляется при любом изменении, в том числе
    // пока чат открыт. Первое значение пропускаем: открытие читает хосты само, после подписки.
    _hostsSub = _hub.hostStore
        .watchAll()
        .skip(1)
        .listen((hosts) => add(_HostsChanged(hosts)));
    for (final key in [
      SettingsRepository.keyStepsGroup,
      SettingsRepository.keyStepsThoughts,
      SettingsRepository.keyStepsTools,
    ]) {
      _stepsSubs.add(
        _hub.settings.watch(key).listen((_) => add(const _StepsChanged())),
      );
    }
    // Закрепления пишут и Settings, и композер (в том числе другой чат), и агент: подписка на ключ в БД.
    _pinsSub = _hub.settings
        .watch(SettingsRepository.keyPinnedModels)
        .listen((_) => add(const _PinnedChanged()));
    // В daemon-режиме настройки приходят асинхронно: кэш может быть пуст на
    // первом кадре, поэтому новый чат догоняет модель по умолчанию подпиской.
    _defaultModelSub = _hub.settings
        .watch(SettingsRepository.keyDefaultModel)
        .listen((_) => add(const _DefaultModelChanged()));
    _defaultReasoningSub = _hub.settings
        .watch(SettingsRepository.keyDefaultReasoning)
        .listen((_) => add(const _DefaultModelChanged()));
    // Каталог может обновиться в фоне (старт, таймер, Settings): чат перерисует подпись модели и маркер.
    _catalogSub = _hub.models.watch().listen(
      (catalog) => add(_CatalogChanged(catalog)),
    );
    _draftSub = _hub.chatStore.watchDraftChanges().listen(
      (chatId) => unawaited(_refreshDraft(chatId)),
    );
    _draftTextSub = _drafts.textChanges.listen(_onRemoteDraftText);
    _draftCursorSub = _drafts.cursorChanges.listen(_onDraftCursors);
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

  Future<void> _refreshDraft(String chatId) async {
    if (chatId != state.chatId) return;
    final store = _hub.chatStore;
    final Chat? chat;
    try {
      chat = store is DraftRefreshSource
          ? await store.chatForDraft(chatId)
          : await store.chat(chatId);
    } on Object catch (error, stack) {
      // Черновик — не повод ронять поток: следующее событие повторит чтение.
      AppLog.root.warning('cannot refresh draft $chatId', error, stack);
      return;
    }
    if (chat == null || isClosed || state.chatId != chatId) return;
    final before = _drafts.of(chatId);
    final beforeEdits = _drafts.editsOf(chatId);
    if (!_drafts.applyRemote(chatId, chat)) return;
    final after = _drafts.of(chatId);
    final afterEdits = _drafts.editsOf(chatId);
    if (after == before) {
      // Поле ввода не переписываем, но лента должна увидеть чужие правки.
      if (mapEquals(afterEdits, beforeEdits)) return;
      // ignore: invalid_use_of_visible_for_testing_member, состояние меняет внешний SSE-поток
      emit(state.copyWith(messageEditsId: state.messageEditsId + 1));
      return;
    }
    // ignore: invalid_use_of_visible_for_testing_member, состояние меняет внешний SSE-поток
    emit(
      _pushDraft(
        state.copyWith(messageEditsId: state.messageEditsId + 1),
        after,
      ),
    );
  }

  /// Снимает подписки на сессию чата, если они были.
  Future<void> _detach() async {
    _clearActionNotices();
    _locallyResolvedCards.clear();
    _locallyStopped = false;
    await _sessionSub?.cancel();
    await _liveSub?.cancel();
    await _approvalSub?.cancel();
    await _questionSub?.cancel();
    await _editFileChangesSub?.cancel();
    // Закрытие и уход из чата лежат на одном потоке: подписку, которую не
    // сняли здесь, уже не отменит `close()`, а её слушатель продолжит звать
    // `add` на закрытом блоке.
    await _resolutionSub?.cancel();
    await _interactionDraftSub?.cancel();
    await _conflictSub?.cancel();
    _sessionSub = null;
    _liveSub = null;
    _approvalSub = null;
    _questionSub = null;
    _editFileChangesSub = null;
    _resolutionSub = null;
    _interactionDraftSub = null;
    _conflictSub = null;
    await _sessionsSub?.cancel();
    _sessionsSub = null;
    await _handoffSub?.cancel();
    _handoffSub = null;
    _pendingLive.clear();
    _session = null;
  }

  /// Подписывается на сессию, живой вывод, подтверждения и вопросы чата [chatId].
  Future<void> _attach(String chatId) async {
    await _detach();
    _session = _hub.session(chatId);
    _sessionSub = _session!.events.listen((e) => add(_SessionEvent(e)));
    _liveSub = _bus.stream
        .where((c) => c.chatId == chatId)
        .listen((c) => add(_LiveChunk(c.toolCallId, c.text)));
    _approvalSub = _hub.broker.approvalRequests
        .where((r) => r.chatId == chatId)
        .listen((_) => add(const _Refresh()));
    _questionSub = _hub.broker.questions
        .where((q) => q.chatId == chatId)
        .listen((_) => add(const _Refresh()));
    _editFileChangesSub = _hub.broker.editFileChangesRequests
        .where((request) => request.chatId == chatId)
        .listen((_) => add(const _Refresh()));
    _resolutionSub = _hub.broker.resolutions
        .where((resolution) => resolution.chatId == chatId)
        .listen((resolution) => add(_ResolutionReceived(resolution)));
    _interactionDraftSub = _hub.broker.interactionDrafts
        .where((change) => change.chatId == chatId)
        .listen((change) => add(_InteractionDraftChanged(change)));
    _conflictSub = _drafts.conflicts
        .where((conflict) => conflict.chatId == chatId)
        .listen((conflict) => add(_ConflictChanged(conflict)));
    final sessions = _sessions;
    if (sessions != null) {
      // Присутствие отправляет _PresenceLifecycle по маршруту: оно знает,
      // открыта ли вкладка чатов и какой чат действительно видит пользователь.
      _sessionsSub = sessions.clientSessions.listen(
        (items) => add(_SessionsChanged(items)),
      );
      unawaited(_refreshSessions(sessions));
    }
    final handoffs = _handoffApi;
    if (handoffs != null) {
      // Снимок владельца читает `_onOpened` после смены состояния: до неё
      // ответ снимка относился бы к прежнему чату.
      _handoffSub = handoffs.handoffEvents.listen(
        (event) => add(_HandoffChanged(event)),
      );
    }
  }

  Future<void> _onOpened(ChatOpened event, Emitter<ChatState> emit) async {
    // До конца загрузки снимок не считается готовым: короткое продолжение
    // потока не должно принимать его за уже прочитанный.
    _chatLoaded = false;
    // Локальная очередь читается с устройства один раз: отложенное сообщение
    // должно появиться сразу, а не на кадр позже.
    await outbox?.loaded;
    final previousChatId = state.chatId;
    if (previousChatId != null && previousChatId != event.chatId) {
      unawaited(_drafts.clearCursor(previousChatId));
    }
    await _attach(event.chatId);
    // Смена чата: композер и шапка держат прежние значения до прихода данных нового чата.
    if (state.chatId != event.chatId) {
      _stream.value = ChatStreamState.empty;
      emit(_switchState(event));
    }
    // Снимок владельца читаем сразу после смены чата: до неё ответ относился бы
    // к прежнему чату, а в конце загрузки состояние наблюдения опоздало бы.
    unawaited(_refreshHandoffState(chatId: event.chatId));
    // После первого состояния: подписка на каталог сразу отдаёт текущее значение, и оно не должно
    // выйти отдельным кадром до загрузки чата.
    _watchShared();

    // Сначала чат: если его уже удалили, остальные чтения не нужны, а экран
    // должен закрыться, а не показывать бесконечную загрузку.
    final snapshot = await _readChat(event.chatId);
    if (snapshot.chat == null) {
      await _markDeleted(emit, event.chatId);
      return;
    }
    _syncReadWatermark(snapshot.chat);
    final shared = await _readShared();
    final usage = await _usageOf(event.chatId);
    final project = await _hub.projectStore.forChat(event.chatId);
    // Карточки этого чата — из базы, не при старте приложения.
    // Если ход уже продолжен после старта, здесь только показываем карточки.
    await _session?.restoreUnanswered();
    final turn = _session?.turnSnapshot ?? const TurnSnapshot();
    // Последний точный usage из БД важнее оценки, которая могла остаться в
    // состоянии от предыдущего кадра.
    final restoredTokens = snapshot.chat?.lastPromptTokens;
    final knownLimit = _contextLimitOf(
      snapshot.chat,
      _hub.models.state,
      shared.defaultModel,
    );
    final readSeq = snapshot.chat?.lastReadSeq ?? 0;
    final hasUnread = (snapshot.chat?.unreadCount ?? 0) > 0;
    // Якорь читается после снимка чата: позиция за концом истории (сообщения
    // удалили или переписали) не должна уводить ленту в пустоту.
    final anchorSeq = await _readAnchor(
      event.chatId,
      snapshot.chat?.lastMessageSeq ?? 0,
    );
    // Следящий экран должен увидеть позицию сразу после открытия, не дожидаясь
    // первой прокрутки. null у конца ленты — тоже значение: он означает
    // «следуй за концом».
    if (!state.following) _sessions?.setVisibleSeq(anchorSeq);
    // Один emit на открытие: каждый промежуточный emit перестраивает весь экран чата на UI-потоке.
    final loaded = state.copyWith(
      unreadFromSeq: hasUnread ? readSeq : null,
      clearUnreadFromSeq: !hasUnread,
      restoreAnchorSeq: anchorSeq,
      clearRestoreAnchorSeq: anchorSeq == null,
      hosts: shared.hosts,
      limits: shared.limits,
      catalog: _hub.models.state,
      pinnedModels: shared.pinned,
      stepsDisplay: shared.stepsDisplay,
      defaultModelId: shared.defaultModel,
      defaultReasoning: shared.defaultReasoning,
      chat: snapshot.chat,
      project: project,
      messages: snapshot.messages,
      runs: snapshot.runs,
      approvals: _hub.broker.pendingApprovals(event.chatId),
      questions: _hub.broker.pendingQuestions(event.chatId),
      editFileChanges: _hub.broker.pendingEditFileChanges(event.chatId),
      draftConflict: _drafts.conflictFor(event.chatId),
      draftCursors: _drafts.cursorsOf(event.chatId),
      clientSessions: _sessionsList,
      otherSessions: _otherSessions(event.chatId),
      // Последний точный usage и окно модели доступны до первого запроса:
      // чип не пропадает после перезапуска и не берёт лимит чужого чата.
      promptTokens: restoredTokens ?? state.promptTokens,
      promptTokensEstimated:
          restoredTokens == null && state.promptTokensEstimated,
      contextLimit: knownLimit,
      clearContextLimit: knownLimit == null,
      contextWindowKnown: knownLimit != null,
      dailyCostUsd: usage.usage.costUsd,
      dailyBudgetUsd: usage.budget,
      clearDailyBudget: usage.budget == null,
      compactionInfo: usage.compaction,
      clearCompactionInfo: usage.compaction == null,
      isRunning: _session?.isRunning ?? false,
      paused: _session?.turnSnapshot.paused ?? false,
      pauseRequested: _session?.turnSnapshot.pauseRequested ?? false,
      recovery: _session?.turnSnapshot.recovery,
      queue: _visibleQueueItems(chatId: event.chatId),
      pendingActions: _outboxActions(event.chatId),
      loading: false,
      unsaved: false,
      chatDeleted: false,
    );
    // Черновик из записи чата нужен, только если в памяти его не было (без списка чатов). Иначе поле уже верное.
    final restored = _drafts.prime(event.chatId, snapshot.chat);
    _stream.value = _stream.value.copyWith(
      text: turn.text,
      reasoning: turn.reasoning,
    );
    emit(restored ? _pushDraft(loaded, _drafts.of(event.chatId)) : loaded);
    // Детали моделей чата и закреплённых сохраняются, чтобы их название показывалось без загрузки списка.
    await _hub.models.remember([
      ?state.effectiveModelId,
      ...state.pinnedModels,
    ]);
    _chatLoaded = true;
    // Ветки не задерживают первый кадр: кнопка появится, когда список придёт.
    unawaited(_refreshSideChats(event.chatId));
  }

  /// Читает сохранённую позицию ленты, если она ещё в пределах истории.
  ///
  /// Запрос без хранилища и отсутствующий якорь дают `null`: лента откроется
  /// внизу, как раньше. Позиция за последним сообщением тоже не нужна —
  /// сообщение, на котором остановился пользователь, могли удалить.
  Future<int?> _readAnchor(String chatId, int lastSeq) async {
    final seq = await _anchors?.read(chatId);
    if (seq == null || seq <= 0 || seq > lastSeq) return null;
    return seq;
  }

  /// Запоминает позицию ленты открытого чата на этом устройстве.
  ///
  /// Вызывается лентой при прокрутке и уходе из чата. `null` — пользователь у
  /// нижней границы: якорь очищается, и следующее открытие покажет конец.
  /// Локальный якорь хранится на устройстве, но та же позиция публикуется в
  /// присутствии для следящего экрана. Удалённый чат якорь не получает: его
  /// уже стёрли из настроек.
  void rememberAnchor(int? seq) {
    final chatId = state.chatId;
    if (chatId == null || state.unsaved || state.chatDeleted) return;
    // Следящий экран ждёт именно эту позицию. Наблюдатель её не публикует:
    // он повторяет чужое внимание, а не создаёт своё.
    if (!state.following) _sessions?.setVisibleSeq(seq);
    final anchors = _anchors;
    if (anchors == null) return;
    unawaited(anchors.write(chatId, seq));
  }

  /// Последний `seq`, известный загруженному состоянию.
  ///
  /// Верхняя граница для якоря: позиция за концом истории не должна уводить
  /// ленту в пустоту, если сообщения уже удалили. Снимок чата мог не успеть
  /// обновиться, поэтому берём максимум из него и загруженной ленты.
  static int _lastKnownSeq(ChatState state) {
    final last = state.chat?.lastMessageSeq ?? 0;
    if (state.messages.isEmpty) return last;
    final message = state.messages.last.seq;
    return message > last ? message : last;
  }

  /// Общие для всех чатов настройки из БД: хосты, лимиты, закреплённые модели, журнал шагов и модель
  /// по умолчанию. Только локальные чтения: каталог уже в памяти, сеть здесь не ждём.
  Future<List<Host>> _hostsOrEmpty() async {
    try {
      return await _hub.hostStore.all();
    } on Object {
      return const [];
    }
  }

  Future<
    ({
      List<Host> hosts,
      AppLimits limits,
      List<String> pinned,
      StepsDisplay stepsDisplay,
      String? defaultModel,
      ReasoningPreference defaultReasoning,
    })
  >
  _readShared() async => (
    hosts: await _hostsOrEmpty(),
    limits: await _hub.limits(),
    pinned: await _hub.settings.readPinnedModels(),
    stepsDisplay: await _hub.settings.readStepsDisplay(),
    defaultModel: await _hub.settings.read(SettingsRepository.keyDefaultModel),
    defaultReasoning: await _hub.settings.readReasoning(
      SettingsRepository.keyDefaultReasoning,
    ),
  );

  /// Окно контекста для чипа и диалога до первого события usage.
  ///
  /// Источники по убыванию свежести: живой каталог, сохранённые детали модели,
  /// поле чата. Чат с моделью по умолчанию своего окна не хранит, поэтому без
  /// каталога он выглядел бы как 128k даже для модели на миллион токенов.
  static int? _contextLimitOf(
    Chat? chat,
    ModelCatalogState catalog,
    String? defaultModelId,
  ) {
    final own = chat?.model;
    final model = own != null && own.isNotEmpty ? own : defaultModelId;
    if (model == null || model.isEmpty) return chat?.contextLength;
    return catalog.modelOf(model)?.contextLength ??
        catalog.saved[model]?.contextLength ??
        chat?.contextLength;
  }

  /// Состояние нового чата из настроек и хостов в памяти: без чтений БД и сети. Черновик в блоке пока
  /// не записан: чат появится в БД с первым сообщением (см. [ChatApi.draftChat]).
  static ChatState _newChatState(
    ChatApi hub,
    List<Host> hosts, {
    required int draftId,
  }) {
    final settings = hub.settings;
    final hostId = _defaultHostId(hosts);
    final host = hosts.where((h) => h.id == hostId).firstOrNull;
    final chat = hub.draftChat(hostId: hostId, host: host);
    final defaultModelId = settings.cached(SettingsRepository.keyDefaultModel);
    final limit = _contextLimitOf(chat, hub.models.state, defaultModelId);
    return ChatState(
      hosts: hosts,
      limits: settings.cachedLimits(),
      catalog: hub.models.state,
      pinnedModels: settings.cachedPinnedModels(),
      stepsDisplay: settings.cachedStepsDisplay(),
      defaultModelId: defaultModelId,
      defaultReasoning: settings.cachedReasoning(
        SettingsRepository.keyDefaultReasoning,
      ),
      contextLimit: limit,
      contextWindowKnown: limit != null,
      draftId: draftId,
      chatId: chat.id,
      chat: chat,
      unsaved: true,
    );
  }

  /// Хост по умолчанию для нового чата: локальный, а на iOS (без локального Host) удалённый (см. [preferredRemoteHost]).
  static String _defaultHostId(List<Host> hosts) {
    if (AppPlatform.current.hasLocalHost) return HostRepository.localHostId;
    return preferredRemoteHost(hosts)?.id ?? HostRepository.localHostId;
  }

  /// Новый чат. Обычно блок уже создан с готовым черновиком (см. [_seedState]), и открывать второй не нужно.
  /// Иначе (блок переиспользован после отправки) переносим черновик текущего чата в новый и очищаем исходный.
  Future<void> _onDraftOpened(
    ChatDraftOpened _,
    Emitter<ChatState> emit,
  ) async {
    final from = state.chatId;
    if (state.unsaved && from != null) {
      // Сначала хосты, потом подписки: их первые эмиты не должны опережать загрузку списка.
      if (state.hosts.isEmpty) {
        emit(state.copyWith(hosts: await _hostsOrEmpty()));
      }
      _watchShared();
      // Новый черновик не ждёт снимка с сервера: перечитывать его на
      // продолжении потока не нужно.
      _chatLoaded = true;
      return;
    }
    final carried = from != null && !state.unsaved && !_drafts.of(from).isEmpty;
    await _detach();
    // Хосты из списка уже в памяти; блок, созданный без списка, читает их из БД.
    final hosts = state.hosts.isEmpty ? await _hostsOrEmpty() : state.hosts;
    final next = _newChatState(
      _hub,
      hosts,
      draftId: state.draftId,
    ).copyWith(capabilities: state.capabilities);
    final chatId = next.chatId!;
    // Перенос меняет память синхронно; запись в БД уходит в фон, чтобы не задерживать первый кадр.
    if (carried) unawaited(_drafts.move(from, chatId));
    _watchShared();
    emit(_pushDraft(next, _drafts.of(chatId)));
    // У нового черновика нет серверного снимка, который мог не дойти.
    _chatLoaded = true;
  }

  Future<void> _onSubmitted(
    ChatSubmitted event,
    Emitter<ChatState> emit,
  ) async {
    if (event.text.trim().isEmpty && event.attachments.isEmpty) return;
    // Чат передан другому экрану или открыт как слежение: сервер всё равно
    // отклонит запись, а показывать ошибку на каждый Enter хуже, чем сразу не
    // отправлять.
    if (state.readOnly) return;
    final created = state.unsaved;
    if (created) {
      try {
        await _saveNewChat(emit);
      } on Object catch (error) {
        // Новый чат существует только на сервере: без связи его id ещё не
        // создать, поэтому outbox здесь не поможет. Текст остаётся в поле.
        if (!isOutboxTransportFailure(error)) rethrow;
        if (isClosed) return;
        // Экран уже очистил контроллер сразу после отправки и прислал пустой
        // черновик. Возвращаем текст и метаданные, а `draftId` заставляет поле
        // переписать себя уже после этого пустого события.
        _composerText = event.text;
        _composerMentions = event.mentions;
        _saveDraft();
        emit(
          state.copyWith(
            draft: event.text,
            draftId: state.draftId + 1,
            attachments: event.attachments,
            mentions: event.mentions,
            failureNewChatOffline: true,
            clearFailure: true,
          ),
        );
        return;
      }
    }
    final session = _session;
    if (session == null) return;
    // Отправленное сразу уходит из черновика: набор во время отправки начнётся уже с пустого поля.
    _composerText = '';
    _composerMentions = const [];
    emit(state.copyWith(attachments: const [], mentions: const []));
    _saveDraft();
    try {
      await session.submit(
        event.text,
        attachments: event.attachments,
        mentions: event.mentions,
        kind: event.kind,
        // Идентификатор создан вместе с событием: повторная доставка той же
        // отправки не создаст второе сообщение после потерянного ответа.
        clientMessageId: event.clientMessageId,
      );
    } on Object catch (error) {
      if (error is AgentApiException && error.code == 'chat_handed_off') {
        // Окно ещё не знало о передаче (событие не дошло). Возвращаем текст в
        // поле, чтобы он не пропал, и перечитываем владельца чата.
        _composerText = event.text;
        _composerMentions = event.mentions;
        emit(
          state.copyWith(
            draft: event.text,
            draftId: state.draftId + 1,
            attachments: event.attachments,
            mentions: event.mentions,
          ),
        );
        // Сохраняем после emit: черновик должен получить и вложения, а не
        // только текст.
        _saveDraft();
        await _refreshHandoffState();
        return;
      }
      if (error is AgentApiException && error.code == 'chat_running') {
        // Чат переносят на другой хост: текст не должен пропасть, но и
        // запускать ход в исходной папке нельзя. Возвращаем черновик и
        // показываем причину, не уходя в общий обработчик ошибок.
        _composerText = event.text;
        _composerMentions = event.mentions;
        emit(
          state.copyWith(
            draft: event.text,
            draftId: state.draftId + 1,
            attachments: event.attachments,
            mentions: event.mentions,
            failure: error.userMessage,
            failureModelMissing: false,
            failureNewChatOffline: false,
          ),
        );
        _saveDraft();
        return;
      }
      if (error is AgentApiException &&
          error.code == 'attachment_unavailable') {
        // Сервер не нашёл файл, загруженный с телефона: окно давно истекло.
        // Возвращаем сообщение в поле, чтобы пользователь прикрепил файл
        // заново, не набирая текст с нуля.
        _composerText = event.text;
        _composerMentions = event.mentions;
        emit(
          state.copyWith(
            draft: event.text,
            draftId: state.draftId + 1,
            attachments: event.attachments,
            mentions: event.mentions,
            failure: error.userMessage,
            failureModelMissing: false,
            failureNewChatOffline: false,
          ),
        );
        // Сохраняем после emit: иначе в черновике остался бы только текст.
        _saveDraft();
        return;
      }
      final store = outbox;
      final chatId = state.chatId;
      if (store == null || chatId == null || !isOutboxTransportFailure(error)) {
        rethrow;
      }
      final action = PendingAction.message(
        id: const Uuid().v4(),
        profileId: outboxProfile,
        chatId: chatId,
        createdAt: DateTime.now().toUtc(),
        text: event.text,
        clientMessageId: event.clientMessageId,
        promptKind: event.kind,
        attachments: event.attachments,
        mentions: event.mentions,
      );
      await store.enqueue(action);
      if (isClosed) return;
      emit(
        state.copyWith(
          pendingActions: _outboxActions(chatId),
          clearFailure: true,
          failureNewChatOffline: false,
        ),
      );
      if (created) onChatCreated?.call(chatId);
      return;
    }
    emit(
      state.copyWith(
        queue: _visibleQueueItems(),
        pendingActions: _outboxActions(state.chatId),
        clearFailure: true,
        failureNewChatOffline: false,
      ),
    );
    if (created) onChatCreated?.call(state.chatId!);
  }

  /// Первая отправка в новом чате: чат получает проект, записывается в БД, и блок начинает слушать его сессию.
  Future<void> _saveNewChat(Emitter<ChatState> emit) async {
    final now = DateTime.now();
    var chat = state.chat!.copyWith(createdAt: now, updatedAt: now);
    chat = await _hub.projects.attach(chat);
    await _hub.chatStore.createChat(chat);
    await _attach(chat.id);
    final project = await _hub.projectStore.forChat(chat.id);
    emit(state.copyWith(chat: chat, project: project, unsaved: false));
  }

  /// Изменения настроек нового чата остаются в памяти: запись появится с первой отправкой.
  ///
  /// Сохраняются только переданные поля. Полная запись строки затирала бы
  /// заголовок или workspace, изменённые другим клиентом.
  Future<Chat> _persistChat(
    Chat chat, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    if (state.unsaved) return chat;
    Future<Chat> send(int? expectedRevision) => _hub.chatStore.updateChat(
      chat.id,
      title: title,
      model: model,
      reasoning: reasoning,
      policyMode: policyMode,
      workspace: workspace,
      workspaceSpecified: workspaceSpecified,
      expectedRevision: expectedRevision,
    );
    try {
      return await send(chat.revision);
    } on AgentApiException catch (error) {
      if (error.code != 'chat_conflict') rethrow;
      // Пока мы собирали PATCH, другой клиент изменил чат. Перечитываем
      // ревизию и повторяем только свои поля.
      final fresh = await _hub.chatStore.chat(chat.id);
      if (fresh == null) rethrow;
      return send(fresh.revision);
    }
  }

  void _onDraftEdited(ChatDraftEdited event, Emitter<ChatState> emit) {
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

  /// Сколько отложенных задач попадёт в форк до [untilMessageId]. null —
  /// прочитать не удалось.
  ///
  /// Нужно экрану перед форком из ответа: вопрос о переносе задач задаётся до
  /// события, потому что диалог — дело интерфейса, а не блока. Учитываются
  /// только задачи выше линии форка: ниже линии они не переносятся.
  Future<int?> pendingScheduledTasks({String? untilMessageId}) async {
    final chatId = state.chatId;
    if (chatId == null) return 0;
    try {
      return await _hub.pendingScheduledTasks(
        chatId,
        untilMessageId: untilMessageId,
      );
    } on Object {
      return null;
    }
  }

  /// Поддерживает ли адаптер боковые ветки. Старый бэкенд их не знает:
  /// экран просто не показывает действие, а не ловит 501 после нажатия.
  ///
  /// У удалённого адаптера тип ничего не говорит о версии демона, поэтому
  /// окончательный ответ даёт признак из рукопожатия.
  bool get supportsSideChats => _sideChatApi?.supportsSideChats ?? false;

  /// Умеет ли подключённый сервер принимать материал с телефона.
  ///
  /// Встроенный агент без HTTP-сервера телефону недоступен: кнопка в меню «+»
  /// скрыта. Старый демон тоже не знает маршрута.
  bool get supportsCompanionUpload {
    final Object hub = _hub;
    return hub is CompanionUploadApi && hub.supportsCompanionUpload;
  }

  /// Закрытия окон загрузки, адресованные этому экрану.
  ///
  /// `null` — бэкенд не умеет загрузку с телефона. Диалог с QR подписывается
  /// на поток и закрывается, когда окно перестало действовать.
  Stream<CompanionGrantClosed>? get closedCompanionGrants {
    final Object hub = _hub;
    return hub is CompanionUploadApi ? hub.closedGrants : null;
  }

  /// Материал, принятый окном загрузки в один из разрешённых чатов.
  ///
  /// `null` — бэкенд не умеет загрузку с телефона. Диалог показывает по
  /// событию, куда попал контекст, даже если этот чат не открыт.
  Stream<CompanionUploadReceived>? get companionUploads {
    final Object hub = _hub;
    return hub is CompanionUploadApi ? hub.receivedUploads : null;
  }

  /// Открывает окно «Добавить с телефона» для текущего черновика.
  ///
  /// [chatIds] ограничивает чаты, в которые телефону разрешено положить
  /// контекст. [deposit] включает режим цитаты с выбором целевого чата.
  /// Возвращает `null`, если бэкенд не умеет загрузку или чат ещё не открыт.
  Future<CompanionUploadGrant?> createCompanionGrant({
    List<String>? chatIds,
    bool deposit = false,
  }) async {
    final chatId = state.chatId;
    final Object hub = _hub;
    if (chatId == null || hub is! CompanionUploadApi) return null;
    return hub.createCompanionGrant(chatId, chatIds: chatIds, deposit: deposit);
  }

  /// Закрывает окно загрузки, когда диалог с QR закрыли.
  Future<void> revokeCompanionGrant(String grantId) async {
    final Object hub = _hub;
    if (hub is! CompanionUploadApi) return;
    try {
      await hub.revokeCompanionGrant(grantId);
    } on Object catch (error, stack) {
      // Окно истечёт само: неудачная отмена не должна мешать закрыть диалог.
      AppLog.root.warning('cannot revoke companion upload grant', error, stack);
    }
  }

  /// Умеет ли подключённый сервер открыть чат на неавторизованном экране.
  ///
  /// Встроенный агент без HTTP-сервера ссылку не выдаёт, старый демон не знает
  /// маршрута: пункт меню скрыт.
  bool get supportsGuestHandoff {
    final Object hub = _hub;
    return hub is GuestHandoffApi && hub.supportsGuestHandoff;
  }

  /// Подтверждения и закрытия гостевых ссылок этого экрана.
  Stream<GuestHandoffUpdate>? get guestHandoffUpdates {
    final Object hub = _hub;
    return hub is GuestHandoffApi ? hub.guestHandoffUpdates : null;
  }

  /// Открывает гостевую ссылку на текущий чат.
  ///
  /// Возвращает `null`, если бэкенд не умеет гостевой доступ или чат ещё не
  /// сохранён на сервере.
  Future<GuestHandoffGrant?> createGuestHandoff(GuestHandoffScope scope) async {
    final chatId = state.chatId;
    final Object hub = _hub;
    if (chatId == null || state.unsaved || hub is! GuestHandoffApi) {
      return null;
    }
    return hub.createGuestHandoff(chatId, scope);
  }

  /// Подтверждает гостевой экран кодом с него.
  Future<void> confirmGuestHandoff(String grantId, String code) async {
    final Object hub = _hub;
    if (hub is! GuestHandoffApi) return;
    await hub.confirmGuestHandoff(grantId, code);
  }

  /// Закрывает гостевой доступ, когда он больше не нужен.
  Future<void> revokeGuestHandoff(String grantId) async {
    final Object hub = _hub;
    if (hub is! GuestHandoffApi) return;
    try {
      await hub.revokeGuestHandoff(grantId);
    } on Object catch (error, stack) {
      // Ссылка истечёт сама: неудачная отмена не должна мешать закрыть диалог.
      AppLog.root.warning('cannot revoke guest handoff', error, stack);
    }
  }

  /// Адаптер боковых веток или null, если бэкенд их не поддерживает.
  ///
  /// Проверка идёт через `Object`: [ChatApi] и [SideChatsApi] — независимые
  /// контракты, и один адаптер может реализовать оба.
  SideChatsApi? get _sideChatApi {
    final Object hub = _hub;
    return hub is SideChatsApi ? hub : null;
  }

  /// Перечитывает боковые ветки открытого чата.
  ///
  /// Читаем после загрузки чата, а не в её ожидании: кнопка в шапке нужна
  /// только когда ветки уже есть, а открытие чата не должно ждать ещё одного
  /// запроса. Ошибка чтения скрывает кнопку, но не ломает сам чат: ветку можно
  /// создать заново из ответа, а журнал сохранит причину.
  Future<void> _refreshSideChats(String chatId) async {
    final api = _sideChatApi;
    if (api == null || !api.supportsSideChats) return;
    try {
      final chats = await api.sideChats(chatId);
      if (isClosed || state.chatId != chatId || state.chatDeleted) return;
      add(_SideChatsChanged(chatId, chats));
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot read side chats of $chatId', error, stack);
    }
  }

  /// Убирает удалённую ветку из шапки, не дожидаясь перечитывания.
  ///
  /// Удаление уже прошло через хранилище: оставлять строку до следующего
  /// открытия чата значило бы предлагать перейти в несуществующий чат.
  void sideChatDeleted(String chatId) {
    final currentChatId = state.chatId;
    if (currentChatId == null) return;
    if (!state.sideChats.any((chat) => chat.id == chatId)) return;
    add(
      _SideChatsChanged(currentChatId, [
        for (final chat in state.sideChats)
          if (chat.id != chatId) chat,
      ]),
    );
  }

  Future<void> _onSideChat(
    ChatSideChatRequested event,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    final api = _sideChatApi;
    if (chatId == null || api == null || !api.supportsSideChats) return;
    try {
      final created = await api.createSideChat(
        chatId,
        messageId: event.messageId,
        title: event.title,
      );
      if (created != null) {
        // Новая ветка сразу появляется в шапке: пользователь возвращается из
        // неё и должен видеть список без повторного открытия чата.
        if (!isClosed && state.chatId == chatId) {
          emit(
            state.copyWith(
              sideChats: [
                created,
                for (final chat in state.sideChats)
                  if (chat.id != created.id) chat,
              ],
            ),
          );
        }
        onChatCreated?.call(created.id);
      }
    } on Object catch (error, stack) {
      // Ветка не должна ломать основной чат, но сбой нужно найти в журнале:
      // иначе «ничего не произошло» не отличить от отсутствия поддержки.
      AppLog.root.warning('cannot create side chat in $chatId', error, stack);
    }
  }

  Future<void> _onFork(ChatForkRequested event, Emitter<ChatState> emit) async {
    final chatId = state.chatId;
    if (chatId == null || state.isRunning) return;
    try {
      final forked = await _hub.forkChat(
        chatId,
        untilMessageId: event.messageId,
        title: event.title,
        copyPendingTasks: event.copyPendingTasks,
      );
      if (forked != null) onChatCreated?.call(forked.id);
    } on Object catch (error, stack) {
      // Форк не должен ломать открытый чат, но молчать нельзя: иначе «ничего
      // не произошло» не отличить от сбоя. Разбираться по журналу приложения.
      AppLog.root.warning('cannot fork chat $chatId', error, stack);
    }
  }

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

  /// Карточка закрыта на одном из экранов: обновляет снимок и, если решение
  /// пришло с другого устройства, оставляет короткую подпись в доке.
  ///
  /// Подпись не заменяет журнал аудита и не переживает открытие другого чата.
  /// Её задача — объяснить, почему ожидавшая карточка исчезла, а не заставить
  /// пользователя искать это в логах.
  void _onResolutionReceived(
    _ResolutionReceived event,
    Emitter<ChatState> emit,
  ) {
    final resolution = event.resolution;
    final chatId = state.chatId;
    // Событие лежит в очереди блока: пока оно ждало, окно могло открыть другой
    // чат. Снимок и подпись относятся к чату решения, а не к текущему экрану.
    if (chatId == null || resolution.chatId != chatId) return;
    final kind = switch (resolution) {
      ApprovalResolved(:final action) => switch (action) {
        ApprovalAction.deny => ChatActionNoticeKind.approvalDenied,
        ApprovalAction.allowOnce ||
        ApprovalAction.allowTurn ||
        ApprovalAction.allowChat => ChatActionNoticeKind.approvalAllowed,
        null => ChatActionNoticeKind.approvalDecided,
      },
      QuestionResolved() => ChatActionNoticeKind.questionAnswered,
      EditFileChangesResolved() => ChatActionNoticeKind.filesChosen,
    };
    final cardId = switch (resolution) {
      ApprovalResolved(:final requestId) => requestId,
      QuestionResolved(:final questionId) => questionId,
      EditFileChangesResolved(:final requestId) => requestId,
    };
    final local = _locallyResolvedCards.remove(cardId);
    // `_foreignActionNotice` сам добавляет вид к id: здесь передаётся только
    // карточка, иначе ключ получил бы двойной префикс.
    final notice = local
        ? null
        : _foreignActionNotice(
            state,
            kind: kind,
            origin: resolution.origin,
            id: cardId,
          );
    final next = _cardsSnapshot(state, chatId);
    final notices = notice == null
        ? next.actionNotices
        : _withActionNotice(next.actionNotices, notice);
    emit(next.copyWith(actionNotices: notices));
    if (notice != null) _scheduleActionNotice(notice);
  }

  /// Короткая подпись о действии другого устройства.
  ///
  /// Своё действие не подписывается: пользователь только что нажал кнопку и
  /// не нуждается в объяснении. Старый сервер без origin и локальный режим
  /// тоже ничего не показывают.
  ChatActionNotice? _foreignActionNotice(
    ChatState state, {
    required ChatActionNoticeKind kind,
    required ActionOrigin? origin,
    required String id,
  }) {
    if (origin == null || !origin.isUser || origin.isAnonymous) return null;
    final current = state.currentSession;
    if (current == null) {
      return ChatActionNotice(
        id: '${kind.name}:$id',
        kind: kind,
        origin: origin,
      );
    }
    if (origin.sessionFingerprint.isNotEmpty &&
        origin.sessionFingerprint == current.id) {
      return null;
    }
    final deviceKey = current.clientId.isNotEmpty
        ? current.clientId
        : current.deviceId;
    if (deviceKey.isNotEmpty && origin.deviceKey == deviceKey) return null;
    return ChatActionNotice(id: '${kind.name}:$id', kind: kind, origin: origin);
  }

  /// Добавляет подпись в начало и оставляет не больше трёх.
  ///
  /// Три — предел дока, а не политика хранения: старые подписи уже никому не
  /// объясняют текущее состояние. Повтор с тем же id заменяет старую запись,
  /// а не дублирует её.
  List<ChatActionNotice> _withActionNotice(
    List<ChatActionNotice> current,
    ChatActionNotice notice,
  ) => [
    notice,
    for (final item in current)
      if (item.id != notice.id) item,
  ].take(3).toList(growable: false);

  void _scheduleActionNotice(ChatActionNotice notice) {
    _actionNoticeTimers.remove(notice.id)?.cancel();
    _actionNoticeTimers[notice.id] = Timer(_actionNoticeLifetime, () {
      _actionNoticeTimers.remove(notice.id);
      if (!isClosed) add(_ActionNoticeExpired(notice.id));
    });
  }

  void _clearActionNotices() {
    for (final timer in _actionNoticeTimers.values) {
      timer.cancel();
    }
    _actionNoticeTimers.clear();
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

  /// Поднимает ревизию ещё не отправленного черновика до принятой сервером.
  ///
  /// Пока запись летела, пользователь мог продолжить печатать. Следующая
  /// запись должна опираться на свежую ревизию, иначе собственное
  /// продолжение выглядело бы конфликтом с самим собой. Чужое изменение
  /// сюда не попадает: оно сначала превращается в конфликт и отменяет
  /// отложенную запись.
  void _rebasePendingInteractionDraft(String cardId, int revision) {
    final pending = _pendingInteractionDrafts[cardId];
    if (pending == null || pending.revision >= revision) return;
    _pendingInteractionDrafts[cardId] = pending.withRevision(revision);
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

  /// Планирует запись черновика после короткой паузы.
  void _scheduleInteractionDraftSave(_PendingInteractionDraft pending) {
    _interactionDraftTimers.remove(pending.cardId)?.cancel();
    _pendingInteractionDrafts[pending.cardId] = pending;
    _interactionDraftTimers[pending.cardId] = Timer(_interactionDraftDelay, () {
      _interactionDraftTimers.remove(pending.cardId);
      unawaited(_saveInteractionDraft(pending.cardId));
    });
  }

  /// Отправляет последний текст карточки и разбирает результат.
  Future<void> _saveInteractionDraft(String cardId) async {
    var pending = _pendingInteractionDrafts.remove(cardId);
    if (pending == null) return;
    // Одна запись на карточку одновременно: иначе ответы могли бы прийти
    // не по порядку и вернуть старую ревизию.
    if (_savingInteractionDrafts.contains(cardId)) {
      _pendingInteractionDrafts[cardId] = pending;
      return;
    }
    final knownRevision = _interactionDraftRevisions[cardId] ?? 0;
    if (pending.revision < knownRevision) {
      pending = pending.withRevision(knownRevision);
    }
    _savingInteractionDrafts.add(cardId);
    try {
      final draft = await _writeInteractionDraft(pending);
      if (isClosed) return;
      _interactionDraftRetries.remove(cardId);
      _interactionDraftRevisions[cardId] = draft.revision;
      _rebasePendingInteractionDraft(cardId, draft.revision);
      add(_InteractionDraftSaved(pending, draft));
    } on AgentApiException catch (error) {
      if (isClosed) return;
      if (error.code == 'draft_conflict') {
        await _resolveInteractionDraftConflict(pending);
      } else if (error.code == 'chat_handed_off') {
        // Чат передали другому экрану, пока запись летела: сервер отклонит её
        // всегда, повторять бессмысленно. Текст остаётся в поле, а владельца
        // перечитываем, чтобы карточка стала только для чтения.
        _interactionDraftRetries.remove(cardId);
        await _refreshHandoffState(chatId: pending.chatId);
      } else if (error.status == 404) {
        // Карточку закрыли, пока печатали: запись больше не нужна.
        _interactionDraftRetries.remove(cardId);
      } else if (error.status >= 500) {
        // Отказ самого сервера или потерянная сессия: запись можно повторить.
        _retryInteractionDraft(pending);
      }
      // Остальные 4xx (битый запрос, запрет) повтором не исправятся: текст
      // остаётся у пользователя, но на сервер больше не отправляется.
    } on Object {
      if (!isClosed) _retryInteractionDraft(pending);
    } finally {
      _savingInteractionDrafts.remove(cardId);
      if (!isClosed &&
          _pendingInteractionDrafts.containsKey(cardId) &&
          !_interactionDraftTimers.containsKey(cardId)) {
        // Пока шла запись, появился новый текст: обычная задержка уже
        // запланирована, но подстрахуемся, если таймер потерялся.
        _scheduleInteractionDraftSave(_pendingInteractionDrafts[cardId]!);
      }
    }
  }

  /// Записывает черновик в backend, который может быть локальным или сетевым.
  Future<InteractionDraft> _writeInteractionDraft(
    _PendingInteractionDraft pending,
  ) => switch (pending.kind) {
    InteractionDraftKind.question => _hub.broker.saveQuestionDraft(
      pending.cardId,
      pending.text,
      expectedRevision: pending.revision,
    ),
    InteractionDraftKind.approval => _hub.broker.saveApprovalDraft(
      pending.cardId,
      pending.text,
      expectedRevision: pending.revision,
    ),
  };

  /// Перечитывает карточку после конфликта.
  ///
  /// Если сервер уже содержит ровно этот текст, конфликта нет: ответ на
  /// потерянную запись просто дошёл позже. Иначе пользователь увидит выбор.
  Future<void> _resolveInteractionDraftConflict(
    _PendingInteractionDraft pending,
  ) async {
    try {
      final remote = await _readInteractionDraft(pending);
      if (remote == null || isClosed) return;
      final latest =
          _pendingInteractionDrafts[pending.cardId]?.text ?? pending.text;
      if (latest == remote.text) {
        _interactionDraftRetries.remove(pending.cardId);
        add(_InteractionDraftSaved(pending, remote));
        return;
      }
      add(_InteractionDraftConflictFound(pending, remote));
    } on Object {
      if (!isClosed) _retryInteractionDraft(pending);
    }
  }

  /// Последний черновик карточки с сервера.
  Future<InteractionDraft?> _readInteractionDraft(
    _PendingInteractionDraft pending,
  ) async {
    // Снимок перечитывается с сервера: событие могло ещё не дойти, а
    // показывать в конфликте устаревшую версию нельзя.
    await _hub.broker.refresh(pending.chatId);
    if (pending.kind == InteractionDraftKind.question) {
      final items = _hub.broker.pendingQuestions(pending.chatId);
      for (final item in items) {
        if (item.id == pending.cardId) return item.answerDraft;
      }
      return null;
    }
    final items = _hub.broker.pendingApprovals(pending.chatId);
    for (final item in items) {
      if (item.id == pending.cardId) return item.answerDraft;
    }
    return null;
  }

  /// Повтор после сетевого сбоя с растущей паузой.
  void _retryInteractionDraft(_PendingInteractionDraft pending) {
    if (_pendingInteractionDrafts.containsKey(pending.cardId)) return;
    final attempt = (_interactionDraftRetries[pending.cardId] ?? 0) + 1;
    _interactionDraftRetries[pending.cardId] = attempt;
    final shift = attempt > 4 ? 4 : attempt - 1;
    final delay = Duration(seconds: 2 << shift);
    _pendingInteractionDrafts[pending.cardId] = pending;
    _interactionDraftTimers[pending.cardId]?.cancel();
    _interactionDraftTimers[pending.cardId] = Timer(delay, () {
      _interactionDraftTimers.remove(pending.cardId);
      unawaited(_saveInteractionDraft(pending.cardId));
    });
  }

  /// Сохраняет всё, что не успело уйти, при закрытии экрана.
  Future<void> _flushInteractionDrafts() async {
    final pending = [..._pendingInteractionDrafts.values];
    _pendingInteractionDrafts.clear();
    _interactionDraftRetries.clear();
    for (final item in pending) {
      if (_savingInteractionDrafts.contains(item.cardId)) continue;
      try {
        await _writeInteractionDraft(item);
      } on Object {
        // Экран уже закрывается: показать ошибку некому.
      }
    }
  }

  InteractionDraft? _interactionDraftOf(
    ChatState from,
    InteractionDraftKind kind,
    String cardId,
  ) => switch (kind) {
    InteractionDraftKind.question => _questionOf(from, cardId)?.answerDraft,
    InteractionDraftKind.approval => _approvalOf(from, cardId)?.answerDraft,
  };

  UserQuestion? _questionOf(ChatState from, String id) {
    for (final question in from.questions) {
      if (question.id == id) return question;
    }
    return null;
  }

  ApprovalRequest? _approvalOf(ChatState from, String id) {
    for (final approval in from.approvals) {
      if (approval.id == id) return approval;
    }
    return null;
  }

  /// Копия состояния с новым черновиком одной карточки.
  ChatState _withInteractionDraft(
    ChatState from,
    InteractionDraftKind kind,
    String cardId,
    InteractionDraft draft,
  ) => switch (kind) {
    InteractionDraftKind.question => from.copyWith(
      questions: [
        for (final question in from.questions)
          question.id == cardId
              ? question.copyWith(answerDraft: draft)
              : question,
      ],
    ),
    InteractionDraftKind.approval => from.copyWith(
      approvals: [
        for (final approval in from.approvals)
          approval.id == cardId
              ? approval.copyWith(answerDraft: draft)
              : approval,
      ],
    ),
  };

  Map<String, InteractionDraftConflict> _withoutInteractionDraftConflict(
    Map<String, InteractionDraftConflict> conflicts,
    String cardId,
  ) {
    if (!conflicts.containsKey(cardId)) return conflicts;
    return Map<String, InteractionDraftConflict>.of(conflicts)..remove(cardId);
  }

  /// Оставляет в перечитанном состоянии ещё не сохранённый текст карточек.
  ///
  /// Брокер знает только последнюю принятую сервером версию, а набранный текст
  /// живёт в состоянии до ответа на запись. Снимок карточек приходит по любому
  /// событию соседней карточки, и без этого переноса поле откатилось бы к
  /// прошлой ревизии прямо во время набора. Карточки без записи в пути и без
  /// конфликта берутся из снимка как есть: сервер для них источник истины.
  ChatState _keepUnsavedInteractionDrafts(ChatState from, ChatState next) {
    if (from.chatId != next.chatId) return next;
    final kept = <String>{
      ...from.interactionDraftConflicts.keys,
      ..._pendingInteractionDrafts.keys,
      ..._savingInteractionDrafts,
    };
    if (kept.isEmpty) return next;
    final questions = {
      for (final question in from.questions)
        if (kept.contains(question.id)) question.id: question.answerDraft,
    };
    final approvals = {
      for (final approval in from.approvals)
        if (kept.contains(approval.id)) approval.id: approval.answerDraft,
    };
    if (questions.isEmpty && approvals.isEmpty) return next;
    return next.copyWith(
      questions: [
        for (final question in next.questions)
          question.copyWith(
            answerDraft: questions[question.id] ?? question.answerDraft,
          ),
      ],
      approvals: [
        for (final approval in next.approvals)
          approval.copyWith(
            answerDraft: approvals[approval.id] ?? approval.answerDraft,
          ),
      ],
    );
  }

  /// Отменяет несохранённые записи карточек, которые уже закрыли.
  ///
  /// Иначе запись ушла бы на сервер после ответа и вернула `404`. Чужие чаты
  /// не трогаем: их карточки могут быть живы, пока этот экран смотрит другой.
  void _pruneInteractionDraftPending(ChatState from, String chatId) {
    final cardIds = {
      for (final question in from.questions) question.id,
      for (final approval in from.approvals) approval.id,
    };
    for (final entry in [..._pendingInteractionDrafts.entries]) {
      if (entry.value.chatId != chatId || cardIds.contains(entry.key)) {
        continue;
      }
      _pendingInteractionDrafts.remove(entry.key);
      _interactionDraftTimers.remove(entry.key)?.cancel();
      _interactionDraftRetries.remove(entry.key);
      _interactionDraftRevisions.remove(entry.key);
    }
  }

  /// Убирает конфликты карточек, которые уже закрыли.
  Map<String, InteractionDraftConflict> _prunedInteractionDraftConflicts(
    ChatState from,
  ) {
    if (from.interactionDraftConflicts.isEmpty) {
      return from.interactionDraftConflicts;
    }
    final cardIds = {
      for (final question in from.questions) question.id,
      for (final approval in from.approvals) approval.id,
    };
    final next = {
      for (final entry in from.interactionDraftConflicts.entries)
        if (cardIds.contains(entry.key)) entry.key: entry.value,
    };
    return next.length == from.interactionDraftConflicts.length
        ? from.interactionDraftConflicts
        : next;
  }

  Future<void> _onEdited(
    ChatMessageEdited event,
    Emitter<ChatState> emit,
  ) async {
    var accepted = false;
    try {
      accepted =
          await _session?.editUserMessage(
            event.messageId,
            event.text,
            attachments: event.attachments,
            mentions: event.mentions,
          ) ??
          false;
    } on AgentApiException catch (error) {
      if (error.code != 'attachment_unavailable') rethrow;
      // Файл, загруженный с телефона, истёк на сервере. Оставляем правку
      // открытой: пользователь прикрепит файл заново и повторит отправку.
      emit(
        state.copyWith(failure: error.userMessage, failureModelMissing: false),
      );
      event.onDone?.call(false);
      return;
    } on StateError catch (error) {
      emit(state.copyWith(failure: error.message));
    }
    await _reload(emit);
    event.onDone?.call(accepted);
  }

  Future<void> _onDeletedAfter(
    ChatDeletedAfter event,
    Emitter<ChatState> emit,
  ) async {
    try {
      await _session?.deleteAfter(event.messageId);
    } on StateError catch (error) {
      emit(state.copyWith(failure: error.message));
    }
    await _reload(emit);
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

  Future<void> _onModelChanged(
    ChatModelChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    if (chat == null) return;
    final modelChanged = chat.model != event.model.id;
    final updated = chat.copyWith(
      model: event.model.id,
      contextLength: event.model.contextLength,
      reasoning: event.reasoning,
    );
    await _hub.models.remember([event.model.id]);
    final saved = await _persistChat(
      updated,
      model: updated.model,
      reasoning: updated.reasoning,
    );
    final shown = saved.copyWith(contextLength: updated.contextLength);
    final limit = _contextLimitOf(shown, state.catalog, state.defaultModelId);
    emit(
      state.copyWith(
        chat: shown,
        contextLimit: limit,
        clearContextLimit: limit == null,
        contextWindowKnown: limit != null,
      ),
    );
    // Новое окно модели может быть меньше: проверяем бюджет сразу, не дожидаясь следующего хода.
    // Смена только уровня рассуждений окно не меняет.
    if (!modelChanged) return;
    final session = _session;
    if (session != null && !session.isRunning) unawaited(session.compactNow());
  }

  Future<void> _onReasoningChanged(
    ChatReasoningChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    if (chat == null || chat.reasoning == event.reasoning) return;
    final updated = chat.copyWith(reasoning: event.reasoning);
    final saved = await _persistChat(updated, reasoning: updated.reasoning);
    emit(state.copyWith(chat: saved));
  }

  Future<void> _onModelPinToggled(
    ChatModelPinToggled event,
    Emitter<ChatState> emit,
  ) async {
    final pins = [...state.pinnedModels];
    if (!pins.remove(event.modelId)) pins.add(event.modelId);
    if (pins.contains(event.modelId)) {
      await _hub.models.remember([event.modelId]);
    }
    await _hub.settings.savePinnedModels(pins);
    emit(state.copyWith(pinnedModels: pins));
  }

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

  Future<void> _onCompactRequested(
    ChatCompactRequested event,
    Emitter<ChatState> emit,
  ) async {
    final session = _session;
    if (session == null || session.isRunning) return;
    await session.compactNow(force: true);
  }

  /// Лента дошла до конца: двигаем общий курсор прочтения.
  ///
  /// Локальный снимок уменьшается сразу, не дожидаясь ответа сервера: если
  /// запрос потеряется, следующий проход по ленте повторит его. Ошибка не
  /// показывает баннер — чтение не должно мешать работе с чатом.
  Future<void> _onReadRequested(
    ChatReadRequested event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    final chatId = state.chatId;
    if (chat == null || chatId == null) return;
    // Следящий экран показывает позицию источника, а не читает чат сам.
    // Отметка прочтения сдвинула бы общий курсор по чужой ленте.
    if (state.following) return;
    final target = event.seq;
    if (target <= chat.lastReadSeq || target <= _lastReadRequested) return;
    _lastReadRequested = target;
    try {
      final updated = await _hub.chatStore.markRead(chatId, seq: target);
      if (isClosed || state.chatId != chatId) return;
      // Курсор мог быть ограничен сервером: следующая отметка сравнивается
      // с принятым значением, а не с отправленным.
      _lastReadRequested = updated.lastReadSeq;
      // Ответ несёт снимок чата на момент чтения курсора: заголовок, модель и
      // revision могли измениться, пока шёл запрос. Берём только поля чтения,
      // иначе этот снимок откатил бы чужие изменения в другом окне.
      final merged = (state.chat ?? updated).copyWith(
        lastReadSeq: updated.lastReadSeq,
        readRevision: updated.readRevision,
        lastMessageSeq: updated.lastMessageSeq,
        unreadCount: updated.unreadCount,
      );
      emit(state.copyWith(chat: merged, clearUnreadFromSeq: true));
    } on Object catch (error, stack) {
      // Следующая прокрутка вниз или новое сообщение повторят запрос.
      _lastReadRequested = 0;
      AppLog.root.warning('cannot mark chat $chatId read', error, stack);
    }
  }

  /// Опускает водяной знак отправленных отметок до курсора из снимка.
  ///
  /// Курсор откатывается, когда история перезаписывается (правка,
  /// перегенерация, «удалить после»): освободившиеся `seq` достаются новым
  /// сообщениям. Если водяной знак оставить выше, лента у нижней границы не
  /// сможет отметить их прочитанными, и unread будет висеть на открытом чате,
  /// пока нумерация не обгонит старое значение.
  void _syncReadWatermark(Chat? chat) {
    final lastRead = chat?.lastReadSeq ?? 0;
    if (_lastReadRequested > lastRead) _lastReadRequested = lastRead;
  }

  Future<void> _onDailyBudgetChanged(
    ChatDailyBudgetChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    await _hub.settings.saveDailyBudget(chatId, event.budgetUsd);
    emit(
      state.copyWith(
        dailyBudgetUsd: event.budgetUsd,
        clearDailyBudget: event.budgetUsd == null,
      ),
    );
  }

  Future<void> _onPolicyChanged(
    ChatPolicyChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    if (chat == null) return;
    final updated = chat.copyWith(policyMode: event.mode);
    final saved = await _persistChat(updated, policyMode: updated.policyMode);
    emit(state.copyWith(chat: saved));
  }

  Future<void> _onHostChanged(
    ChatHostChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    if (chat == null || (_session?.isRunning ?? false)) return;
    if (state.unsaved) {
      final host = state.hosts.where((h) => h.id == event.hostId).firstOrNull;
      final workspace = host == null
          ? null
          : _hub.projects.configuredWorkspace(host);
      final updated = chat.copyWith(
        hostId: event.hostId,
        workspace: workspace,
        clearWorkspace: workspace == null,
        clearProjectId: true,
      );
      emit(state.copyWith(chat: updated, clearProject: true));
      return;
    }
    final updated = await _hub.projects.relocate(chat, hostId: event.hostId);
    final project = await _hub.projectStore.forChat(updated.id);
    emit(state.copyWith(chat: updated, project: project, trustNeeded: false));
  }

  /// Принимает уже выполненный сервером перенос на другой Host.
  ///
  /// Повторный `relocate` здесь не вызывается: сервер уже записал новую пару
  /// «хост + папка» и, возможно, создал её. Остаётся показать актуальный чат и
  /// проект, не дожидаясь следующего открытия экрана.
  Future<void> _onHostHandoffApplied(
    ChatHostHandoffApplied event,
    Emitter<ChatState> emit,
  ) async {
    final chat = event.result.chat;
    final project = await _hub.projectStore.forChat(chat.id);
    if (isClosed || state.chatId != chat.id) return;
    emit(
      state.copyWith(
        chat: chat,
        project: project,
        clearProject: project == null,
        trustNeeded: false,
      ),
    );
  }

  Future<void> _onWorkspaceChanged(
    ChatWorkspaceChanged event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    if (chat == null) return;
    if (state.unsaved) {
      final trimmed = event.workspace?.trim();
      final workspace = trimmed == null || trimmed.isEmpty ? null : trimmed;
      final updated = chat.copyWith(
        workspace: workspace,
        clearWorkspace: workspace == null,
        clearProjectId: true,
      );
      emit(state.copyWith(chat: updated, clearProject: true));
      return;
    }
    final updated = await _hub.projects.relocate(
      chat,
      workspace: event.workspace,
      workspaceSpecified: true,
    );
    final project = await _hub.projectStore.forChat(updated.id);
    emit(state.copyWith(chat: updated, project: project, trustNeeded: false));
  }

  Future<void> _onTrusted(
    ChatWorkspaceTrusted event,
    Emitter<ChatState> emit,
  ) async {
    final chat = state.chat;
    final project = state.project;
    if (chat == null) return;
    if (project != null) {
      await _hub.projects.trustWorkspace(project.id);
      final updated = await _hub.projectStore.byId(project.id);
      emit(state.copyWith(project: updated, trustNeeded: false));
      return;
    }
    final workspace = chat.workspace;
    if (workspace == null) return;
    await _hub.settings.setTrusted(chat.hostId, workspace, trusted: true);
    emit(state.copyWith(trustNeeded: false));
  }

  Future<void> _onRunStop(
    ChatRunStopRequested event,
    Emitter<ChatState> emit,
  ) async {
    final exec = _hub.registry.find(event.runId);
    if (exec == null) return;
    await _hub.registry.stop(exec, force: false);
  }

  /// Забирает управление терминалом или просит его у владельца.
  ///
  /// Ошибку не глотаем в состоянии: событие `runClaimChanged` уже принесёт
  /// актуальный снимок, а ответ сервера нужен для мгновенной реакции. Если
  /// запрос отклонён, интерфейс останется на прежнем состоянии.
  Future<void> _onRunControlTake(
    ChatRunControlTakeRequested event,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    final run = state.runs.where((item) => item.id == event.runId).firstOrNull;
    final expected = run?.control?.generation;
    try {
      final claim = await _hub.registry.claimControl(
        chatId,
        event.runId,
        expectedGeneration: expected,
        request: event.request,
      );
      _applyRunControl(chatId, claim, emit);
    } on AgentApiException catch (error) {
      if (error.status == 409) return;
      rethrow;
    }
  }

  /// Освобождает управление или передаёт его ожидающему экрану.
  Future<void> _onRunControlRelease(
    ChatRunControlReleaseRequested event,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    final run = state.runs.where((item) => item.id == event.runId).firstOrNull;
    final expected = run?.control?.generation;
    try {
      final claim = await _hub.registry.releaseControl(
        chatId,
        event.runId,
        expectedGeneration: expected,
        handoffToRequester: event.handoffToRequester,
      );
      _applyRunControl(chatId, claim, emit);
    } on AgentApiException catch (error) {
      if (error.status == 409) return;
      rethrow;
    }
  }

  /// Заменяет lease одного запуска, не перечитывая журнал шагов.
  ///
  /// Ответ приходит асинхронно: пользователь мог за это время уйти с чата или
  /// закрыть экран. Тогда lease относится к прежнему состоянию, и выпускать
  /// его незачем: блок закрывается или уже показывает другой чат.
  void _applyRunControl(
    String chatId,
    RunControlState claim,
    Emitter<ChatState> emit,
  ) {
    if (isClosed || state.chatId != chatId) return;
    emit(
      state.copyWith(
        runs: [
          for (final run in state.runs)
            run.id == claim.runId ? run.copyWith(control: claim) : run,
        ],
      ),
    );
  }

  Future<void> _onSessionEvent(
    _SessionEvent wrapper,
    Emitter<ChatState> emit,
  ) async {
    final event = wrapper.event;
    switch (event) {
      case AgentTurnStarted():
        _stream.value = _stream.value.copyWith(text: '', reasoning: '');
        emit(
          state.copyWith(
            isRunning: true,
            stepLimitReached: false,
            budgetReached: false,
            stalledReached: false,
            paused: false,
            pauseRequested: false,
            clearRecovery: true,
            clearFailure: true,
          ),
        );
      case AgentTurnFinished(:final end, :final origin):
        final localStop = _locallyStopped;
        _locallyStopped = false;
        final notice = end == TurnEnd.stopped && !localStop
            ? _foreignActionNotice(
                state,
                kind: ChatActionNoticeKind.turnStopped,
                origin: origin,
                id:
                    '${origin?.deviceKey ?? ''}:'
                    '${origin?.at?.microsecondsSinceEpoch ?? ''}',
              )
            : null;
        final notices = notice == null
            ? state.actionNotices
            : _withActionNotice(state.actionNotices, notice);
        _stream.value = _stream.value.copyWith(text: '', reasoning: '');
        emit(
          state.copyWith(
            isRunning: false,
            stepLimitReached: end == TurnEnd.stepLimit,
            budgetReached: end == TurnEnd.budget,
            stalledReached: end == TurnEnd.stalled,
            paused: end == TurnEnd.paused,
            pauseRequested: false,
            clearRecovery: true,
            queue: _visibleQueueItems(),
            actionNotices: notices,
          ),
        );
        if (notice != null) _scheduleActionNotice(notice);
        await _reload(emit);
      case AgentPauseChanged(:final requested):
        emit(state.copyWith(pauseRequested: requested));
      case AgentTurnSnapshot(
        :final text,
        :final reasoning,
        :final isRunning,
        :final paused,
        :final pauseRequested,
        :final recovery,
      ):
        _stream.value = _stream.value.copyWith(
          text: text,
          reasoning: reasoning,
        );
        emit(
          state.copyWith(
            isRunning: isRunning,
            paused: paused,
            pauseRequested: pauseRequested,
            recovery: recovery,
            clearRecovery: recovery == null,
          ),
        );
      case AgentTextDelta(:final text, :final reset):
        _stream.value = _stream.value.copyWith(
          text: reset ? '' : '${_stream.value.text}$text',
        );
      case AgentReasoningDelta(:final text, :final reset):
        _stream.value = _stream.value.copyWith(
          reasoning: reset ? '' : '${_stream.value.reasoning}$text',
        );
      case AgentMessageAdded(:final message):
        final isAssistant = message.role == MessageRole.assistant;
        if (isAssistant) {
          _stream.value = _stream.value.copyWith(text: '', reasoning: '');
        }
        emit(state.copyWith(messages: withMessage(state.messages, message)));
      case AgentRunChanged(:final run):
        // `runChanged` не несёт lease: он живёт в памяти. Активный запуск
        // сохраняет уже известное управление, завершившийся — теряет его
        // вместе с терминалом.
        final existing = state.runs
            .where((item) => item.id == run.id)
            .firstOrNull
            ?.control;
        final active = run.isActive;
        final nextRun = run.control == null && existing != null && active
            ? run.copyWith(control: existing)
            : run.copyWith(clearControl: !active);
        _stream.value = _stream.value.copyWith(
          live: liveWithRuns(_stream.value.live, state.runs, nextRun),
        );
        emit(state.copyWith(runs: withRun(state.runs, nextRun)));
      case AgentRunClaimChanged(:final runId, :final claim):
        emit(
          state.copyWith(
            runs: [
              for (final run in state.runs)
                run.id == runId ? run.copyWith(control: claim) : run,
            ],
          ),
        );
      case AgentTurnChangesetChanged():
        break;
      case AgentQueueChanged():
        emit(state.copyWith(queue: _visibleQueueItems()));
      case AgentFailureRaised(:final failure):
        emit(
          state.copyWith(
            failure: failure.message,
            failureModelMissing: failure is LlmFailure && failure.modelNotFound,
          ),
        );
      case AgentTrustNeeded():
        emit(state.copyWith(trustNeeded: true));
      case AgentUsageUpdated(
        :final promptTokens,
        :final estimated,
        :final contextWindowKnown,
        :final limit,
        :final breakdown,
        :final dailyCostUsd,
        :final dailyBudgetUsd,
      ):
        emit(
          state.copyWith(
            promptTokens: promptTokens,
            promptTokensEstimated: estimated,
            contextWindowKnown: contextWindowKnown,
            contextLimit: limit,
            contextBreakdown: breakdown,
            dailyCostUsd: dailyCostUsd,
            dailyBudgetUsd: dailyBudgetUsd,
          ),
        );
      case AgentStateChanged():
        await _reload(emit);
      case AgentChatDeleted(:final chatId):
        if (chatId != state.chatId) return;
        await _markDeleted(emit, chatId);
    }
  }

  Future<void> _onReconnect(_Reconnect event, Emitter<ChatState> emit) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    // Связь вернулась: подсказка про новый чат больше не объясняет сбой, а
    // текст, если он ещё нужен, остаётся в поле.
    if (state.failureNewChatOffline) {
      emit(state.copyWith(failureNewChatOffline: false));
    }
    // Очередь устройства — первая: пока связь не восстановлена, сообщение
    // остаётся на экране; после неё снимок чата уже содержит отправленное.
    await _flushOutbox();
    if (isClosed) return;
    // Владение чатом живёт в памяти сервера: за время обрыва его могли снять,
    // передать дальше или потерять вместе с перезапуском. Без этого чтения
    // источник остался бы только для чтения, а новый владелец — писателем.
    unawaited(_refreshHandoffState(chatId: chatId));
    try {
      // openChat на удалённом клиенте заново читает очередь, снимок хода и
      // карточки; локальному восстановлению это не вредит.
      await _session?.restoreUnanswered();
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot restore chat $chatId', error, stack);
    }
    try {
      await _reload(emit);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot reload chat $chatId', error, stack);
      return;
    }
    if (isClosed || state.chatId != chatId) return;
    _chatLoaded = true;
    final Chat? chat;
    try {
      chat = await _hub.chatStore.chat(chatId);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot reload draft $chatId', error, stack);
      return;
    }
    if (chat == null || isClosed || state.chatId != chatId) return;
    final before = _drafts.of(chatId);
    final beforeEdits = _drafts.editsOf(chatId);
    if (!_drafts.applyRemote(chatId, chat)) return;
    final after = _drafts.of(chatId);
    final afterEdits = _drafts.editsOf(chatId);
    if (after != before) {
      emit(
        _pushDraft(
          state.copyWith(messageEditsId: state.messageEditsId + 1),
          after,
        ),
      );
      return;
    }
    if (!mapEquals(afterEdits, beforeEdits)) {
      emit(state.copyWith(messageEditsId: state.messageEditsId + 1));
    }
  }

  Future<void> _onConflictKeepLocal(
    ChatDraftConflictKeepLocal event,
    Emitter<ChatState> emit,
  ) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    await _drafts.keepLocal(chatId, kind: state.draftConflict?.kind);
    final next = _drafts.conflictFor(chatId);
    emit(state.copyWith(draftConflict: next, clearDraftConflict: next == null));
  }

  void _onConflictAcceptRemote(
    ChatDraftConflictAcceptRemote event,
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

  ClientSessionApi? get _sessions {
    final Object hub = _hub;
    return hub is ClientSessionApi ? hub : null;
  }

  Future<void> _refreshSessions(ClientSessionApi sessions) async {
    try {
      await sessions.refreshClientSessions();
    } on Object {
      // Присутствие не критично для работы чата.
    }
  }

  /// Убирает зависшее подключение другого экрана по fingerprint.
  ///
  /// Возвращает `false`, если встроенный агент не имеет сессий или запрос не
  /// прошёл: диалог покажет ошибку и оставит список открытым.
  Future<bool> disconnectClientSession(String id) async {
    final sessions = _sessions;
    if (sessions == null) return false;
    try {
      await sessions.closeClientSession(id);
      return true;
    } on Object {
      return false;
    }
  }

  ClientDevicesApi? get _devices {
    final Object hub = _hub;
    return hub is ClientDevicesApi ? hub : null;
  }

  /// Умеет ли подключённый агент постоянный реестр устройств.
  ///
  /// Старый сервер и встроенный агент реестра не имеют: диалог экранов не
  /// показывает действия с устройством.
  bool get supportsClientDevices {
    final Object hub = _hub;
    return hub is ClientDevicesApi && hub.supportsClientDevices;
  }

  /// Загружает реестр устройств для списка экранов.
  Future<List<ClientDeviceView>> loadClientDevices() async {
    final devices = _devices;
    if (devices == null) return const [];
    try {
      return await devices.refreshClientDevices();
    } on Object {
      return const [];
    }
  }

  /// Переименовывает устройство. `false` — запрос не прошёл.
  Future<bool> renameClientDevice(String id, String name) async {
    final devices = _devices;
    if (devices == null) return false;
    try {
      await devices.renameClientDevice(id, name);
      await rememberCurrentDeviceName(
        settings: _settings,
        sessions: state.clientSessions,
        deviceId: id,
        name: name,
      );
      return true;
    } on Object {
      return false;
    }
  }

  /// Отключает остальные экраны устройства по его ключу.
  Future<bool> disconnectClientDevice(String id) async {
    final devices = _devices;
    if (devices == null) return false;
    try {
      await devices.disconnectClientDevice(id);
      return true;
    } on Object {
      return false;
    }
  }

  /// Умеет ли подключённый агент ручной выбор основного устройства.
  bool get supportsControl => _sessions?.supportsControl ?? false;

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Возвращает false, если действие недоступно или сервер его отклонил.
  Future<bool> takeControl(String deviceKey) async {
    final sessions = _sessions;
    if (sessions == null || !sessions.supportsControl) return false;
    try {
      await sessions.takeControl(deviceKey);
      return true;
    } on Object {
      return false;
    }
  }

  /// Снимает ручной выбор с устройства.
  Future<bool> releaseControl(String deviceKey) async {
    final sessions = _sessions;
    if (sessions == null || !sessions.supportsControl) return false;
    try {
      await sessions.releaseControl(deviceKey);
      return true;
    } on Object {
      return false;
    }
  }

  ClientHandoffApi? get _handoffApi {
    final Object hub = _hub;
    return hub is ClientHandoffApi ? hub : null;
  }

  /// Умеет ли подключённый агент передачу чата на другой экран.
  ///
  /// Встроенный агент и старый демон не умеют: действие в списке экранов
  /// скрыто, а чат работает как раньше.
  bool get supportsHandoff => _handoffApi?.supportsHandoff ?? false;

  /// Умеет ли сервер переносить всю рабочую область.
  ///
  /// Перенос области — отдельная возможность сервера: старый демон умеет
  /// только один чат, поэтому диалог экранов не предлагает лишнее действие.
  bool get supportsWorkspaceHandoff =>
      _handoffApi?.supportsHandoff == true &&
      _handoffApi?.supportsWorkspace == true;

  HostHandoffApi? get _hostHandoffApi {
    final Object hub = _hub;
    return hub is HostHandoffApi ? hub : null;
  }

  /// Умеет ли подключённый агент переносить чат на другой Host с папкой.
  ///
  /// Старый демон этого не умеет: тогда смена хоста остаётся прежней и не
  /// трогает рабочую папку. Встроенный агент объявляет возможность только
  /// когда сервис переноса подключён в DI.
  bool get supportsHostHandoff => _hostHandoffApi?.supportsHostHandoff ?? false;

  /// Проверяет перенос на [targetHostId] без копирования файлов.
  Future<HostHandoffPreview> previewHostHandoff(
    String targetHostId, {
    String? targetWorkspace,
  }) {
    final api = _hostHandoffApi;
    final chatId = state.chatId;
    if (api == null || chatId == null) {
      throw const AgentApiException(
        501,
        'not_supported',
        'host handoff is not available',
      );
    }
    return api.previewHostHandoff(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: targetWorkspace,
    );
  }

  /// Выполняет перенос и обновляет состояние открытого чата.
  ///
  /// Ошибки не глотаются: диалог показывает код (`workspace_target_not_empty`,
  /// `chat_running`), чтобы пользователь понимал, что именно поправить.
  Future<HostHandoffResult> handoffHost(
    String targetHostId, {
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    final api = _hostHandoffApi;
    final chatId = state.chatId;
    if (api == null || !api.supportsHostHandoff || chatId == null) {
      throw const AgentApiException(
        501,
        'not_supported',
        'host handoff is not available',
      );
    }
    if (_session?.isRunning ?? false) {
      throw const AgentApiException(
        409,
        'chat_running',
        'the chat is still running',
      );
    }
    final result = await api.handoffHost(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: targetWorkspace,
      expectedRevision: expectedRevision ?? state.chat?.revision,
    );
    if (!isClosed) add(ChatHostHandoffApplied(result));
    return result;
  }

  /// События handoff агента. Диалог экранов очищает по ним ожидание ответа,
  /// а встроенный агент отдаёт пустой поток.
  Stream<ClientHandoffEvent> get handoffEvents =>
      _handoffApi?.handoffEvents ?? const Stream<ClientHandoffEvent>.empty();

  /// Просит другой экран продолжить открытый чат.
  ///
  /// Перед запросом черновик и правки сохраняются: иначе целевой экран увидел
  /// бы старую версию, а источник остался бы с «потерянной» правкой. Если
  /// черновик конфликтует, передача не начинается: решать конфликт должен
  /// пользователь, а не перенос.
  Future<HandoffRequestProblem?> handoffTo(
    String targetSessionId,
    ClientHandoffMode mode, {
    bool workspace = false,
  }) async {
    final api = _handoffApi;
    final chatId = state.chatId;
    if (api == null || !api.supportsHandoff || chatId == null) {
      return HandoffRequestProblem.unsupported;
    }
    if (state.handedOff) return HandoffRequestProblem.busy;
    if (_drafts.conflictFor(chatId) != null) {
      return HandoffRequestProblem.draftConflict;
    }
    _saveDraft();
    await _drafts.flush();
    if (_drafts.conflictFor(chatId) != null) {
      return HandoffRequestProblem.draftConflict;
    }
    // Локальный якорь ленты переносим вместе с чатом: целевой экран откроет
    // ленту там, где пользователь остановился, а не в конце. Null — источник
    // был у нижней границы, и целевой экран сам решит, где открыть.
    final anchorSeq = await _anchors?.read(chatId);
    try {
      await api.requestHandoff(
        chatId,
        targetSessionId: targetSessionId,
        mode: mode,
        anchorSeq: anchorSeq,
        workspace: workspace,
      );
      return null;
    } on AgentApiException catch (error) {
      return switch (error.code) {
        'handoff_not_supported' ||
        'workspace_not_supported' => HandoffRequestProblem.unsupported,
        'handoff_in_progress' ||
        'handoff_unavailable' ||
        'chat_handed_off' => HandoffRequestProblem.busy,
        // Целевой экран уже отключился или это тот же экран: диалог говорит
        // «не удалось отправить», а не «экран не умеет принимать чат».
        _ => HandoffRequestProblem.unavailable,
      };
    } on Object {
      return HandoffRequestProblem.unavailable;
    }
  }

  /// Перечитывает активные передачи и обновляет режим только для чтения.
  Future<void> _refreshHandoffState({String? chatId}) async {
    final api = _handoffApi;
    final current = chatId ?? state.chatId;
    if (api == null || current == null) return;
    try {
      final snapshot = await api.refreshHandoffs();
      if (isClosed) return;
      // Кэш обновляем всегда: снимок описывает все чаты, и следующий открытый
      // чат должен получить актуального владельца без лишнего запроса.
      _storeHandoffOwners(snapshot);
      if (state.chatId != current) return;
      add(_HandoffOwnerChanged(snapshot.ownerOf(current)));
    } on Object {
      // Старый сервер или сеть: чат остаётся доступным, пока не придёт
      // событие или не сработает серверная проверка.
    }
  }

  /// Заменяет кэш владельцев снимком.
  ///
  /// Снимок важнее накопленного: события могли не дойти, пока SSE был закрыт,
  /// и частичное слияние оставило бы фантомного владельца.
  void _storeHandoffOwners(ClientHandoffSnapshot snapshot) {
    _handoffOwners
      ..clear()
      ..addEntries([
        for (final owner in snapshot.active)
          if (!owner.ownedByCurrent)
            MapEntry(owner.chatId, (
              deviceName: owner.ownerDeviceName,
              // Кнопку возврата показывает только участник передачи: третий
              // экран видит чат только для чтения.
              releaseId: owner.canRelease ? owner.handoffId : null,
            )),
      ]);
  }

  /// Выключает режим слежения на этом экране.
  ///
  /// Возвращает false, если встроенный агент не умеет режим или запрос не
  /// прошёл. После успеха сервер присылает снимок присутствия без
  /// `followSession`, и композер снова становится доступен.
  Future<bool> stopFollowing() async {
    final sessions = _sessions;
    if (sessions == null || !state.following) return false;
    try {
      await sessions.stopFollowing();
      return true;
    } on Object {
      return false;
    }
  }

  /// Возвращает управление чатом на этот экран.
  ///
  /// Снимает принятую передачу: сервер удаляет владельца, после чего писать
  /// снова может любой экран. `false` — снять передачу не удалось или чат
  /// остался за другим экраном; состояние в обоих случаях перечитывается.
  Future<bool> releaseHandoff() async {
    final api = _handoffApi;
    final chatId = state.chatId;
    final handoffId = state.handedOffHandoffId;
    if (api == null || chatId == null || handoffId == null) return false;
    try {
      await api.cancelHandoff(handoffId);
    } on AgentApiException catch (error) {
      // `handoff_unavailable` значит, что записи уже нет. Свободен ли чат на
      // самом деле, покажет снимок: передачу мог снять другой экран, а могла
      // остаться чужая.
      if (error.code != 'handoff_unavailable') return false;
    } on Object {
      return false;
    }
    try {
      final snapshot = await api.refreshHandoffs();
      if (isClosed) return false;
      _storeHandoffOwners(snapshot);
      final owner = snapshot.ownerOf(chatId);
      // Пока шёл запрос, пользователь мог открыть другой чат: чужой снимок в
      // его состояние не применяем, но кэш уже обновлён.
      if (state.chatId == chatId) add(_HandoffOwnerChanged(owner));
      return owner == null || owner.ownedByCurrent;
    } on Object {
      return false;
    }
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
            ? await _readAnchor(change.chatId, _lastKnownSeq(state))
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

  /// Просит ленту открытого чата перейти к сохранённой позиции.
  ///
  /// Отдельный номер запроса нужен, чтобы переход сработал и тогда, когда
  /// якорь совпадает с уже сохранённым: пользователь мог уйти вперёд, а
  /// handoff вернул его на переданное место.
  void _emitRestoreAnchor(Emitter<ChatState> emit, int seq) {
    emit(
      state.copyWith(
        restoreAnchorSeq: seq,
        restoreAnchorRevision: state.restoreAnchorRevision + 1,
      ),
    );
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

  List<ClientSessionView> _otherSessions(String? chatId) {
    if (chatId == null) return const [];
    return [
      for (final session in _sessionsList)
        if (!session.current &&
            session.activeChatId == chatId &&
            session.online)
          session,
    ];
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

  /// Текущая клиентская сессия из последнего снимка присутствия.
  ClientSessionView? _currentSession() {
    for (final session in _sessionsList) {
      if (session.current) return session;
    }
    return null;
  }

  /// Перечитывает карточки после смены манифеста.
  Future<void> _refreshCardsForCapabilities(String chatId) async {
    try {
      await _hub.broker.refresh(chatId);
    } on Object {
      // Следующее событие или открытие чата перечитает снимок снова.
    }
    if (!isClosed && state.chatId == chatId) add(const _Refresh());
  }

  void _onLiveChunk(_LiveChunk event, Emitter<ChatState> emit) {
    _pendingLive.putIfAbsent(event.runId, StringBuffer.new).write(event.text);
    _liveTimer ??= Timer(_liveThrottle, () {
      _liveTimer = null;
      add(const _LiveFlush());
    });
  }

  void _onLiveFlush(_LiveFlush event, Emitter<ChatState> emit) {
    final next = Map<String, String>.of(_stream.value.live);
    for (final entry in _pendingLive.entries) {
      next[entry.key] = '${next[entry.key] ?? ''}${entry.value}';
    }
    _pendingLive.clear();
    _stream.value = _stream.value.copyWith(live: next);
  }

  Future<void> _onStepsChanged(
    _StepsChanged event,
    Emitter<ChatState> emit,
  ) async {
    final display = await _hub.settings.readStepsDisplay();
    emit(state.copyWith(stepsDisplay: display));
  }

  /// Перечитывает закрепления из БД: источник правды один, поэтому состояние чата совпадает с настройками.
  Future<void> _onPinnedChanged(
    _PinnedChanged event,
    Emitter<ChatState> emit,
  ) async {
    final pinned = await _hub.settings.readPinnedModels();
    emit(state.copyWith(pinnedModels: pinned));
  }

  Future<void> _onDefaultModelChanged(
    _DefaultModelChanged event,
    Emitter<ChatState> emit,
  ) async {
    final model = await _hub.settings.read(SettingsRepository.keyDefaultModel);
    final reasoning = await _hub.settings.readReasoning(
      SettingsRepository.keyDefaultReasoning,
    );
    // Чат без своей модели следует за моделью по умолчанию: вместе с ней
    // меняется и окно контекста.
    final own = state.chat?.model;
    final followsDefault = own == null || own.isEmpty;
    final limit = followsDefault
        ? _contextLimitOf(state.chat, state.catalog, model)
        : state.contextLimit;
    emit(
      state.copyWith(
        defaultModelId: model,
        defaultReasoning: reasoning,
        contextLimit: limit,
        clearContextLimit: followsDefault && limit == null,
        contextWindowKnown: followsDefault
            ? limit != null
            : state.contextWindowKnown,
      ),
    );
  }

  Future<void> _onRefresh(_Refresh event, Emitter<ChatState> emit) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    emit(_cardsSnapshot(state, chatId));
  }

  /// Снимок карточек из брокера без потери несохранённого текста.
  ///
  /// Брокер знает только версию, принятую сервером, а набранный текст живёт в
  /// состоянии до ответа на запись. Поэтому снимок объединяется с ним, а
  /// отложенные записи и конфликты уже закрытых карточек снимаются: иначе чужая
  /// резолюция затирала бы поле соседней карточки, пока пользователь печатает.
  ChatState _cardsSnapshot(ChatState from, String chatId) {
    final next = _keepUnsavedInteractionDrafts(
      from,
      from.copyWith(
        approvals: _hub.broker.pendingApprovals(chatId),
        questions: _hub.broker.pendingQuestions(chatId),
        editFileChanges: _hub.broker.pendingEditFileChanges(chatId),
      ),
    );
    _pruneInteractionDraftPending(next, chatId);
    return next.copyWith(
      interactionDraftConflicts: _prunedInteractionDraftConflicts(next),
    );
  }

  /// Чат, сообщения и запуски из БД. Без emit: вызывающий сам решает, когда перерисовать экран.
  ///
  /// Удалённого чата может уже не быть: тогда сообщения и запуски не читаются,
  /// иначе удалённый экран получал бы лишнюю ошибку вместо понятного состояния.
  Future<({Chat? chat, List<ChatMessage> messages, List<ToolRun> runs})>
  _readChat(String chatId) async {
    final chat = await _hub.chatStore.chat(chatId);
    if (chat == null) {
      return (
        chat: null,
        messages: const <ChatMessage>[],
        runs: const <ToolRun>[],
      );
    }
    final messages = await _hub.chatStore.messages(chatId);
    final runs = await _hub.chatStore.toolRunsForChat(chatId);
    return (chat: chat, messages: messages, runs: runs);
  }

  /// Переводит открытый чат в состояние «удалён»: снимает подписки, убирает
  /// черновик и очищает ленту. Экран по этому признаку закрывает маршрут.
  Future<void> _markDeleted(Emitter<ChatState> emit, String chatId) async {
    if (isClosed || state.chatId != chatId || state.chatDeleted) return;
    await outbox?.forgetChats(outboxProfile, [chatId]);
    _drafts.discard(chatId);
    final anchors = _anchors;
    if (anchors != null) unawaited(anchors.forget(chatId));
    await _detach();
    if (isClosed || state.chatId != chatId) return;
    _stream.value = ChatStreamState.empty;
    emit(
      state.copyWith(
        chatDeleted: true,
        loading: false,
        isRunning: false,
        messages: const [],
        runs: const [],
        queue: const [],
        pendingActions: const [],
        approvals: const [],
        questions: const [],
        editFileChanges: const [],
        draft: '',
        attachments: const [],
        mentions: const [],
        draftId: state.draftId + 1,
        clearDraftConflict: true,
      ),
    );
  }

  Future<void> _reload(Emitter<ChatState> emit) async {
    final chatId = state.chatId;
    if (chatId == null) return;
    final snapshot = await _readChat(chatId);
    if (snapshot.chat == null) {
      await _markDeleted(emit, chatId);
      return;
    }
    _syncReadWatermark(snapshot.chat);
    final usage = await _usageOf(chatId);
    final activeIds = {
      for (final r in snapshot.runs)
        if (r.isActive) r.id,
    };
    final live = {
      for (final entry in _stream.value.live.entries)
        if (activeIds.contains(entry.key)) entry.key: entry.value,
    };
    final limit = _contextLimitOf(
      snapshot.chat,
      state.catalog,
      state.defaultModelId,
    );
    _stream.value = _stream.value.copyWith(live: live);
    final next = state.copyWith(
      chat: snapshot.chat,
      messages: snapshot.messages,
      runs: snapshot.runs,
      approvals: _hub.broker.pendingApprovals(chatId),
      questions: _hub.broker.pendingQuestions(chatId),
      editFileChanges: _hub.broker.pendingEditFileChanges(chatId),
      isRunning: _session?.isRunning ?? false,
      paused: _session?.turnSnapshot.paused ?? false,
      pauseRequested: _session?.turnSnapshot.pauseRequested ?? false,
      queue: _visibleQueueItems(),
      contextLimit: limit,
      clearContextLimit: limit == null,
      contextWindowKnown: limit != null,
      dailyCostUsd: usage.usage.costUsd,
      dailyBudgetUsd: usage.budget,
      clearDailyBudget: usage.budget == null,
      compactionInfo: usage.compaction,
      clearCompactionInfo: usage.compaction == null,
      chatDeleted: false,
    );
    // Перечитывание чата не должно стирать текст карточки, который ещё не
    // дошёл до сервера: снимок перезапускается после хода, правки сообщения
    // или переподключения и случается прямо во время набора.
    emit(_keepUnsavedInteractionDrafts(state, next));
  }

  Future<
    ({ChatDailyUsage usage, double? budget, ChatCompactionInfo? compaction})
  >
  _usageOf(String chatId) async => (
    usage: await _hub.settings.readDailyUsage(chatId),
    budget: await _hub.settings.readDailyBudget(chatId),
    compaction: await _hub.settings.readCompactionInfo(chatId),
  );

  List<QueuedPrompt> _queueItems() => [...?_session?.queue];

  /// Очередь без элементов, которые пользователь уже убрал, но действие ещё
  /// не дошло до сервера.
  ///
  /// Скрытие выводится из отложенных действий, а не хранится в состоянии:
  /// иначе любой снимок очереди из сессии возвращал бы элемент на экран, а
  /// отмена действия оставляла бы его скрытым навсегда. [chatId] нужен при
  /// сборке состояния другого чата, когда `state` ещё указывает на прежний.
  List<QueuedPrompt> _visibleQueueItems({String? chatId}) {
    final items = _queueItems();
    final store = outbox;
    final target = chatId ?? state.chatId;
    if (store == null || target == null || items.isEmpty) return items;
    final hidden = <String>{
      for (final action in store.actionsFor(outboxProfile, chatId: target))
        if (action.kind == PendingActionKind.queueRemove &&
            action.state == PendingActionState.pending &&
            action.itemId != null)
          action.itemId!,
    };
    if (hidden.isEmpty) return items;
    return [
      for (final item in items)
        if (!hidden.contains(item.id)) item,
    ];
  }

  /// Отложенные действия открытого чата.
  List<PendingAction> _outboxActions(String? chatId) {
    final store = outbox;
    if (store == null || chatId == null) return const [];
    return store.actionsFor(outboxProfile, chatId: chatId);
  }

  /// Пробует отправить очередь после восстановления связи.
  ///
  /// Ошибка транспорта уже обработана внутри `ChatOutbox`: проход просто
  /// остановится до следующего переподключения. Здесь остаётся не дать
  /// неожиданной ошибке сломать перечитывание чата.
  Future<void> _flushOutbox() async {
    final store = outbox;
    if (store == null) return;
    try {
      await store.flush(_hub, profileId: outboxProfile);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot flush chat outbox', error, stack);
    }
  }

  void _onOutboxChanged(_OutboxChanged event, Emitter<ChatState> emit) {
    final chatId = state.chatId;
    if (chatId == null) return;
    final actions = _outboxActions(chatId);
    if (listEquals(actions, state.pendingActions)) return;
    // Скрытие элементов очереди выводится из действий: отмена в другом окне
    // должна вернуть элемент на экран.
    emit(state.copyWith(pendingActions: actions, queue: _visibleQueueItems()));
  }

  /// Пользователь отменил ожидающее действие или закрыл объяснение.
  Future<void> _onPendingActionCancelled(
    ChatPendingActionCancelled event,
    Emitter<ChatState> emit,
  ) async {
    final store = outbox;
    if (store == null) return;
    try {
      await store.dismiss(outboxProfile, event.actionId);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot dismiss chat outbox action', error, stack);
    }
    if (isClosed) return;
    emit(
      state.copyWith(
        pendingActions: _outboxActions(state.chatId),
        queue: _visibleQueueItems(),
      ),
    );
  }
}

final class _ConflictChanged extends ChatEvent {
  const _ConflictChanged(this.conflict);

  final DraftConflict conflict;
}

/// Черновик ответа на карточку изменился на другом экране.
final class _InteractionDraftChanged extends ChatEvent {
  const _InteractionDraftChanged(this.change);

  final InteractionDraftChange change;
}

/// Сервер принял запись черновика ответа.
final class _InteractionDraftSaved extends ChatEvent {
  const _InteractionDraftSaved(this.pending, this.draft);

  final _PendingInteractionDraft pending;
  final InteractionDraft draft;

  String get chatId => pending.chatId;
  String get cardId => pending.cardId;

  @override
  List<Object?> get props => [pending, draft];
}

/// Ревизия черновика устарела: нужен выбор пользователя.
final class _InteractionDraftConflictFound extends ChatEvent {
  const _InteractionDraftConflictFound(this.pending, this.remote);

  final _PendingInteractionDraft pending;
  final InteractionDraft remote;

  @override
  List<Object?> get props => [pending, remote];
}

/// Снимок ещё не сохранённого черновика карточки.
///
/// Хранит chatId и ревизию на момент правки: пока идёт запись, чат мог
/// смениться, а сервер — принять чужую версию.
final class _PendingInteractionDraft {
  const _PendingInteractionDraft({
    required this.kind,
    required this.cardId,
    required this.chatId,
    required this.text,
    required this.revision,
  });

  final InteractionDraftKind kind;
  final String cardId;
  final String chatId;
  final String text;
  final int revision;

  _PendingInteractionDraft withRevision(int revision) =>
      _PendingInteractionDraft(
        kind: kind,
        cardId: cardId,
        chatId: chatId,
        text: text,
        revision: revision,
      );
}

final class _Reconnect extends ChatEvent {
  const _Reconnect();
}

/// Локальная очередь действий изменилась: пришло подтверждение, отмена или
/// новая попытка.
final class _OutboxChanged extends ChatEvent {
  const _OutboxChanged();
}

final class _SessionsChanged extends ChatEvent {
  const _SessionsChanged(this.sessions);

  final List<ClientSessionView> sessions;
}

/// Пришло событие handoff: смена владельца меняет режим чата.
final class _HandoffChanged extends ChatEvent {
  const _HandoffChanged(this.event);

  final ClientHandoffEvent event;
}

/// Перечитанный владелец чата после открытия или переподключения.
final class _HandoffOwnerChanged extends ChatEvent {
  const _HandoffOwnerChanged(this.owner);

  final ClientHandoffOwnerView? owner;
}
