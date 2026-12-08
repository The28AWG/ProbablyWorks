part of 'chat_bloc.dart';

// ---- state ------------------------------------------------------------------

/// Что именно сделали на другом экране.
///
/// Карточка закрывается сразу, поэтому подпись показывается отдельным
/// уведомлением в доке: пользователь видит, почему ожидавшее решение исчезло.
enum ChatActionNoticeKind {
  /// Подтверждение разрешено.
  approvalAllowed,

  /// Подтверждение отклонено.
  approvalDenied,

  /// Решение по подтверждению принято, но старый сервер не сказал какое.
  approvalDecided,

  /// Вопрос агента получил ответ.
  questionAnswered,

  /// Выбор по откату файлов сделан.
  filesChosen,

  /// Ход остановлен.
  turnStopped,
}

/// Краткая подпись действия, совершённого на другом устройстве.
final class ChatActionNotice extends Equatable {
  const ChatActionNotice({
    required this.id,
    required this.kind,
    required this.origin,
  });

  /// Устойчивый ключ для удаления по кнопке и замены повтора.
  final String id;

  final ChatActionNoticeKind kind;

  /// Кто и с какого устройства. Время берётся из [ActionOrigin.at].
  final ActionOrigin origin;

  @override
  List<Object?> get props => [id, kind, origin];
}

class ChatState extends Equatable {
  const ChatState({
    this.chatId,
    this.chat,
    this.unreadFromSeq,
    this.restoreAnchorSeq,
    this.restoreAnchorRevision = 0,
    this.project,
    this.messages = const [],
    this.runs = const [],
    this.sideChats = const [],
    this.queue = const [],
    this.pendingActions = const [],
    this.approvals = const [],
    this.questions = const [],
    this.editFileChanges = const [],
    this.actionNotices = const [],
    this.draftConflict,
    this.interactionDraftConflicts = const {},
    this.clientSessions = const [],
    this.otherSessions = const [],
    this.hosts = const [],
    this.catalog = const ModelCatalogState(),
    this.pinnedModels = const [],
    this.stepsDisplay = StepsDisplay.defaults,
    this.defaultModelId,
    this.autoModelEnabled = false,
    this.defaultReasoning = ReasoningPreference.auto,
    this.limits = AppLimits.defaults,
    this.isRunning = false,
    this.stepLimitReached = false,
    this.budgetReached = false,
    this.stalledReached = false,
    this.paused = false,
    this.pauseRequested = false,
    this.recovery,
    this.failure,
    this.failureModelMissing = false,
    this.failureNewChatOffline = false,
    this.promptTokens,
    this.promptTokensEstimated = false,
    this.contextWindowKnown = true,
    this.contextLimit,
    this.contextBreakdown,
    this.dailyCostUsd = 0,
    this.dailyBudgetUsd,
    this.compactionInfo,
    this.trustNeeded = false,
    this.loading = false,
    this.attachments = const [],
    this.mentions = const [],
    this.draft = '',
    this.draftId = 0,
    this.draftRemoteId = 0,
    this.draftCursors = const [],
    this.messageEditsId = 0,
    this.unsaved = false,
    this.chatDeleted = false,
    this.handedOffTo,
    this.handedOffHandoffId,
    this.capabilities = DeviceCapabilities.legacy,
  });

  final String? chatId;
  final Chat? chat;

  /// Курсор, с которого при открытии чата начинаются новые сообщения.
  ///
  /// Это снимок `lastReadSeq` на момент открытия: соседнее устройство может
  /// прочитать чат раньше, но разделитель и позиция ленты этого окна не
  /// должны прыгать. Null — новых сообщений не было.
  final int? unreadFromSeq;

  /// Позиция ленты, которую это устройство запомнило для чата.
  ///
  /// `seq` сообщения, которое было верхним в окне, когда пользователь ушёл.
  /// Лента открывается на нём, только если новых сообщений нет: при
  /// непрочитанном важнее показать первое новое. Null — якоря нет или
  /// пользователь был у конца; тогда лента открывается внизу.
  final int? restoreAnchorSeq;

  /// Номер запроса перехода к [restoreAnchorSeq].
  ///
  /// Растёт, когда handoff просит уже открытую ленту перейти к переданному
  /// месту. Лента сравнивает номер с прежним состоянием и выполняет переход,
  /// даже если уже построена. Одинаковый `seq` после ручной прокрутки — новый
  /// запрос, поэтому одного [restoreAnchorSeq] для сравнения мало. Обычное
  /// открытие чата номер не меняет: начальную позицию лента берёт из
  /// [restoreAnchorSeq] при создании.
  final int restoreAnchorRevision;

