import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_handoff.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/support/device_support.dart';

/// Передача чата, проверка владельца и снимки handoff.
extension HandoffApiKernel on ApiKernel {
  /// Сессия, от имени которой пришёл запрос handoff.
  ClientSession kRequireHandoffSession(HttpRequest request) {
    final session = kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    return session;
  }

  /// Находит живое представление по короткому fingerprint из списка экранов.
  ClientSession? kSessionByFingerprint(String fingerprint) {
    if (fingerprint.isEmpty) return null;
    for (final session in kClientSessions.list()) {
      if (ApiAccessLog.fingerprint(session.id) == fingerprint) return session;
    }
    return null;
  }

  /// Снимок handoff вместе с ревизией.
  Map<String, Object?> kHandoffSnapshotJson(ClientSession session) => {
    'revision': kHandoffs.revision,
    'supportsHandoff': true,
    'supportsWorkspace': true,
    'supportsFollow': true,
    'pending': [
      for (final request in kHandoffs.pendingForSession(session.id))
        kHandoffRequestJson(request),
    ],
    'outgoing': [
      for (final request in kHandoffs.pendingFrom(session.id))
        kHandoffRequestJson(request),
    ],
    'active': [
      for (final owner in kHandoffs.owners())
        kHandoffOwnerJson(owner, currentSessionId: session.id),
    ],
  };

  /// JSON запроса. Сырые id сессий наружу не отдаются, только fingerprint.
  Map<String, Object?> kHandoffRequestJson(ClientHandoffRequest request) {
    final from = kClientSessions.byId(request.fromSessionId);
    return {
      'revision': kHandoffs.revision,
      'handoffId': request.id,
      'chatId': request.chatId,
      'chatTitle': request.chatTitle,
      'fromSessionId': ApiAccessLog.fingerprint(request.fromSessionId),
      'fromDeviceName': from == null ? '' : kDeviceNameFor(from),
      'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
      'mode': request.mode.name,
      'anchorSeq': request.anchorSeq,
      'workspace': request.workspace?.toJson(),
      'createdAt': request.createdAt.toUtc().toIso8601String(),
      'expiresAt': request.expiresAt.toUtc().toIso8601String(),
    };
  }

  /// JSON принятой передачи.
  Map<String, Object?> kHandoffAcceptedJson(ClientHandoffRequest request) {
    final target = kClientSessions.byId(request.toSessionId);
    return {
      'revision': kHandoffs.revision,
      'handoffId': request.id,
      'chatId': request.chatId,
      'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
      'toDeviceName': target == null ? '' : kDeviceNameFor(target),
      'mode': request.mode.name,
      'generation': request.generation ?? 0,
      'workspace': request.workspace?.toJson(),
    };
  }

  /// JSON владельца чата.
  Map<String, Object?> kHandoffOwnerJson(
    ClientHandoffOwner owner, {
    required String currentSessionId,
  }) {
    final session = kClientSessions.byId(owner.ownerSessionId);
    return {
      'revision': kHandoffs.revision,
      'handoffId': owner.handoffId,
      'chatId': owner.chatId,
      'fromSessionId': ApiAccessLog.fingerprint(owner.fromSessionId),
      'ownerSessionId': ApiAccessLog.fingerprint(owner.ownerSessionId),
      'ownerDeviceName': session == null ? '' : kDeviceNameFor(session),
      'mode': HandoffMode.move.name,
      'generation': owner.generation,
      'acceptedAt': owner.acceptedAt.toUtc().toIso8601String(),
      'ownedByCurrent': owner.ownerSessionId == currentSessionId,
      // Снять передачу может только её участник: источник передумал или
      // целевой экран отпускает управление. Третьему экрану кнопка не нужна:
      // сервер всё равно отклонит его запрос.
      'canRelease':
          owner.fromSessionId == currentSessionId ||
          owner.ownerSessionId == currentSessionId,
    };
  }

