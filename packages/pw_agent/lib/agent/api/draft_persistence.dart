import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';

/// Сохранение черновика и неотправленных правок в конкретном backend'е.
///
/// Локальный профиль пишет в БД, удалённый — в HTTP API. Оба возвращают
/// новую версию черновика, чтобы клиент мог обнаружить конфликт.
abstract interface class DraftPersistence {
  Future<Chat?> chat(String id);

  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  });

  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  });
}

/// Снимок CRDT-состояния черновика на сервере.
final class DraftCrdtSnapshot {
  const DraftCrdtSnapshot({
    required this.revision,
    required this.draftRevision,
    required this.state,
    required this.draft,
  });

  /// Ревизия состояния. Растёт при слиянии новых символов или надгробий.
  final int revision;

  /// Ревизия материализованного черновика, прочитанная из той же строки, что
  /// и [state]. Нужна открытому экрану, чтобы следующее сохранение вложений
  /// ушло с актуальной `expectedRevision`, а не со значением из более раннего
  /// чтения чата.
  final int draftRevision;

  final DraftCrdtState state;

  /// Черновик из той же строки: текст совпадает с [state], а вложения и
  /// упоминания относятся к той же ревизии. Так ответ `GET /chats/{id}` не
  /// смешивает текст одного чтения с вложениями другого.
  final ChatDraft draft;
}

/// Результат слияния локального состояния с серверным.
///
/// [textChanged] говорит, изменился ли видимый текст, а [stateChanged] —
/// появились ли новые символы или надгробия без изменения текста. Второе
/// важно для ревизии: удаление и повторная вставка того же текста не должны
/// считаться «ничем».
final class DraftCrdtMergeResult {
  const DraftCrdtMergeResult({
    required this.revision,
    required this.draftRevision,
    required this.state,
    required this.text,
    required this.stateChanged,
    required this.textChanged,
    required this.accepted,
  });

  final int revision;
  final int draftRevision;
  final DraftCrdtState state;
  final String text;
  final bool stateChanged;
  final bool textChanged;

  /// Сервер учёл присланное состояние.
  ///
  /// `true` — состояние слито или принято как новая эпоха, поэтому в [state]
  /// уже есть присланные символы. Клиент не должен вставлять их повторно:
  /// переносить на [state] нужно только ввод, появившийся после отправки.
  ///
  /// `false` — состояние отклонено из-за устаревшей эпохи: в [state] его нет,
  /// и клиент переносит на серверный текст все несохранённые правки. Ответ
  /// несёт [DraftCrdtState.epoch] уже после возможного сжатия истории, а не
  /// эпоху, в которую сливали: одного сравнения эпох недостаточно, чтобы
  /// понять, что присланное уже учтено.
  final bool accepted;
}

/// Backend, который умеет хранить текст черновика как CRDT.
///
/// Расширяет [DraftPersistence], чтобы проверку `is` можно было писать по
/// любому из двух контрактов без `dynamic`. Сам CRDT остаётся необязательным:
/// старые фейки и серверы без CRDT не обязаны реализовывать этот интерфейс, и
/// тогда [ChatDraftStore] продолжает работать по ревизиям.
abstract interface class DraftCrdtPersistence implements DraftPersistence {
  /// Текущее состояние черновика. Для чата без CRDT оно строится из
  /// сохранённого текста с каноническими `base:N`.
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId);

  /// Сливает [state] с серверным состоянием и возвращает общий результат.
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  );
}

/// Живая синхронизация CRDT и курсоров через SSE.
///
/// Отдельно от [DraftCrdtPersistence]: потоки нужны клиенту с подпиской, а
/// локальному backend'у в одном процессе они не нужны.
///
/// Чтобы [ChatDraftStore] подписался на потоки, backend обязан реализовать и
/// [DraftCollaborationPersistence]: одного этого интерфейса для проверки `is`
/// недостаточно, потому что он не связан с [DraftPersistence].
abstract interface class DraftCollaborationApi {
  /// Id текущего соединения. Нужен вызывающему как стабильный идентификатор
  /// окна (например, для сайта CRDT), а не для различения своего курсора:
  /// сервер сам помечает курсор отправителя флагом `own`.
  String? get currentSessionId;

  /// Состояние черновика изменилось на другом устройстве.
  Stream<DraftCrdtUpdate> get draftCrdtChanges;

  /// Курсор другого окна сдвинулся.
  Stream<DraftPresenceUpdate> get draftPresenceChanges;

  /// Окно закрыло черновик или потеряло сессию.
  Stream<DraftPresenceLeft> get draftPresenceLeft;

  /// Публикует позицию каретки этого окна.
  ///
  /// Ошибки присутствия не критичны: курсор — подсказка, а не данные
  /// черновика, поэтому вызывающий может их игнорировать.
  Future<void> saveDraftPresence(
    String chatId, {
    required int offset,
    int? selectionEnd,
  });

  /// Убирает курсор окна из чата, например при закрытии экрана.
  Future<void> clearDraftPresence(String chatId);
}

/// Backend, который сохраняет черновик и получает живые обновления.
///
/// Маркер нужен, чтобы [ChatDraftStore] мог проверить оба контракта одним
/// `is` без `dynamic`: `DraftPersistence` и `DraftCollaborationApi` сами по
/// себе не связаны, а реализующий их backend — связан.
abstract interface class DraftCollaborationPersistence
    implements DraftPersistence, DraftCollaborationApi {}
