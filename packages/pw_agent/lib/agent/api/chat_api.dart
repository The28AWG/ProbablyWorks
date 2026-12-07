import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/exec/active_exec_registry.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/turn/turn_checkpoint.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/domain/chat_usage.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';

/// Состояние текущего шага, которое нужно клиенту, подключившемуся
/// посреди ответа. Текст и рассуждения ещё не записаны в БД.
final class TurnSnapshot {
  const TurnSnapshot({
    this.text = '',
    this.reasoning = '',
    this.isRunning = false,
    this.paused = false,
    this.pauseRequested = false,
    this.recovery,
  });

  final String text;
  final String reasoning;
  final bool isRunning;

  /// Ход остановлен паузой и продолжается без нового сообщения.
  final bool paused;

  /// Пауза запрошена и ждёт границы шага.
  final bool pauseRequested;

  /// Сохранённый ход, который можно продолжить. Null — незавершённого хода
  /// нет. После падения демона ход не запускается сам: экран показывает это
  /// предложение до явного действия пользователя.
  final TurnRecovery? recovery;

  bool get isEmpty => text.isEmpty && reasoning.isEmpty;
}

/// API, который нужен экрану одного чата.
///
/// Это не HTTP-контракт: локальный адаптер реализует его поверх `AgentHub`,
/// а удалённый сможет реализовать через те же endpoint'ы. `ChatBloc` больше
/// не импортирует `AgentHub`/`ChatSession` напрямую.
abstract interface class ChatApi {
  ChatStore get chatStore;
  SettingsStore get settings;
  ProjectStore get projectStore;
  ProjectsStore get projects;
  ModelStore get models;
  HostStore get hostStore;
  ExecStore get registry;
  InteractionsStore get broker;

  ChatSessionApi session(String chatId);
  Future<AppLimits> limits();
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  });

  /// Сколько отложенных задач чата ещё не сработало. Перед форком из ответа
  /// клиент спрашивает, что с ними делать, поэтому счётчик нужен и здесь.
  ///
  /// [untilMessageId] ограничивает счёт задачами выше линии форка.
  Future<int> pendingScheduledTasks(String chatId, {String? untilMessageId});
  Chat draftChat({required String hostId, Host? host});
}

/// Поток «SSE-соединение оборвалось или восстановилось, либо экземпляр сервера
/// сменился».
///
/// [ChatBloc] по нему перечитывает открытый чат, карточки и черновик. Обрыв
/// тоже важен: часть событий могла не дойти до клиента.
abstract interface class ChatReconnectApi implements ChatApi {
  Stream<void> get reconnects;

  /// Поток продолжился с пропущенных событий без полной сверки.
  ///
  /// В отличие от [reconnects], уже загруженные данные перечитывать не нужно:
  /// пропущенное придёт событиями журнала. Сигнал нужен тому, кто не успел
  /// загрузить состояние до обрыва и не получит его из повтора.
  Stream<void> get resumes;
}

abstract interface class ChatStore implements DraftPersistence {
  @override
  Future<Chat?> chat(String id);
  Future<List<ChatMessage>> messages(String id);
  Future<List<ToolRun>> toolRunsForChat(String id);

  /// Сохраняет новый чат с id, который уже сгенерировал клиент.
  ///
  /// Локальный backend делает upsert, удалённый — создаёт запись. Обычный
  /// [saveChat] меняет существующий чат и не должен создавать новый.
  Future<void> createChat(Chat chat);

  Future<void> saveChat(Chat chat);

  /// Точечно меняет метаданные чата. Реализации обязаны не переписывать
  /// поля, которых нет в аргументах, и проверять [expectedRevision].
  Future<Chat> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
    int? expectedRevision,
  });

  /// Сдвигает общий курсор прочтения до [seq] включительно.
  ///
  /// Курсор двигается только вперёд и ограничивается последним сообщением
  /// сервера: устаревший клиент не может прочитать то, чего ещё не видел.
  /// Возвращает чат с новыми `lastReadSeq` и `unreadCount`.
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  });

  /// Изменения черновиков, сделанные другим клиентом.
  Stream<String> watchDraftChanges();
}

/// Быстрое чтение записи чата для синхронизации черновика.
///
/// Полный [ChatStore.chat] в удалённом клиенте дополнительно загружает
/// каталог, usage и проект. Для события черновика это лишние запросы, поэтому
/// удалённый store отдаёт лёгкий вариант.
abstract interface class DraftRefreshSource implements ChatStore {
  Future<Chat?> chatForDraft(String id);
}

