part of 'chat_bloc.dart';

// ---- events -----------------------------------------------------------------

sealed class ChatEvent extends Equatable {
  const ChatEvent();

  @override
  List<Object?> get props => [];
}

/// Открытие чата: существующего или нового. Такие события идут по очереди (см. [ChatBloc]).
sealed class ChatOpenEvent extends ChatEvent {
  const ChatOpenEvent();
}

final class ChatOpened extends ChatOpenEvent {
  const ChatOpened(this.chatId, {this.seedChat, this.seedHosts = const []});

  final String chatId;

  /// Чат из уже загруженного списка (см. [ChatBloc]): показывается сразу, до чтения данных.
  final Chat? seedChat;
  final List<Host> seedHosts;

  @override
  List<Object?> get props => [chatId];
}

/// Текст в поле ввода изменился (набор, вставка, очистка). Состояние не меняется, чтобы каждый символ
/// не перерисовывал экран: блок только запоминает черновик.
final class ChatDraftEdited extends ChatEvent {
  const ChatDraftEdited(
    this.text, {
    this.mentions = const [],
    this.selectionOffset,
    this.selectionEnd,
  });

  final String text;
  final List<MentionRef> mentions;

  /// Каретка в code units. Нужна присутствию: другим окнам важно, где
  /// пользователь печатает, а не только итоговый текст.
  final int? selectionOffset;
  final int? selectionEnd;

  @override
  List<Object?> get props => [text, mentions, selectionOffset, selectionEnd];
}

/// К черновику добавлены вложения (файлы уже прочитаны). Сверх лимита сообщения отбрасываются.
final class ChatAttachmentsAdded extends ChatEvent {
  const ChatAttachmentsAdded(this.items);

  final List<AttachmentRef> items;

  @override
  List<Object?> get props => [items];
}

final class ChatAttachmentRemoved extends ChatEvent {
  const ChatAttachmentRemoved(this.index);

  final int index;

  @override
  List<Object?> get props => [index];
}

final class ChatSubmitted extends ChatEvent {
  const ChatSubmitted(
    this.text, {
    required this.clientMessageId,
    this.attachments = const [],
    this.mentions = const [],
    this.kind = QueuedPromptKind.steer,
  });

  final String text;
  final List<AttachmentRef> attachments;
  final List<MentionRef> mentions;

  /// Вмешаться в текущий ход ([QueuedPromptKind.steer]) или открыть следующий
  /// ([QueuedPromptKind.queue]). Пока агент свободен, значение не влияет:
  /// сообщение сразу становится ходом.
  final QueuedPromptKind kind;

  /// Устойчивый идентификатор отправки. Создаётся вместе с событием, поэтому
  /// повторная доставка того же события не создаёт второе сообщение.
  final String clientMessageId;
}

/// Отменить ожидающее действие устройства или убрать объяснение отмены.
final class ChatPendingActionCancelled extends ChatEvent {
  const ChatPendingActionCancelled(this.actionId);

  final String actionId;

  @override
  List<Object?> get props => [actionId];
}

final class ChatStopped extends ChatEvent {
  const ChatStopped();
}

/// Попросить остановить ход на границе шага, сохранив выполненное.
final class ChatPauseRequested extends ChatEvent {
  const ChatPauseRequested();
}

/// Убрать подпись действия, закрывшего карточку на другом устройстве.
final class ChatActionNoticeDismissed extends ChatEvent {
  const ChatActionNoticeDismissed(this.noticeId);

  final String noticeId;

  @override
  List<Object?> get props => [noticeId];
}

/// Оставить локальный вариант черновика при конфликте.
final class ChatDraftConflictKeepLocal extends ChatEvent {
  const ChatDraftConflictKeepLocal();
}

/// Принять серверный вариант черновика при конфликте.
final class ChatDraftConflictAcceptRemote extends ChatEvent {
  const ChatDraftConflictAcceptRemote();
}

final class ChatContinued extends ChatEvent {
  const ChatContinued();
}

/// Отказаться от сохранённого хода после падения демона.
///
/// Незавершённые вызовы закрываются как невыполненные, а следующий ход
/// начинается с новой истории.
final class ChatRecoveryDismissed extends ChatEvent {
  const ChatRecoveryDismissed();
}

final class ChatRegenerateRequested extends ChatEvent {
  const ChatRegenerateRequested();
}

final class ChatForkRequested extends ChatEvent {
  const ChatForkRequested(
    this.messageId, {
    this.title,
    this.copyPendingTasks = false,
  });

  final String messageId;
  final String? title;

  /// Выбор пользователя, сделанный до отправки события: задачи выше линии
  /// форка переносятся только по нему.
  final bool copyPendingTasks;

  @override
  List<Object?> get props => [messageId, title, copyPendingTasks];
}

final class ChatSideChatRequested extends ChatEvent {
  const ChatSideChatRequested(this.messageId, {this.title});

  /// Сообщение, от которого начинается боковая ветка.
  final String messageId;

  /// Заголовок ветки. Null — сервер повторит заголовок исходного чата.
  final String? title;

  @override
  List<Object?> get props => [messageId, title];
}

