/// Очередь сообщений и действий на устройстве, переживающая потерю связи.
///
/// Пока сети нет, пользователь не теряет набранное: действие остаётся в
/// `ClientSettings`, показывается в доке открытого чата и уходит после
/// восстановления связи. Серверные объекты адресуются устойчивыми id, поэтому
/// повтор не создаёт дубль, а устаревшее действие отменяется.
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Ошибка транспорта: сервер не ответил, а не отклонил действие.
///
/// Только такие ошибки попадают в outbox. Ошибку сервера (`4xx`/`5xx` с
/// телом) повторять автоматически нельзя: запрос дошёл, и ответ объясняет,
/// почему действие не принято.
bool isOutboxTransportFailure(Object error) =>
    error is http.ClientException || error is TimeoutException;

/// Локальная очередь отправки и действий, переживающая потерю связи.
///
/// Очередь принадлежит устройству, а не агенту: у телефона и десктопа свои
/// попытки, а общее состояние по-прежнему живёт на сервере. Записи лежат в
/// [ClientSettings] под одним ключом, поэтому перезапуск приложения и
/// перезагрузка вкладки не теряют набранное.
///
/// Действия выполняются строго по порядку создания. Сообщение несёт
/// `clientMessageId`, поэтому повтор после потерянного ответа не создаёт
/// дубль. Элемент очереди и карточка подтверждения перед отправкой
/// перечитываются: устаревшее намерение отменяется с объяснением, а не
/// применяется к новому объекту.
final class ChatOutbox {
  /// Общий экземпляр для [settings]. Экран чата и список чатов должны видеть
  /// одну очередь, иначе отмена в одном окне не уберёт действие в другом.
  factory ChatOutbox(ClientSettings settings) =>
      _shared[settings] ??= ChatOutbox._(settings);

  ChatOutbox._(this._settings) {
    _ready = _load();
  }

  /// Профиль по умолчанию для тестов и экранов без `ProfileScope`.
  static const defaultProfile = 'local';

  static const _storageKey = ClientSettingsKeys.chatOutbox;
  static final _shared = Expando<ChatOutbox>();

  final ClientSettings _settings;
  final _actions = <PendingAction>[];
  final _changes = StreamController<void>.broadcast();
  final _flushing = <String, Future<void>>{};

  /// Действия, которые уже отправляются. Отменить их нельзя: запрос ушёл, и
  /// ответ может прийти после нажатия «Не отправлять».
  final _sending = <String>{};

  late final Future<void> _ready;
  Future<void> _writeChain = Future<void>.value();

  var _loaded = false;

  /// Очередь прочитана из устройства. Экран ждёт её перед первым снимком,
  /// чтобы отложенное сообщение не исчезло на один кадр.
  Future<void> get loaded => _ready;

  /// Любое изменение очереди: добавление, отмена, попытка или успех.
  Stream<void> get changes => _changes.stream;

  /// Действия профиля, при необходимости только одного чата.
  ///
  /// Возвращаются и отменённые записи: пользователь должен увидеть, почему
  /// действие не ушло, пока сам не уберёт объяснение.
  List<PendingAction> actionsFor(String profileId, {String? chatId}) => [
    for (final action in _actions)
      if (action.profileId == profileId &&
          (chatId == null || action.chatId == chatId))
        action,
  ];

  /// Ставит действие в очередь.
  ///
  /// Новое намерение для того же элемента очереди или карточки заменяет
  /// прежнее: последняя команда пользователя должна победить, а не выполниться
  /// вперемешку со старой. Сообщения адресуются `clientMessageId` и не
  /// сталкиваются друг с другом.
  Future<PendingAction> enqueue(PendingAction action) async {
    await _ready;
    final index = _actions.indexWhere(
      (item) =>
          item.profileId == action.profileId &&
          item.dedupeKey == action.dedupeKey,
    );
    if (index >= 0) {
      _actions[index] = action;
    } else {
      _actions.add(action);
    }
    await _persist();
    _notify();
    return action;
  }