/// Боковые ветки от сообщений.
///
/// Отдельный необязательный контракт: не каждый бэкенд (и не каждый старый
/// клиент) умеет ветки. Экран проверяет поддержку и просто не показывает
/// действие, если адаптер его не реализует.
abstract interface class SideChatsApi {
  /// Умеет ли подключённый сервер боковые ветки.
  ///
  /// false — старый демон без маршрутов `/side-chats`: экран не показывает
  /// действие, а не ловит 404 после нажатия. Встроенный агент отвечает true.
  bool get supportsSideChats;

  /// Создаёт боковую ветку от сообщения [messageId] чата [chatId].
  ///
  /// Null — исходный чат или сообщение не найдены либо от этого сообщения
  /// нельзя начать ветку: копия не должна заканчиваться незакрытым шагом
  /// инструмента. Ветка копирует историю до сообщения включительно и не
  /// меняет исходный чат.
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  });

  /// Уже открытые ветки чата. Свежие сверху, в основной список не попадают.
  Future<List<Chat>> sideChats(String chatId);
}

abstract interface class SettingsStore {
  Stream<String?> watch(String key);
  Future<String?> read(String key);
  Future<ReasoningPreference> readReasoning(String key);
  Future<List<String>> readPinnedModels();
  Future<void> savePinnedModels(List<String> ids);
  Future<StepsDisplay> readStepsDisplay();
  Future<ChatDailyUsage> readDailyUsage(String chatId);
  Future<double?> readDailyBudget(String chatId);
  Future<void> saveDailyBudget(String chatId, double? value);
  Future<ChatCompactionInfo?> readCompactionInfo(String chatId);
  Future<void> setTrusted(
    String hostId,
    String workspace, {
    required bool trusted,
  });
  AppLimits cachedLimits();
  List<String> cachedPinnedModels();
  StepsDisplay cachedStepsDisplay();
  ReasoningPreference cachedReasoning(String key);
  String? cached(String key);
}

abstract interface class ProjectStore {
  Future<Project?> forChat(String chatId);
  Future<Project?> byId(String id);
}

abstract interface class ProjectsStore {
  Future<Chat> attach(Chat chat);
  String? configuredWorkspace(Host host);
  Future<Chat> relocate(
    Chat chat, {
    String? hostId,
    String? workspace,
    bool workspaceSpecified = false,
  });
  Future<void> trustWorkspace(String projectId);

  /// Существующий проект для пары «хост + папка», без создания.
  /// Нужен новому чату: у него ещё нет projectId, но папка может уже
  /// принадлежать проекту.
  Future<Project?> find({required String hostId, required String workspace});

  /// Поиск файлов и каталогов проекта для упоминаний. Глубину, лимиты и
  /// таймауты выбирает агент, а не клиент.
  Future<List<WorkspaceEntry>> searchMentions(String projectId, String query);
}

abstract interface class ModelStore
    implements ModelCatalogSource, ModelRuntimeSource {
  Future<void> remember(List<String> ids);
}

abstract interface class HostStore {
  Future<List<Host>> all();
  Stream<List<Host>> watchAll();
}

abstract interface class ExecStore {
  ActiveExec? find(String runId);
  Future<void> stop(ActiveExec exec, {required bool force});

  /// Поддерживает ли сервер lease терминала.
  ///
  /// Локальный встроенный агент — одно окно, ему lease не нужен. Удалённый
  /// сервер объявляет поддержку в рукопожатии; старый сервер её не присылает,
  /// и терминал остаётся недоступен, как раньше.
  bool get supportsRunControl;

  /// Живой терминал запуска для этого экрана.
  ///
  /// Локальный адаптер отдаёт тот же объект PTY; удалённый — ленивую обёртку
  /// над HTTP-потоком. [control] передаёт текущее поколение lease, чтобы ввод
  /// не отправлялся с устаревшим `expectedGeneration`.
  HostTerminal? terminal(
    String chatId,
    String runId, {
    RunControlState? control,
  });

  /// Забирает управление ресурсом или просит его у текущего владельца.
  Future<RunControlState> claimControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool request = false,
  });

  /// Освобождает управление или снимает собственный запрос.
  Future<RunControlState> releaseControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool handoffToRequester = false,
  });
}