  /// Публикует handoff-событие. [targetSessionId] ограничивает доставку одним
  /// представлением; без него событие видят все окна.
  void kEmitHandoffEvent({
    required String name,
    required String chatId,
    required Map<String, Object?> data,
    String? targetSessionId,
  }) {
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseHandoffEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }

  /// Сообщает о принятой передаче всем окнам.
  void kEmitHandoffAccepted(ClientHandoffRequest request) {
    final target = kClientSessions.byId(request.toSessionId);
    kEmitHandoffEvent(
      name: 'handoffAccepted',
      chatId: request.chatId,
      data: {
        'revision': kHandoffs.revision,
        'handoffId': request.id,
        'chatId': request.chatId,
        'fromSessionId': ApiAccessLog.fingerprint(request.fromSessionId),
        'toSessionId': ApiAccessLog.fingerprint(request.toSessionId),
        'toDeviceName': target == null ? '' : kDeviceNameFor(target),
        'mode': request.mode.name,
        'generation': request.generation ?? 0,
        'workspace': request.workspace?.toJson(),
      },
    );
  }

  /// Сообщает, что владение чатом снято.
  void kEmitHandoffEnded(ClientHandoffOwner owner, {required String reason}) {
    kEmitHandoffEvent(
      name: 'handoffEnded',
      chatId: owner.chatId,
      data: {
        'revision': kHandoffs.revision,
        'handoffId': owner.handoffId,
        'chatId': owner.chatId,
        'generation': owner.generation,
        'reason': reason,
      },
    );
  }