  /// Убирает действия удалённых чатов.
  ///
  /// Чат удалили на другом экране: показывать его отложенные сообщения больше
  /// некуда, а отправлять их в несуществующий чат бессмысленно.
  Future<void> forgetChats(String profileId, Iterable<String> chatIds) async {
    await _ready;
    final ids = chatIds.toSet();
    final before = _actions.length;
    _actions.removeWhere(
      (action) => action.profileId == profileId && ids.contains(action.chatId),
    );
    if (_actions.length == before) return;
    await _persist();
    _notify();
  }

  /// Убирает запись. Для ожидающего действия это отмена до отправки; для
  /// отменённого или отклонённого — закрытие объяснения.
  Future<bool> dismiss(String profileId, String actionId) async {
    await _ready;
    // Отправка уже началась: убрать запись значило бы скрыть сообщение,
    // которое сервер всё равно получит.
    if (_sending.contains(actionId)) return false;
    final before = _actions.length;
    _actions.removeWhere(
      (action) => action.profileId == profileId && action.id == actionId,
    );
    if (_actions.length == before) return false;
    await _persist();
    _notify();
    return true;
  }

  /// Отправляет очередь профиля по порядку.
  ///
  /// Параллельный вызов возвращает уже идущую отправку: два прохода по одной
  /// очереди отправили бы сообщение дважды и перемешали порядок. Ошибка
  /// транспорта останавливает проход до следующего восстановления связи;
  /// отменённые и отклонённые действия не блокируют следующие.
  Future<void> flush(ChatApi api, {required String profileId}) {
    final running = _flushing[profileId];
    if (running != null) return running;
    final future = _flushProfile(api, profileId).whenComplete(() {
      // Блок, а не выражение: `Map.remove` вернул бы саму эту future, и
      // `whenComplete` ждал бы её внутри неё самой.
      _flushing.remove(profileId);
    });
    _flushing[profileId] = future;
    return future;
  }

  Future<void> _flushProfile(ChatApi api, String profileId) async {
    await _ready;
    // Снимок чата нужен и очереди, и карточкам. Читаем его один раз за проход:
    // иначе каждое действие заново открывало бы чат ради presence, очереди,
    // карточек, usage и каталога.
    final restored = <String>{};
    while (true) {
      final action = _firstPending(profileId);
      if (action == null) return;
      final outcome = await _dispatch(api, action, restored);
      if (outcome == _FlushOutcome.retry) return;
    }
  }

  PendingAction? _firstPending(String profileId) {
    for (final action in _actions) {
      if (action.profileId == profileId &&
          action.state == PendingActionState.pending) {
        return action;
      }
    }
    return null;
  }

  Future<_FlushOutcome> _dispatch(
    ChatApi api,
    PendingAction action,
    Set<String> restored,
  ) async {
    _sending.add(action.id);
    try {
      return await _send(api, action, restored);
    } finally {
      _sending.remove(action.id);
    }
  }

  /// Перечитывает очередь и карточки чата перед действием.
  ///
  /// Карточки живут в кэше клиента: после перезапуска он пуст, пока чат не
  /// открыт, поэтому без этого чтения живая карточка выглядела бы закрытой и
  /// решение по ней отменялось бы с ложной причиной. Повторное чтение в том
  /// же проходе — лишние запросы, поэтому чат запоминается.
  Future<void> _restoreChat(
    ChatApi api,
    String chatId,
    Set<String> restored,
  ) async {
    if (restored.contains(chatId)) return;
    await api.session(chatId).restoreUnanswered();
    await api.broker.refresh(chatId);
    // Запоминаем только после успеха: иначе неудачное чтение оставило бы в
    // этом проходе старый снимок для следующих действий того же чата.
    restored.add(chatId);
  }