  /// Первое непрочитанное сообщение ленты. По нему открывается чат и
  /// рисуется разделитель «Новые сообщения».
  String? get firstUnreadMessageId {
    final from = unreadFromSeq;
    if (from == null) return null;
    for (final message in messages) {
      if (message.seq > from && message.role != MessageRole.tool) {
        return message.id;
      }
    }
    return null;
  }

  /// Проект открытого чата. Null у нового чата до первой отправки.
  final Project? project;

  /// Чат ещё не записан в БД (новый чат до первой отправки). Его настройки живут в памяти.
  final bool unsaved;

  /// Чат удалён здесь или в другом окне. Экран закрывает маршрут и уходит на
  /// стартовый экран, а не ждёт данные, которых больше нет.
  final bool chatDeleted;

  /// Имя экрана, которому передано управление чатом в режиме `move`.
  ///
  /// Пока поле не null, чат открыт только для чтения: сервер отклонит
  /// изменения источника кодом `chat_handed_off`, а композер скрыт, чтобы
  /// пользователь не набирал текст, который некуда отправить.
  final String? handedOffTo;

  /// Id принятой передачи, по которому источник может вернуть управление.
  ///
  /// Null, если чат никому не передан, передача неизвестна (снимок старого
  /// сервера) или текущий экран не участник передачи: третий экран видит чат
  /// только для чтения и не может снять чужую передачу. Без него баннер
  /// «чат продолжен» не предлагает действие.
  final String? handedOffHandoffId;

  /// Чат передан другому экрану и здесь доступен только для чтения.
  bool get handedOff => handedOffTo != null;

  /// Текущее представление из снимка присутствия.
  ClientSessionView? get currentSession {
    for (final session in clientSessions) {
      if (session.current) return session;
    }
    return null;
  }

  /// Экран, за которым следит текущее представление.
  ///
  /// `null` — режим follow выключен или источник уже исчез из снимка. Пока
  /// [following] задан, чат остаётся только для чтения, даже если источник
  /// временно не попал в список.
  ClientSessionView? get followSource {
    final sourceId = currentSession?.followSession;
    if (sourceId == null) return null;
    for (final session in clientSessions) {
      if (session.id == sourceId) return session;
    }
    return null;
  }

  /// Чат открыт как второй экран в режиме слежения.
  bool get following => currentSession?.followSession != null;

  /// Чат нельзя менять с этого экрана: он передан или идёт слежение.
  bool get readOnly => handedOff || following;

  final List<ChatMessage> messages;
  final List<ToolRun> runs;

  /// Открытые боковые ветки этого чата.
  ///
  /// Список читается при открытии чата и обновляется при создании или удалении
  /// ветки. Кнопка в шапке показывается только по непустому списку: диалог
  /// «веток нет» больше не нужен как отдельное состояние.
  final List<Chat> sideChats;

  /// Очередь с устойчивыми id: действие относится к элементу, а не к позиции.
  final List<QueuedPrompt> queue;

  /// Действия этого устройства, которые ещё не дошли до агента.
  ///
  /// Здесь и ожидающие отправки, и отменённые записи: вторая нужна, чтобы
  /// объяснить, почему сообщение или подтверждение не применилось. Список
  /// общий для всех окон устройства и переживает перезапуск.
  final List<PendingAction> pendingActions;

  final List<ApprovalRequest> approvals;
  final List<UserQuestion> questions;
  final List<EditFileChangesRequest> editFileChanges;

  /// Недавние действия других устройств, которые уже закрыли карточку.
  ///
  /// Список не переживает перезапуск и очищается по таймеру: это объяснение
  /// «почему здесь уже закрыто», а не журнал аудита.
  final List<ChatActionNotice> actionNotices;

  /// Возможности текущего устройства.
  ///
  /// Док скрывает diff и действия, которых нет на экране. Это не проверка
  /// прав: сервер отдельно отклоняет approve с устройства без
  /// `approvalActions`.
  final DeviceCapabilities capabilities;

  /// Конфликт черновика или правок, который ждёт решения пользователя.
  final DraftConflict? draftConflict;

  /// Конфликты черновиков ответов на карточки, по id карточки.
  ///
  /// Композер и ответ на вопрос — разные черновики: конфликт одного не должен
  /// блокировать другой, а пользователь решает их независимо.
  final Map<String, InteractionDraftConflict> interactionDraftConflicts;