final class ChatApprovalAnswered extends ChatEvent {
  const ChatApprovalAnswered(this.requestId, this.decision);

  final String requestId;
  final ApprovalDecision decision;

  @override
  List<Object?> get props => [requestId, decision.action, decision.reason];
}

final class ChatQuestionAnswered extends ChatEvent {
  const ChatQuestionAnswered(this.questionId, this.text);

  final String questionId;
  final String text;

  @override
  List<Object?> get props => [questionId, text];
}

/// Черновик ответа на карточку изменился в поле на этом экране.
///
/// Событие приходит на каждый символ. Блок обновляет карточку сразу, чтобы
/// текст пережил перестройку дока, а на сервер отправляет его с задержкой.
final class ChatInteractionDraftEdited extends ChatEvent {
  const ChatInteractionDraftEdited(this.kind, this.cardId, this.text);

  final InteractionDraftKind kind;
  final String cardId;
  final String text;

  @override
  List<Object?> get props => [kind, cardId, text];
}

/// Оставить локальный вариант черновика ответа при конфликте.
final class ChatInteractionDraftKeepLocal extends ChatEvent {
  const ChatInteractionDraftKeepLocal(this.kind, this.cardId);

  final InteractionDraftKind kind;
  final String cardId;

  @override
  List<Object?> get props => [kind, cardId];
}

/// Принять серверный вариант черновика ответа при конфликте.
final class ChatInteractionDraftAcceptRemote extends ChatEvent {
  const ChatInteractionDraftAcceptRemote(this.kind, this.cardId);

  final InteractionDraftKind kind;
  final String cardId;

  @override
  List<Object?> get props => [kind, cardId];
}

final class ChatMessageEdited extends ChatEvent {
  const ChatMessageEdited(
    this.messageId,
    this.text, {
    this.attachments = const [],
    this.mentions = const [],
    this.onDone,
  });

  final String messageId;
  final String text;

  /// Вложения нового сообщения. Пустой список отправляет текст без вложений:
  /// композер правки сам решает, что оставить от исходного сообщения.
  final List<AttachmentRef> attachments;

  /// Упоминания нового текста. Пустой список — текст без упоминаний.
  final List<MentionRef> mentions;

  /// true — история переписана и ход запущен. false — отмена отката файлов или сообщение
  /// не найдено: поле правки нужно оставить. В [props] нет: это не данные события.
  final void Function(bool accepted)? onDone;

  @override
  List<Object?> get props => [messageId, text, attachments, mentions];
}

final class ChatDeletedAfter extends ChatEvent {
  const ChatDeletedAfter(this.messageId);

  final String messageId;

  @override
  List<Object?> get props => [messageId];
}

final class ChatModelChanged extends ChatEvent {
  const ChatModelChanged(this.model, {this.reasoning});

  final LlmModelInfo model;

  /// Новый уровень чата. Null — оставить прежний выбор.
  final ReasoningPreference? reasoning;

  @override
  List<Object?> get props => [model.id, reasoning];
}

/// Уровень рассуждений изменён без смены модели (подменю «+»).
final class ChatReasoningChanged extends ChatEvent {
  const ChatReasoningChanged(this.reasoning);

  final ReasoningPreference reasoning;

  @override
  List<Object?> get props => [reasoning];
}

final class ChatPolicyChanged extends ChatEvent {
  const ChatPolicyChanged(this.mode);

  final PolicyMode mode;

  @override
  List<Object?> get props => [mode];
}

final class ChatHostChanged extends ChatEvent {
  const ChatHostChanged(this.hostId);

  final String hostId;

  @override
  List<Object?> get props => [hostId];
}

/// Перенос уже завершён сервером: блок принимает новый чат и проект.
///
/// Событие отдельное от [ChatHostChanged]: тот меняет только хост и не трогает
/// рабочую папку, а здесь сервер уже скопировал файлы и записал новую пару
/// «хост + папка». Повторный relocate записал бы чужой путь поверх.
final class ChatHostHandoffApplied extends ChatEvent {
  const ChatHostHandoffApplied(this.result);

  final HostHandoffResult result;

  @override
  List<Object?> get props => [result.chat];
}

final class ChatWorkspaceChanged extends ChatEvent {
  const ChatWorkspaceChanged(this.workspace);

  final String? workspace;

  @override
  List<Object?> get props => [workspace];
}

final class ChatWorkspaceTrusted extends ChatEvent {
  const ChatWorkspaceTrusted();
}

final class ChatRunStopRequested extends ChatEvent {
  const ChatRunStopRequested(this.runId);

  final String runId;

  @override
  List<Object?> get props => [runId];
}

/// Взять управление терминалом запуска или запросить его у владельца.
final class ChatRunControlTakeRequested extends ChatEvent {
  const ChatRunControlTakeRequested(this.runId, {this.request = false});

  final String runId;

  /// true — ресурс занят, экран просит передачу, а не забирает lease.
  final bool request;

  @override
  List<Object?> get props => [runId, request];
}