abstract interface class InteractionsStore {
  Stream<ApprovalRequest> get approvalRequests;
  Stream<UserQuestion> get questions;
  Stream<EditFileChangesRequest> get editFileChangesRequests;
  Stream<InteractionResolution> get resolutions;

  /// Черновики ответов на карточки: текст изменился на другом устройстве.
  Stream<InteractionDraftChange> get interactionDrafts;

  List<ApprovalRequest> pendingApprovals(String chatId);
  List<UserQuestion> pendingQuestions(String chatId);
  List<EditFileChangesRequest> pendingEditFileChanges(String chatId);

  /// Перечитывает карточки чата с сервера.
  ///
  /// Нужно после конфликта черновика: снимок по SSE мог ещё не дойти, а
  /// пользователю надо показать актуальную версию. Локальный backend уже
  /// держит истину в памяти и ничего не делает.
  Future<void> refresh(String chatId);

  /// Сохраняет черновик ответа на вопрос.
  ///
  /// Возвращает новую версию либо бросает `AgentApiException` с кодом
  /// `draft_conflict` при устаревшей ревизии и `question_not_found`, если
  /// карточку уже закрыли. Ошибки не глотаются: экран должен показать
  /// конфликт, а не делать вид, что текст сохранён.
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  });

  /// Сохраняет черновик причины отказа. Правила те же, что у вопроса.
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  });

  /// Записывает решение по карточке.
  ///
  /// Возвращает будущее ответа агента: удалённый клиент отправляет запрос по
  /// сети, и ошибку (например, `403` на опасное действие с недоверенного
  /// устройства) нужно дождаться, чтобы показать пользователю, а не потерять
  /// в необработанном future.
  Future<void> resolveApproval(String requestId, ApprovalDecision decision);
  void answer(String questionId, String? text);
  void resolveEditFileChanges(String requestId, EditFileChangesChoice choice);
}

abstract interface class ChatSessionApi {
  bool get isRunning;
  List<QueuedPrompt> get queue;
  int get queueRevision;

  /// Текущий живой шаг. Пустой снимок, когда шаг не идёт.
  TurnSnapshot get turnSnapshot;

  /// События чата.
  ///
  /// Поток широковещательный: несколько слушателей получают одни и те же
  /// события, а подписка на сервере живёт, пока слушает хотя бы один из них.
  Stream<AgentEvent> get events;

  /// Отправляет пользовательский ввод.
  ///
  /// [clientMessageId] — устойчивый идентификатор действия. Повтор с тем же
  /// значением после сетевого таймаута не создаёт второе сообщение и не
  /// запускает второй ход.
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  });
  Future<void> stop({String? reason});

  /// Просит остановить ход на границе шага, сохранив выполненное.
  ///
  /// Продолжение — [continueAfterStepLimit] без нового сообщения. Если ход не
  /// идёт, запрос ничего не делает. [origin] — устройство, с которого нажали
  /// паузу; удалённый сервер подписывает действие сам.
  Future<void> pause({ActionOrigin? origin});

  Future<void> continueAfterStepLimit();

  /// Отказывается от сохранённого хода после падения демона.
  ///
  /// Незавершённые вызовы закрываются как невыполненные, чекпоинт и журнал
  /// намерений удаляются, проблема снимается из входящих. Следующий ход
  /// начинается с новой истории, а не продолжает оборванный шаг.
  Future<void> dismissRecovery();

  Future<bool> regenerateLast();

  /// Отправить элемент очереди сейчас. false — действие не применено:
  /// элемента уже нет или сервер не принял устаревший снимок. Клиент
  /// перечитывает очередь и показывает актуальное состояние.
  Future<bool> promoteQueued(String itemId, {required int expectedRevision});

  /// Вынуть элемент очереди по id. null — элемента уже нет или снимок
  /// устарел: клиент перечитывает очередь и показывает актуальное состояние.
  ///
  /// [undoable] false нужен редактированию: элемент уже возвращается в поле
  /// ввода, и второе «Отменить» вернуло бы его ещё раз. [origin] заполняет
  /// сервер; встроенный агент может передать подпись явно.
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  });
  Future<bool> editUserMessage(
    String messageId,
    String newText, {
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
  });
  Future<void> deleteAfter(String messageId);
  Future<void> restoreUnanswered();
  Future<void> compactNow({bool force = false});
}