  /// Все клиентские сессии, включая текущую.
  ///
  /// Нужны диалогу присутствия: в шапке он должен показывать тот же полный
  /// список, что и в боковой панели, иначе один экран выглядит как «пропавший».
  final List<ClientSessionView> clientSessions;

  /// Другие клиенты, у которых открыт этот же чат.
  final List<ClientSessionView> otherSessions;
  final List<Host> hosts;

  /// Каталог моделей: список, статус загрузки и сохранённые детали выбранных моделей.
  final ModelCatalogState catalog;

  /// Закреплённые id моделей из Settings (показываются первыми в picker).
  final List<String> pinnedModels;

  /// Поведение журнала шагов из Settings: группировка, видимость мыслей и вызовов.
  final StepsDisplay stepsDisplay;

  /// Модель по умолчанию из Settings. Новый чат её не копирует: агент берёт её, пока у чата нет своей.
  final String? defaultModelId;

  /// Автоматический выбор модели включён в настройках.
  ///
  /// Сам по себе сохранённый `auto` в чате ещё не значит, что режим активен:
  /// после выключения настройки такой чат ведёт себя как чат с моделью по
  /// умолчанию, пока автоматику не включат снова.
  final bool autoModelEnabled;

  /// Уровень рассуждений по умолчанию. Чат с `inherit` следует ему.
  final ReasoningPreference defaultReasoning;
  final AppLimits limits;

  /// В чате выбрана автоматическая модель и режим включён.
  ///
  /// В отличие от пустой модели, это явный выбор пользователя: агент сам
  /// выбирает дешёвую или сильную модель по сложности задачи. Выключенная
  /// настройка важнее сохранённого `auto`: без неё чат использует модель по
  /// умолчанию, как обычный чат без своей модели.
  bool get isAutoModel => autoModelEnabled && isAutoModelId(chat?.model);

  /// Модель, которую агент реально использует в этом чате: своя или по умолчанию. Null, если ничего не выбрано.
  ///
  /// Для «Auto» возвращается модель по умолчанию: она остаётся запасной и
  /// удобна для окна контекста, пока автоматика не выбрала конкретную модель.
  String? get effectiveModelId {
    final own = chat?.model;
    if (own != null && own.isNotEmpty && !isAutoModelId(own)) return own;
    if (defaultModelId != null && defaultModelId!.isNotEmpty) {
      return defaultModelId;
    }
    return null;
  }

  /// Выбор уровня чата: `inherit` означает «как в настройках».
  ReasoningPreference get chatReasoning =>
      chat?.reasoning ?? ReasoningPreference.inherit;

  /// Действующий выбор с учётом настроек.
  ReasoningPreference get effectiveReasoning =>
      chatReasoning == ReasoningPreference.inherit
      ? defaultReasoning
      : chatReasoning;

  /// Возможности рассуждений выбранной модели. Null — каталог модель не описал;
  /// для таких моделей UI показывает общий набор уровней.
  LlmReasoningCapability? get reasoningCapability {
    final id = effectiveModelId;
    if (id == null) return null;
    return catalog.modelOf(id)?.reasoning ?? catalog.saved[id]?.reasoning;
  }

  /// Уровень, который реально уйдёт в запрос. Null — поле не отправляется.
  ReasoningEffort? get effectiveReasoningEffort => resolveReasoning(
    capability: reasoningCapability,
    preference: effectiveReasoning,
  );

  /// Модели пока нет, но чат ещё грузится: модель по умолчанию из Settings не прочитана, и отсутствие
  /// выбора пока не доказано. Предупреждать об этом рано; после загрузки null означает реальную ошибку.
  bool get modelPending => loading && !isAutoModel && effectiveModelId == null;

  /// Статус модели чата по кешу каталога. Недоступная модель не блокирует отправку: `!` предупреждает.
  ///
  /// «Auto» не является моделью провайдера: её доступность решает автоматика,
  /// поэтому чип не показывает ложное предупреждение.
  ModelStatus get modelStatus =>
      isAutoModel ? ModelStatus.unknown : catalog.statusOf(effectiveModelId);

  bool get modelUnavailable => modelStatus == ModelStatus.unavailable;

  /// Модель в каталоге есть, но её провайдер не отвечает.
  bool get modelProviderUnavailable =>
      modelStatus == ModelStatus.providerUnavailable;