  Future<_FlushOutcome> _send(
    ChatApi api,
    PendingAction action,
    Set<String> restored,
  ) async {
    try {
      switch (action.kind) {
        case PendingActionKind.message:
          await api
              .session(action.chatId)
              .submit(
                action.text ?? '',
                attachments: action.attachments,
                mentions: action.mentions,
                sendNow: action.sendNow,
                kind: action.promptKind,
                clientMessageId: action.clientMessageId,
              );
        case PendingActionKind.queuePromote:
          await _restoreChat(api, action.chatId, restored);
          if (!await _applyQueue(api, action, promote: true)) {
            return _FlushOutcome.done;
          }
        case PendingActionKind.queueRemove:
          await _restoreChat(api, action.chatId, restored);
          if (!await _applyQueue(api, action, promote: false)) {
            return _FlushOutcome.done;
          }
        case PendingActionKind.approval:
          await _restoreChat(api, action.chatId, restored);
          if (!await _applyApproval(api, action)) {
            return _FlushOutcome.done;
          }
      }
      await _remove(action);
      return _FlushOutcome.done;
    } on Object catch (error, stack) {
      if (isOutboxTransportFailure(error)) {
        AppLog.root.warning(
          'chat outbox cannot reach the agent for ${action.chatId}',
          error,
          stack,
        );
        await _update(
          action.progress(
            attempts: action.attempts + 1,
            state: PendingActionState.pending,
          ),
        );
        return _FlushOutcome.retry;
      }
      final apiError = error is AgentApiException ? error : null;
      final reason = apiError == null ? null : _cancelReasonOf(apiError);
      if (reason == PendingCancelReason.chatGone) {
        // Объяснять отмену негде: чата больше нет, и док его не покажет.
        // Хранить такую запись значило бы копить её до конца жизни профиля.
        await _remove(action);
        return _FlushOutcome.done;
      }
      if (reason != null) {
        await _update(
          action.progress(
            attempts: action.attempts + 1,
            state: PendingActionState.cancelled,
            cancelReason: reason,
          ),
        );
        return _FlushOutcome.done;
      }
      // Ошибка сервера: повтор не поможет, но причина должна остаться на
      // экране, пока пользователь её не закроет.
      AppLog.root.warning(
        'chat outbox action rejected for ${action.chatId}',
        error,
        stack,
      );
      await _update(
        action.progress(
          attempts: action.attempts + 1,
          state: PendingActionState.failed,
          failure: apiError?.userMessage ?? '$error',
        ),
      );
      return _FlushOutcome.done;
    }
  }

  /// Применяет действие к тому же элементу очереди по id.
  ///
  /// Снимок очереди к этому моменту уже перечитан (см. [_restoreChat]),
  /// поэтому ревизия свежая, а исчезнувший элемент не путается с соседним.
  Future<bool> _applyQueue(
    ChatApi api,
    PendingAction action, {
    required bool promote,
  }) async {
    final session = api.session(action.chatId);
    final itemId = action.itemId;
    if (itemId == null || !session.queue.any((item) => item.id == itemId)) {
      await _cancel(action, PendingCancelReason.queueItemGone);
      return false;
    }
    final revision = session.queueRevision;
    if (promote) {
      final applied = await session.promoteQueued(
        itemId,
        expectedRevision: revision,
      );
      if (!applied) {
        await _cancel(action, PendingCancelReason.queueItemGone);
        return false;
      }
      return true;
    }
    final taken = await session.takeQueued(
      itemId,
      expectedRevision: revision,
      undoable: action.undoable,
    );
    if (taken == null) {
      await _cancel(action, PendingCancelReason.queueItemGone);
      return false;
    }
    return true;
  }

  /// Закрытая карточка не принимает запоздавшее решение.
  ///
  /// Перед проверкой карточки перечитан снимок чата (см. [_restoreChat]):
  /// иначе после перезапуска кэш был бы пуст и любая живая карточка
  /// выглядела бы закрытой. Повторная проверка всё равно нужна: пока связи не
  /// было, действие могли подтвердить или отклонить на другом экране.
  Future<bool> _applyApproval(ChatApi api, PendingAction action) async {
    final requestId = action.itemId;
    if (requestId == null) {
      await _cancel(action, PendingCancelReason.cardGone);
      return false;
    }
    final session = api.session(action.chatId);
    var pending = _hasApproval(api, action.chatId, requestId);
    if (!pending) {
      // После перезапуска демона карточка ещё не в брокере: ход ждёт
      // явного продолжения. Решение уже принято пользователем, поэтому
      // будим ход и ждём появления карточки, а не отменяем действие.
      final snapshot = session.turnSnapshot;
      if (snapshot.recovery != null || snapshot.paused) {
        pending = await _waitForApproval(
          api,
          action.chatId,
          requestId,
          session.continueAfterStepLimit,
        );
      }
    }
    if (!pending) {
      await _cancel(action, PendingCancelReason.cardGone);
      return false;
    }
    await api.broker.resolveApproval(requestId, action.decision);
    return true;
  }