/// Освободить управление терминалом или передать его ожидающему экрану.
final class ChatRunControlReleaseRequested extends ChatEvent {
  const ChatRunControlReleaseRequested(
    this.runId, {
    this.handoffToRequester = false,
  });

  final String runId;
  final bool handoffToRequester;

  @override
  List<Object?> get props => [runId, handoffToRequester];
}

final class ChatEditFileChangesAnswered extends ChatEvent {
  const ChatEditFileChangesAnswered(this.requestId, this.choice);

  final String requestId;
  final EditFileChangesChoice choice;

  @override
  List<Object?> get props => [requestId, choice];
}

/// Элемент очереди: отправить сейчас (прерывает текущий шаг модели).
final class ChatQueueSendNow extends ChatEvent {
  const ChatQueueSendNow(this.id);

  /// Устойчивый id элемента, а не позиция: очередь могла измениться в другом окне.
  final String id;

  @override
  List<Object?> get props => [id];
}

/// Элемент очереди: удалить.
final class ChatQueueRemoved extends ChatEvent {
  const ChatQueueRemoved(this.id);

  final String id;

  @override
  List<Object?> get props => [id];
}

/// Элемент очереди: вернуть текст в поле ввода для правки.
final class ChatQueueEdited extends ChatEvent {
  const ChatQueueEdited(this.id);

  final String id;

  @override
  List<Object?> get props => [id];
}

/// Новый чат: стартовый экран без записи в БД. Чат создаётся при первой отправке. Черновик текущего
/// чата переносится в новый, а исходный очищается.
final class ChatDraftOpened extends ChatOpenEvent {
  const ChatDraftOpened();
}

/// Закрепить или открепить модель в быстром списке.
final class ChatModelPinToggled extends ChatEvent {
  const ChatModelPinToggled(this.modelId);

  final String modelId;

  @override
  List<Object?> get props => [modelId];
}

/// Дневной лимит трат чата изменён из диалога контекста.
final class ChatDailyBudgetChanged extends ChatEvent {
  const ChatDailyBudgetChanged(this.budgetUsd);

  /// Null — снять лимит.
  final double? budgetUsd;

  @override
  List<Object?> get props => [budgetUsd];
}

/// Ручное сжатие истории (кнопка в контексте).
final class ChatCompactRequested extends ChatEvent {
  const ChatCompactRequested();

  @override
  List<Object?> get props => [];
}

/// Лента дошла до конца: отметить прочитанным до [seq] включительно.
///
/// Событие приходит из [ChatTimeline] только когда пользователь реально у
/// нижней границы; открытие на первом непрочитанном его не отправляет.
final class ChatReadRequested extends ChatEvent {
  const ChatReadRequested(this.seq);

  final int seq;

  @override
  List<Object?> get props => [seq];
}

/// Внутренние события: поток из сессии, брокера и шины вывода.
final class _SessionEvent extends ChatEvent {
  const _SessionEvent(this.event);

  final AgentEvent event;
}

final class _LiveChunk extends ChatEvent {
  const _LiveChunk(this.runId, this.text);

  final String runId;
  final String text;

  @override
  List<Object?> get props => [runId, text];
}

final class _LiveFlush extends ChatEvent {
  const _LiveFlush();
}

final class _Refresh extends ChatEvent {
  const _Refresh();
}

/// Карточка закрыта на одном из экранов; [origin] говорит, на каком.
final class _ResolutionReceived extends ChatEvent {
  const _ResolutionReceived(this.resolution);

  final InteractionResolution resolution;
}

/// Срок показа подписи действия истёк.
final class _ActionNoticeExpired extends ChatEvent {
  const _ActionNoticeExpired(this.noticeId);

  final String noticeId;

  @override
  List<Object?> get props => [noticeId];
}

/// Каталог моделей изменился (загружен, обновлён в фоне или запомнены детали моделей).
final class _CatalogChanged extends ChatEvent {
  const _CatalogChanged(this.catalog);

  final ModelCatalogState catalog;
}

/// Настройки журнала шагов изменились в Settings: перечитать их, даже если чат уже открыт.
final class _StepsChanged extends ChatEvent {
  const _StepsChanged();
}

/// Закреплённые модели изменились в Settings или в композере другого чата: список выбора обновляется сразу.
final class _PinnedChanged extends ChatEvent {
  const _PinnedChanged();
}

/// Модель по умолчанию изменилась: новый чат без своей модели сразу показывает её.
final class _DefaultModelChanged extends ChatEvent {
  const _DefaultModelChanged();
}

/// Настройка автоматического выбора модели включена или выключена.
final class _AutoModelChanged extends ChatEvent {
  const _AutoModelChanged();
}

/// Список хостов изменился (добавлен, отредактирован, удалён): меню хостов в композере обновляется сразу.
final class _HostsChanged extends ChatEvent {
  const _HostsChanged(this.hosts);

  final List<Host> hosts;

  @override
  List<Object?> get props => [hosts];
}

/// Список боковых веток открытого чата изменился.
final class _SideChatsChanged extends ChatEvent {
  const _SideChatsChanged(this.chatId, this.chats);

  final String chatId;
  final List<Chat> chats;

  @override
  List<Object?> get props => [chatId, chats];
}