  /// Провайдер модели выключен в настройках.
  bool get modelProviderDisabled => modelStatus == ModelStatus.providerDisabled;

  /// Любая проблема с моделью или её провайдером: чип показывает `!`.
  bool get modelHasProblem =>
      modelUnavailable || modelProviderUnavailable || modelProviderDisabled;

  final bool isRunning;
  final bool stepLimitReached;

  /// Ход остановлен из-за бюджета (токены, стоимость или время).
  final bool budgetReached;

  /// Ход остановлен: агент повторял действия без нового результата.
  final bool stalledReached;

  /// Ход остановлен паузой и продолжается без нового сообщения.
  final bool paused;

  /// Пауза запрошена и ждёт ближайшей границы шага.
  final bool pauseRequested;

  /// Сохранённый ход, который можно продолжить после падения демона.
  ///
  /// Пока поле не null, док показывает предложение «продолжить» и объясняет,
  /// что уже выполненное сохранено, а опасные действия не повторятся сами.
  final TurnRecovery? recovery;

  bool get hasRecovery => recovery != null;

  final String? failure;

  /// Последняя ошибка — модель не найдена на сервере (см. [failureIsModelMissing]).
  final bool failureModelMissing;

  /// Новый чат не удалось создать: нет связи. Текст ещё в поле ввода, а
  /// объяснение должно быть локализовано, поэтому у него отдельный флаг, а не
  /// текст сервера в [failure].
  final bool failureNewChatOffline;

  /// Ошибка есть и она из-за модели: док показывает предупреждение о модели вместо сырого текста.
  bool get failureIsModelMissing => failure != null && failureModelMissing;

  /// Последний размер контекста: точное значение от провайдера или оценка.
  final int? promptTokens;

  /// [promptTokens] — оценка, а не точное значение провайдера. Показывается
  /// с «≈» в диалоге; после первого точного usage оценка не используется.
  final bool promptTokensEstimated;

  /// Размер окна модели известен. false — предел подставлен консервативно,
  /// и диалог контекста предупреждает, что он может быть неточным.
  final bool contextWindowKnown;
  final int? contextLimit;
  final ContextBreakdown? contextBreakdown;
  final double dailyCostUsd;
  final double? dailyBudgetUsd;

  /// Последнее сжатие истории: когда, почему и до какой границы.
  final ChatCompactionInfo? compactionInfo;
  final bool trustNeeded;

  /// Стоимость последнего запроса по ценам каталога. Null — цены модели
  /// ещё неизвестны или модель не выбрана.
  double? get lastRequestCostUsd {
    // Стоимость посчитана по ценам конкретной модели; у «Auto» модель хода
    // могла быть другой, поэтому оценка по модели по умолчанию была бы ложной.
    if (isAutoModel) return null;
    final modelId = effectiveModelId;
    final info = modelId == null ? null : catalog.modelOf(modelId);
    final promptPrice = double.tryParse(info?.promptPrice ?? '');
    final completionPrice = double.tryParse(info?.completionPrice ?? '');
    if (promptPrice == null || completionPrice == null) return null;
    final prompt = chat?.lastPromptTokens;
    final completion = chat?.lastCompletionTokens;
    if (prompt == null && completion == null) return null;
    return promptPrice * (prompt ?? 0) + completionPrice * (completion ?? 0);
  }

  final bool loading;

  /// Вложения черновика текущего чата (до отправки).
  final List<AttachmentRef> attachments;

  /// Упоминания файлов и каталогов в черновике. Диапазоны указывают на [draft].
  final List<MentionRef> mentions;

  /// Текст, который нужно положить в поле ввода: смена чата, правка элемента очереди, подсказка.
  /// [draftId] меняется на каждый такой запрос, поэтому поле переписывается только по нему.
  final String draft;
  final int draftId;

  /// Номер обновления текста с другого устройства.
  ///
  /// Отдельный от [draftId], потому что чужую вставку нельзя применять через
  /// `resetDraft`: он переставил бы каретку в конец. Поле сдвигает выделение
  /// относительно прежнего текста.
  final int draftRemoteId;

  /// Курсоры других окон в этом черновике.
  final List<DraftCursor> draftCursors;