  static bool _hasApproval(ChatApi api, String chatId, String requestId) => api
      .broker
      .pendingApprovals(chatId)
      .any((request) => request.id == requestId);

  /// Будит ход и ждёт карточку, которую он регистрирует.
  ///
  /// Подписка создана до [start]: иначе событие, пришедшее сразу после
  /// возврата, было бы потеряно. Таймаут ограничивает ожидание, а отсутствие
  /// карточки затем отменяет действие.
  Future<bool> _waitForApproval(
    ChatApi api,
    String chatId,
    String requestId,
    Future<void> Function() start,
  ) async {
    final result = Completer<bool>();
    final sub = api.broker.approvalRequests
        .where((request) => request.chatId == chatId && request.id == requestId)
        .listen((_) {
          if (!result.isCompleted) result.complete(true);
        });
    try {
      await start();
      await api.broker.refresh(chatId);
      if (_hasApproval(api, chatId, requestId)) return true;
      return await result.future.timeout(
        const Duration(seconds: 5),
        onTimeout: () => false,
      );
    } finally {
      await sub.cancel();
    }
  }

  /// Причина, по которой повтор уже не имеет смысла.
  static PendingCancelReason? _cancelReasonOf(AgentApiException error) =>
      switch (error.code) {
        'chat_not_found' => PendingCancelReason.chatGone,
        'chat_handed_off' => PendingCancelReason.handedOff,
        'approval_not_found' ||
        'question_not_found' => PendingCancelReason.cardGone,
        'unauthorized' ||
        'session_expired' ||
        'session_required' ||
        'device_not_trusted' ||
        'device_trust_degraded' => PendingCancelReason.accessRevoked,
        _ => null,
      };

  Future<void> _cancel(PendingAction action, PendingCancelReason reason) =>
      _update(
        action.progress(
          attempts: action.attempts + 1,
          state: PendingActionState.cancelled,
          cancelReason: reason,
        ),
      );

  Future<void> _remove(PendingAction action) async {
    _actions.removeWhere(
      (item) => item.profileId == action.profileId && item.id == action.id,
    );
    await _persist();
    _notify();
  }

  Future<void> _update(PendingAction action) async {
    final index = _actions.indexWhere(
      (item) => item.profileId == action.profileId && item.id == action.id,
    );
    // Действие могли убрать, пока запрос был в полёте: возвращать его нельзя.
    if (index < 0) return;
    _actions[index] = action;
    await _persist();
    _notify();
  }

  Future<void> _load() async {
    try {
      final raw = await _settings.read(_storageKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        final actions = decoded is Map ? decoded['actions'] : null;
        if (actions is List) {
          for (final item in actions) {
            if (item is! Map) continue;
            final action = PendingAction.fromJson(
              Map<String, dynamic>.from(item),
            );
            if (action != null) _actions.add(action);
          }
        }
      }
    } on Object catch (error, stack) {
      // Повреждённая очередь не должна мешать открытию чата. Восстановить
      // отдельные записи всё равно нечем: JSON разобран не был.
      AppLog.root.warning('cannot read chat outbox', error, stack);
    }
    _loaded = true;
    _notify();
  }

  Future<void> _persist() async {
    if (!_loaded) return _ready;
    final snapshot = jsonEncode({
      'version': 1,
      'actions': [for (final action in _actions) action.toJson()],
    });
    // Снимок фиксируется до ожидания: следующая правка не должна попасть в
    // эту же запись и потеряться при ошибке.
    final previous = _writeChain;
    final write = () async {
      await previous;
      try {
        await _settings.write(_storageKey, snapshot);
      } on Object catch (error, stack) {
        // Очередь остаётся в памяти: отправка в этом окне работает, а
        // следующая правка попробует записать снимок ещё раз.
        AppLog.root.warning('cannot persist chat outbox', error, stack);
      }
    }();
    _writeChain = write;
    await write;
  }

  void _notify() {
    if (_changes.isClosed) return;
    _changes.add(null);
  }
}

enum _FlushOutcome { done, retry }
