import 'dart:async';

import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_server/src/api/api_token.dart';

/// Режим передачи чата на другой экран.
///
/// `move` — полноценная передача: после подтверждения писать в чат может
/// только целевое представление, источник остаётся наблюдателем. `mirror` —
/// просто открыть тот же чат на другом экране, не отбирая управление.
enum HandoffMode {
  move,
  mirror;

  /// Разбирает значение из тела запроса. Неизвестное значение — `null`:
  /// сервер отвечает ошибкой, а не подставляет режим молча.
  static HandoffMode? parse(Object? raw) {
    for (final mode in values) {
      if (mode.name == raw) return mode;
    }
    return null;
  }
}

/// Состояние записи handoff.
///
/// Наружу отдаётся только смысл: ожидает подтверждения, принят, отклонён,
/// отменён или истёк. В памяти запись живёт до подтверждения или истечения
/// срока; принятая передача хранится как владение чатом, пока жива целевая
/// сессия.
enum HandoffStatus { requested, accepted, declined, cancelled, expired }

/// Запрос «продолжить чат на другом экране».
///
/// Создаётся источником и ждёт подтверждения целевого представления. Срок
/// жизни короткий: подтверждение нужно при пользователе, а не через час,
/// когда чат уже ушёл дальше.
final class ClientHandoffRequest {
  ClientHandoffRequest({
    required this.id,
    required this.chatId,
    required this.chatTitle,
    required this.fromSessionId,
    required this.toSessionId,
    required this.mode,
    required this.createdAt,
    required this.expiresAt,
    this.anchorSeq,
    this.workspace,
  });

  /// Непрозрачный id записи; по нему клиент подтверждает или отменяет.
  final String id;

  final String chatId;

  /// Заголовок на момент запроса: целевой экран может не знать чат, если
  /// список ещё не успел обновиться.
  final String chatTitle;

  /// Сырые id сессий. Наружу они не отдаются, только их fingerprint.
  final String fromSessionId;
  final String toSessionId;

  final HandoffMode mode;

  /// Позиция чтения в источнике. Пока протокол только переносит значение:
  /// общий read-cursor — отдельная задача C4.
  final int? anchorSeq;

  /// Рабочая область источника. `null` — передаётся только один чат.
  final ClientWorkspace? workspace;

  /// Все чаты, которые переходят целевому экрану при `move`.
  ///
  /// Для обычного handoff это один [chatId], для workspace — набор открытых
  /// чатов. Список нужен реестру, чтобы владение появлялось сразу у всей
  /// области, а не только у активного чата.
  List<String> get movedChatIds {
    final workspace = this.workspace;
    if (workspace == null || workspace.chats.isEmpty) return [chatId];
    final ids = <String>[chatId];
    for (final chat in workspace.chats) {
      if (chat.id.isNotEmpty && !ids.contains(chat.id)) ids.add(chat.id);
    }
    return ids;
  }

  final DateTime createdAt;
  final DateTime expiresAt;

  HandoffStatus status = HandoffStatus.requested;

  /// Поколение владения чатом; заполняется при принятии `move`.
  int? generation;

  /// Запись ещё ждёт подтверждения и не истекла к [at].
  bool isPendingAt(DateTime at) =>
      status == HandoffStatus.requested && at.isBefore(expiresAt);
}

/// Владение чатом после принятого `move`.
///
/// Поколение монотонно растёт на каждый принятый перенос. Клиенты видят его
/// в снимке и событиях, чтобы отличить устаревшее состояние от нового, а
/// сервер отдельно проверяет владельца по id сессии: устаревший участник не
/// может писать в чат.
final class ClientHandoffOwner {
  const ClientHandoffOwner({
    required this.handoffId,
    required this.chatId,
    required this.fromSessionId,
    required this.ownerSessionId,
    required this.generation,
    required this.acceptedAt,
  });

  final String handoffId;
  final String chatId;
  final String fromSessionId;

  /// Сессия, которой принадлежит управление чатом.
  final String ownerSessionId;

  final int generation;
  final DateTime acceptedAt;
}

/// Итог удаления сессии: что нужно снять и о чём сообщить.
final class ClientHandoffCleanup {
  const ClientHandoffCleanup({
    this.cancelled = const [],
    this.released = const [],
  });

  /// Запросы, которые больше некому подтверждать.
  final List<ClientHandoffRequest> cancelled;

  /// Передачи, владелец которых исчез: чат снова доступен всем экранам.
  final List<ClientHandoffOwner> released;

  bool get isEmpty => cancelled.isEmpty && released.isEmpty;
}