  /// Счётчик обновлений неотправленных правок сообщений. Меняется без
  /// [draftId], чтобы удалённая правка перерисовала ленту, не сбрасывая
  /// курсор в поле ввода.
  ///
  /// Лента читает правки из [ChatDraftStore] напрямую, а не из этого поля:
  /// счётчик нужен только чтобы `ChatState` перестал быть равным самому себе
  /// и `BlocBuilder` перестроил экран. Если когда-нибудь появится `buildWhen`,
  /// его нужно научить учитывать это поле, иначе чужие правки перестанут
  /// появляться.
  final int messageEditsId;

  ChatState copyWith({
    String? chatId,
    Chat? chat,
    int? unreadFromSeq,
    bool clearUnreadFromSeq = false,
    int? restoreAnchorSeq,
    bool clearRestoreAnchorSeq = false,
    int? restoreAnchorRevision,
    Project? project,
    bool clearProject = false,
    List<ChatMessage>? messages,
    List<ToolRun>? runs,
    List<Chat>? sideChats,
    List<QueuedPrompt>? queue,
    List<PendingAction>? pendingActions,
    List<ApprovalRequest>? approvals,
    List<UserQuestion>? questions,
    List<EditFileChangesRequest>? editFileChanges,
    List<ChatActionNotice>? actionNotices,
    DraftConflict? draftConflict,
    bool clearDraftConflict = false,
    Map<String, InteractionDraftConflict>? interactionDraftConflicts,
    List<ClientSessionView>? clientSessions,
    List<ClientSessionView>? otherSessions,
    List<Host>? hosts,
    ModelCatalogState? catalog,
    List<String>? pinnedModels,
    StepsDisplay? stepsDisplay,
    String? defaultModelId,
    bool? autoModelEnabled,
    ReasoningPreference? defaultReasoning,
    AppLimits? limits,
    bool? isRunning,
    bool? stepLimitReached,
    bool? budgetReached,
    bool? stalledReached,
    bool? paused,
    bool? pauseRequested,
    TurnRecovery? recovery,
    bool clearRecovery = false,
    String? failure,
    bool? failureModelMissing,
    bool? failureNewChatOffline,
    bool clearFailure = false,
    int? promptTokens,
    bool? promptTokensEstimated,
    bool? contextWindowKnown,
    int? contextLimit,
    bool clearContextLimit = false,
    ContextBreakdown? contextBreakdown,
    double? dailyCostUsd,
    double? dailyBudgetUsd,
    bool clearDailyBudget = false,
    ChatCompactionInfo? compactionInfo,
    bool clearCompactionInfo = false,
    bool? trustNeeded,
    bool? loading,
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
    String? draft,
    int? draftId,
    int? draftRemoteId,
    List<DraftCursor>? draftCursors,
    int? messageEditsId,
    bool? unsaved,
    bool? chatDeleted,
    String? handedOffTo,
    String? handedOffHandoffId,
    bool clearHandedOffTo = false,
    bool clearHandedOffHandoffId = false,
    DeviceCapabilities? capabilities,
  }) => ChatState(
    chatId: chatId ?? this.chatId,
    chat: chat ?? this.chat,
    unreadFromSeq: clearUnreadFromSeq
        ? null
        : (unreadFromSeq ?? this.unreadFromSeq),
    restoreAnchorSeq: clearRestoreAnchorSeq
        ? null
        : (restoreAnchorSeq ?? this.restoreAnchorSeq),
    restoreAnchorRevision: restoreAnchorRevision ?? this.restoreAnchorRevision,
    project: clearProject ? null : (project ?? this.project),
    messages: messages ?? this.messages,
    runs: runs ?? this.runs,
    sideChats: sideChats ?? this.sideChats,
    queue: queue ?? this.queue,
    pendingActions: pendingActions ?? this.pendingActions,
    approvals: approvals ?? this.approvals,
    questions: questions ?? this.questions,
    editFileChanges: editFileChanges ?? this.editFileChanges,
    actionNotices: actionNotices ?? this.actionNotices,
    draftConflict: clearDraftConflict
        ? null
        : (draftConflict ?? this.draftConflict),
    interactionDraftConflicts:
        interactionDraftConflicts ?? this.interactionDraftConflicts,
    clientSessions: clientSessions ?? this.clientSessions,
    otherSessions: otherSessions ?? this.otherSessions,
    hosts: hosts ?? this.hosts,
    catalog: catalog ?? this.catalog,
    pinnedModels: pinnedModels ?? this.pinnedModels,
    stepsDisplay: stepsDisplay ?? this.stepsDisplay,
    defaultModelId: defaultModelId ?? this.defaultModelId,
    autoModelEnabled: autoModelEnabled ?? this.autoModelEnabled,
    defaultReasoning: defaultReasoning ?? this.defaultReasoning,
    limits: limits ?? this.limits,
    isRunning: isRunning ?? this.isRunning,
    stepLimitReached: stepLimitReached ?? this.stepLimitReached,
    budgetReached: budgetReached ?? this.budgetReached,
    stalledReached: stalledReached ?? this.stalledReached,
    paused: paused ?? this.paused,
    pauseRequested: pauseRequested ?? this.pauseRequested,
    recovery: clearRecovery ? null : (recovery ?? this.recovery),
    failure: clearFailure ? null : (failure ?? this.failure),
    failureModelMissing: failureModelMissing ?? this.failureModelMissing,
    failureNewChatOffline: failureNewChatOffline ?? this.failureNewChatOffline,
    promptTokens: promptTokens ?? this.promptTokens,
    promptTokensEstimated: promptTokensEstimated ?? this.promptTokensEstimated,
    contextWindowKnown: contextWindowKnown ?? this.contextWindowKnown,
    contextLimit: clearContextLimit
        ? null
        : (contextLimit ?? this.contextLimit),
    contextBreakdown: contextBreakdown ?? this.contextBreakdown,
    dailyCostUsd: dailyCostUsd ?? this.dailyCostUsd,
    dailyBudgetUsd: clearDailyBudget
        ? null
        : (dailyBudgetUsd ?? this.dailyBudgetUsd),
    compactionInfo: clearCompactionInfo
        ? null
        : (compactionInfo ?? this.compactionInfo),
    trustNeeded: trustNeeded ?? this.trustNeeded,
    loading: loading ?? this.loading,
    attachments: attachments ?? this.attachments,
    mentions: mentions ?? this.mentions,
    draft: draft ?? this.draft,
    draftId: draftId ?? this.draftId,
    draftRemoteId: draftRemoteId ?? this.draftRemoteId,
    draftCursors: draftCursors ?? this.draftCursors,
    messageEditsId: messageEditsId ?? this.messageEditsId,
    unsaved: unsaved ?? this.unsaved,
    chatDeleted: chatDeleted ?? this.chatDeleted,
    handedOffTo: clearHandedOffTo ? null : (handedOffTo ?? this.handedOffTo),
    // Id возврата снимается отдельно от самого баннера: после следующей
    // передачи экран остаётся наблюдателем, но снять чужую передачу уже не
    // может.
    handedOffHandoffId: clearHandedOffTo || clearHandedOffHandoffId
        ? null
        : (handedOffHandoffId ?? this.handedOffHandoffId),
    capabilities: capabilities ?? this.capabilities,
  );