  /// Рассылает последствия исчезнувшей сессии или удалённого чата.
  ///
  /// [reason] — почему запись исчезла: `session_gone` для закрытого экрана и
  /// `chat_deleted` для удалённого чата. Причина уходит клиенту, чтобы он
  /// отличил обрыв участника от собственной отмены.
  ///
  /// Запрос уходит обоим участникам: тот, кто ещё жив, должен убрать баннер
  /// или перестать ждать ответа. Исчезнувшая сессия событие всё равно не
  /// получит, а адресность не даёт запросу всплыть на третьем экране.
  void kEmitHandoffCleanup(
    ClientHandoffCleanup cleanup, {
    required String reason,
  }) {
    for (final request in cleanup.cancelled) {
      for (final target in {request.fromSessionId, request.toSessionId}) {
        kEmitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: target,
          data: {
            'revision': kHandoffs.revision,
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': reason,
          },
        );
      }
    }
    for (final owner in cleanup.released) {
      kEmitHandoffEnded(owner, reason: reason);
    }
  }

  /// Запрещает действия, которые меняют общий чат, на следящем экране.
  ///
  /// Слежение — это наблюдение, а не второй пульт. Даже без `move` планшет с
  /// сенсорным экраном не должен незаметно отправить сообщение, поменять
  /// очередь или открыть гостевую ссылку. Ошибка отдельная от
  /// `chat_handed_off`: пользователь должен понимать, что экран именно
  /// следит, а не что чат забрали.
  void kRequireNotFollowing(ClientSession? session) {
    if (session?.isFollowing != true) return;
    throw const AgentApiException(
      HttpStatus.conflict,
      'follow_mode_read_only',
      'the screen is following another screen and cannot change the chat',
    );
  }

  /// Проверяет, что текущее представление владеет чатом после `move`.
  ///
  /// Проверка стоит на всех изменяющих маршрутах чата, а не только в
  /// отправке сообщения: очередь, черновик, правки, метаданные, ход и решения
  /// по карточкам тоже меняют общее состояние. Чтение и присутствие остаются
  /// доступны: источник должен видеть, что работа продолжена. Отметка
  /// прочтения — исключение: она двигает общий курсор, поэтому следящий экран
  /// отдельно отклоняется в `_markChatRead`.
  void kRequireChatOwner(HttpRequest request, String chatId) {
    final session = kRequestSession(request);
    // Следящий экран — только наблюдатель. Проверка стоит до владельца: даже
    // если чат никому не передан, планшет не должен незаметно менять общий
    // чат с сенсорного экрана.
    kRequireNotFollowing(session);
    final owner = kHandoffs.ownerOf(chatId);
    if (owner == null) return;
    if (session != null && session.id == owner.ownerSessionId) return;
    throw const AgentApiException(
      HttpStatus.conflict,
      'chat_handed_off',
      'the chat is controlled by another screen',
    );
  }

  /// Проверяет владельца чата, к которому относится карточка взаимодействия.
  ///
  /// Чат берётся из живой карточки, а не из тела запроса: id карточки чата не
  /// содержит, а подставить чужой чат клиент не должен. Карточка уже закрыта
  /// или бэкенд не умеет её искать — проверять нечего: решение всё равно не
  /// изменит чужой чат.
  ///
  /// Остановка (`deny`, отмена хода) под проверку не попадает: опасное действие
  /// должно уметь остановить любой экран, который показывает карточку.
  void kRequireCardOwner(HttpRequest request, String? chatId) {
    if (chatId == null) return;
    kRequireChatOwner(request, chatId);
  }

  /// Чат карточки по её id или `null`, если бэкенд не умеет ответить.
  ///
  /// Отсутствие интерфейса — старая конфигурация без многоэкранности; в ней
  /// передачи чата нет, поэтому и проверять нечего.
  String? kCardChatId(String id, SseInteractionCard card) {
    // Object, а не AgentApi: статический тип не знает о необязательных
    // интерфейсах, которые реализует локальный адаптер.
    final Object backend = kBackend;
    if (card == SseInteractionCard.approval) {
      return backend is ApprovalLookupApi
          ? backend.pendingApproval(id)?.chatId
          : null;
    }
    if (backend is! InteractionLookupApi) return null;
    return switch (card) {
      SseInteractionCard.question => backend.pendingQuestion(id)?.chatId,
      SseInteractionCard.editFileChanges =>
        backend.pendingEditFileChangesRequest(id)?.chatId,
      SseInteractionCard.approval => null,
    };
  }

  /// Меняет ли маршрут чата общее состояние.
  bool kIsChatMutation(HttpRequest request, List<String> rest) {
    if (request.method == 'GET') return false;
    if (rest.length > 1 && (rest[1] == 'read' || rest[1] == 'presence')) {
      // Прочтение и присутствие не меняют содержимое чата, поэтому проверку
      // владельца они обходят. Следящий экран при этом отдельно отклоняется в
      // `_markChatRead`: курсор прочтения общий, и наблюдатель не должен
      // гасить непрочитанное у источника. Присутствие наблюдателю разрешено.
      return false;
    }
    if (rest.length >= 3 && rest[1] == 'draft' && rest[2] == 'presence') {
      // Курсор в чужом черновике — внимание, а не запись. Следящий экран
      // должен показывать, где печатает владелец, не получая права на текст.
      return false;
    }
    if (rest.length >= 4 && rest[1] == 'runs') {
      // Терминал запуска — отдельный ресурс со своим lease. Передача чата не
      // должна блокировать владельцу освобождение ввода, иначе старый экран
      // не смог бы передать терминал новому.
      return false;
    }
    return true;
  }

  HostHandoffApi kRequireHostHandoffApi() {
    final Object backend = kBackend;
    if (backend is HostHandoffApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'host handoff is not available',
    );
  }

  /// Сообщает ли бэкенд о переносе чата на другой Host.
  ///
  /// Возможность зависит от адаптера, а не от версии сервера: узкий тестовый
  /// backend без сервиса переноса не должен обещать действие, которое ответит
  /// `501`.
  bool get kSupportsHostHandoff {
    final Object backend = kBackend;
    return backend is HostHandoffApi;
  }
}