/// Реестр handoff-записей. Живёт только в памяти процесса.
///
/// Сессии и присутствие не переживают перезапуск сервера, поэтому и передача
/// чата не переживает: после restart клиент получает новый `instanceId` и
/// строит снимки заново. Долгоживущего состояния здесь нет, и это осознанно:
/// «устаревший владелец» после перезапуска не должен блокировать чат.
final class ClientHandoffRegistry {
  ClientHandoffRegistry({
    this.ttl = const Duration(minutes: 2),
    this.sweepInterval = const Duration(seconds: 30),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _sweepTimer = Timer.periodic(sweepInterval, (_) => sweep());
  }

  /// Сколько ждать подтверждения. Короткий срок не даёт запросу всплыть
  /// через час на экране, который пользователь уже закрыл.
  final Duration ttl;

  /// Как часто убирать истёкшие запросы.
  final Duration sweepInterval;

  final DateTime Function() _now;
  Timer? _sweepTimer;

  final Map<String, ClientHandoffRequest> _pending = {};
  final Map<String, ClientHandoffOwner> _owners = {};

  /// Последнее выданное поколение по чату. Не уменьшается: так клиент может
  /// сравнить снимок с событием, даже если владение уже снято.
  final Map<String, int> _generations = {};

  var _revision = 0;

  /// Вызывается, когда запросы истекли. Сервер рассылает целевым экранам
  /// отмену, иначе баннер висел бы до перезагрузки.
  void Function(List<ClientHandoffRequest> expired)? onExpired;

  DateTime get now => _now();

  /// Монотонная ревизия снимка и событий. Клиент игнорирует устаревший
  /// снимок так же, как устаревший `presenceRevision`.
  int get revision => _revision;

  /// Открытые запросы, ждущие подтверждения. Только для снимка `GET`.
  List<ClientHandoffRequest> pendingForSession(String sessionId) {
    sweep();
    return [
      for (final request in _pending.values)
        if (request.toSessionId == sessionId) request,
    ];
  }

  /// Запросы, отправленные этой сессией и ещё не подтверждённые.
  List<ClientHandoffRequest> pendingFrom(String sessionId) {
    sweep();
    return [
      for (final request in _pending.values)
        if (request.fromSessionId == sessionId) request,
    ];
  }

  /// Все принятые передачи. Список небольшой: одновременно открытых
  /// move-handoff не больше числа чатов.
  List<ClientHandoffOwner> owners() {
    sweep();
    return [..._owners.values];
  }

  /// Владелец чата или `null`, если чат никому не передан.
  ClientHandoffOwner? ownerOf(String chatId) {
    sweep();
    return _owners[chatId];
  }

  /// Создаёт запрос. `null` — по чату уже есть ожидающая передача.
  ///
  /// Одновременно по одному чату может быть только один запрос: два
  /// конкурирующих подтверждения дали бы двух «владельцев» и вернули бы
  /// гонку, от которой защищает вся модель.
  ClientHandoffRequest? request({
    required String chatId,
    required String chatTitle,
    required String fromSessionId,
    required String toSessionId,
    required HandoffMode mode,
    int? anchorSeq,
    ClientWorkspace? workspace,
  }) {
    sweep();
    for (final existing in _pending.values) {
      if (existing.chatId == chatId) return null;
    }
    final at = now;
    final request = ClientHandoffRequest(
      id: ApiTokenStore.generateApiToken(),
      chatId: chatId,
      chatTitle: chatTitle,
      fromSessionId: fromSessionId,
      toSessionId: toSessionId,
      mode: mode,
      anchorSeq: anchorSeq,
      workspace: workspace,
      createdAt: at,
      expiresAt: at.add(ttl),
    );
    _pending[request.id] = request;
    _revision++;
    return request;
  }

  /// Подтверждает запрос от имени целевой сессии.
  ///
  /// Возвращает `null`, если запись неизвестна, адресована другому экрану,
  /// истекла или уже потеряла актуальность. Сервер не различает эти случаи
  /// в ответе: чужой экран не должен узнавать, что запрос существует.
  ClientHandoffRequest? accept(String id, String sessionId) {
    sweep();
    final request = _pending[id];
    if (request == null ||
        request.toSessionId != sessionId ||
        !request.isPendingAt(now)) {
      return null;
    }
    if (request.mode == HandoffMode.move) {
      for (final chatId in request.movedChatIds) {
        final current = _owners[chatId];
        // Пока запрос ждал, чат мог уйти другому экрану. Такой запрос уже
        // устарел: подтверждать его нельзя, иначе владельцев станет два.
        if (current != null &&
            current.ownerSessionId != request.fromSessionId &&
            current.ownerSessionId != request.toSessionId) {
          for (final owned in request.movedChatIds) {
            final owner = _owners[owned];
            if (owner?.handoffId == request.id) _owners.remove(owned);
          }
          _pending.remove(id);
          request.status = HandoffStatus.cancelled;
          _revision++;
          return null;
        }
      }
    }
    _pending.remove(id);
    request.status = HandoffStatus.accepted;
    if (request.mode == HandoffMode.move) {
      final chatIds = request.movedChatIds;
      final generations = <String, int>{};
      for (final chatId in chatIds) {
        final generation = (_generations[chatId] ?? 0) + 1;
        _generations[chatId] = generation;
        generations[chatId] = generation;
        _owners[chatId] = ClientHandoffOwner(
          handoffId: request.id,
          chatId: chatId,
          fromSessionId: request.fromSessionId,
          ownerSessionId: request.toSessionId,
          generation: generation,
          acceptedAt: now,
        );
      }
      request.generation = generations[request.chatId] ?? 1;
    }
    _revision++;
    return request;
  }

  /// Отклоняет запрос. `null` — запрос неизвестен или адресован другому.
  ClientHandoffRequest? decline(String id, String sessionId) {
    sweep();
    final request = _pending[id];
    if (request == null || request.toSessionId != sessionId) return null;
    _pending.remove(id);
    request.status = HandoffStatus.declined;
    _revision++;
    return request;
  }

  /// Отменяет запрос или уже принятую передачу.
  ///
  /// Отменить может любой участник: источник передумал или целевой экран
  /// отпускает управление. Для принятого `move` владение снимается, и чат
  /// снова доступен всем экранам.
  ClientHandoffCancel? cancel(String id, String sessionId) {
    sweep();
    final pending = _pending[id];
    if (pending != null) {
      if (pending.fromSessionId != sessionId &&
          pending.toSessionId != sessionId) {
        return null;
      }
      _pending.remove(id);
      pending.status = HandoffStatus.cancelled;
      _revision++;
      return ClientHandoffCancel(request: pending);
    }
    for (final entry in [..._owners.entries]) {
      final owner = entry.value;
      if (owner.handoffId != id) continue;
      if (owner.fromSessionId != sessionId &&
          owner.ownerSessionId != sessionId) {
        return null;
      }
    }
    final released = <ClientHandoffOwner>[];
    for (final entry in [..._owners.entries]) {
      final owner = entry.value;
      if (owner.handoffId != id) continue;
      _owners.remove(entry.key);
      released.add(owner);
    }
    if (released.isEmpty) return null;
    _revision++;
    final first = released.first;
    return ClientHandoffCancel(
      request:
          ClientHandoffRequest(
              id: first.handoffId,
              chatId: first.chatId,
              chatTitle: '',
              fromSessionId: first.fromSessionId,
              toSessionId: first.ownerSessionId,
              mode: HandoffMode.move,
              createdAt: first.acceptedAt,
              expiresAt: first.acceptedAt,
            )
            ..status = HandoffStatus.cancelled
            ..generation = first.generation,
      released: first,
      releasedOwners: released,
    );
  }

  /// Убирает всё, что связано с исчезнувшей сессией.
  ClientHandoffCleanup cleanupSession(String sessionId) {
    final cancelled = <ClientHandoffRequest>[];
    final released = <ClientHandoffOwner>[];
    for (final entry in [..._pending.entries]) {
      final request = entry.value;
      if (request.fromSessionId != sessionId &&
          request.toSessionId != sessionId) {
        continue;
      }
      _pending.remove(entry.key);
      request.status = HandoffStatus.cancelled;
      cancelled.add(request);
    }
    for (final entry in [..._owners.entries]) {
      final owner = entry.value;
      if (owner.ownerSessionId != sessionId) continue;
      _owners.remove(entry.key);
      released.add(owner);
    }
    if (cancelled.isNotEmpty || released.isNotEmpty) _revision++;
    return ClientHandoffCleanup(cancelled: cancelled, released: released);
  }

  /// Убирает записи удалённого чата.
  ClientHandoffCleanup cleanupChat(String chatId) {
    final cancelled = <ClientHandoffRequest>[];
    final released = <ClientHandoffOwner>[];
    for (final entry in [..._pending.entries]) {
      if (entry.value.chatId != chatId) continue;
      _pending.remove(entry.key);
      entry.value.status = HandoffStatus.cancelled;
      cancelled.add(entry.value);
    }
    final owner = _owners.remove(chatId);
    if (owner != null) released.add(owner);
    _generations.remove(chatId);
    if (cancelled.isNotEmpty || released.isNotEmpty) _revision++;
    return ClientHandoffCleanup(cancelled: cancelled, released: released);
  }

  /// Убирает истёкшие запросы и сообщает о них.
  ///
  /// Вызывается таймером, а также перед чтением и изменением: без этого
  /// снимок мог бы показать запрос, который уже нельзя подтвердить.
  void sweep() {
    final at = now;
    final expired = <ClientHandoffRequest>[];
    for (final entry in [..._pending.entries]) {
      final request = entry.value;
      if (at.isBefore(request.expiresAt)) continue;
      _pending.remove(entry.key);
      request.status = HandoffStatus.expired;
      expired.add(request);
    }
    if (expired.isEmpty) return;
    _revision++;
    onExpired?.call(expired);
  }

  /// Останавливает таймер. Данные не нужны: реестр живёт вместе с сервером.
  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
  }
}

/// Результат отмены записи.
final class ClientHandoffCancel {
  const ClientHandoffCancel({
    required this.request,
    this.released,
    this.releasedOwners = const [],
  });

  final ClientHandoffRequest request;

  /// Первое снятое владение. Оставлено для обычной передачи одного чата.
  final ClientHandoffOwner? released;

  /// Все снятые владения. У workspace-передачи их несколько: по одному на
  /// каждый открытый чат. Участники должны получить `handoffEnded` для всех,
  /// иначе остальные чаты остались бы только для чтения навсегда.
  final List<ClientHandoffOwner> releasedOwners;
}