  @override
  List<Object?> get props => [
    chatId,
    chat,
    unreadFromSeq,
    restoreAnchorSeq,
    restoreAnchorRevision,
    project,
    messages,
    runs,
    sideChats,
    // Элементы очереди неизменяемы и адресуются по id, а снимок из сети
    // приходит новыми объектами. Для сравнения состояний берём id в порядке
    // отправки, иначе одинаковые очереди считались бы разными и экран
    // перестраивался бы на каждый снимок.
    [for (final item in queue) item.id.isEmpty ? item.text : item.id],
    // Судьба действия меняется без смены id: ожидание, отмена и отклонение
    // должны перестроить карточку.
    [
      for (final action in pendingActions)
        [
          action.id,
          action.state.name,
          action.cancelReason?.name,
          action.attempts,
          action.failure,
        ].join(':'),
    ],

    approvals,
    questions,
    editFileChanges,
    capabilities,
    draftConflict,
    interactionDraftConflicts,
    clientSessions,
    otherSessions,
    hosts,
    catalog,
    pinnedModels,
    stepsDisplay,
    defaultModelId,
    autoModelEnabled,
    defaultReasoning,
    limits,
    isRunning,
    stepLimitReached,
    budgetReached,
    stalledReached,
    paused,
    pauseRequested,
    recovery?.signature,
    failure,
    failureModelMissing,
    failureNewChatOffline,
    promptTokens,
    promptTokensEstimated,
    contextWindowKnown,
    contextLimit,
    contextBreakdown,
    dailyCostUsd,
    dailyBudgetUsd,
    compactionInfo,
    trustNeeded,
    loading,
    attachments,
    mentions,
    draft,
    draftId,
    draftRemoteId,
    draftCursors,
    messageEditsId,
    unsaved,
    chatDeleted,
    handedOffTo,
    handedOffHandoffId,
  ];
}
