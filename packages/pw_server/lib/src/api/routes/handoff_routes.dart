import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_handoff.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';

/// Передача чата между своими экранами и запросы к устройству.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class HandoffRoutes {
  HandoffRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Снимок handoff для текущего представления.
  ///
  /// Входящие запросы нужны целевому экрану для баннера, исходящие — источнику
  /// для «ждём подтверждения», а принятые передачи — всем: по ним каждое окно
  /// понимает, почему чат стал доступен только для чтения.
  Future<void> listHandoffs(HttpRequest request) {
    final session = kernel.kRequireHandoffSession(request);
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      kernel.kHandoffSnapshotJson(session),
    );
    return Future<void>.value();
  }

  /// Создаёт запрос «продолжить чат на другом экране».
  ///
  /// Это ещё не передача: целевой экран должен подтвердить. Сервер проверяет
  /// живую сессию, возможность принять handoff и текущего владельца чата,
  /// чтобы устаревшее окно не отняло управление у нового.
  Future<void> requestHandoff(HttpRequest request) async {
    final session = kernel.kRequireHandoffSession(request);
    // Наблюдатель не распоряжается чужим вниманием: чтобы передать чат или
    // позвать второй экран, он должен сначала выйти из слежения.
    kernel.kRequireNotFollowing(session);
    final body = await kernel.kBody(request);
    final chatId = kernel.kString(body, 'chatId');
    final targetFingerprint = kernel.kString(body, 'targetSession');
    final mode = HandoffMode.parse(body['mode'] ?? HandoffMode.move.name);
    if (mode == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_handoff_mode',
        'mode must be "move" or "mirror"',
      );
    }
    final chat = await kernel.kBackend.chat(chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final target = kernel.kSessionByFingerprint(targetFingerprint);
    if (target == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'handoff_target_not_found',
        'the target screen is not connected',
      );
    }
    if (target.id == session.id) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'handoff_same_session',
        'the chat is already open on this screen',
      );
    }
    // Старый клиент не покажет баннер подтверждения. Отправлять ему запрос
    // бессмысленно: он либо молча проигнорирует событие, либо откроет чат без
    // подтверждения, чего транзакция как раз должна избегать.
    if (target.capabilities?.handoff != true) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_not_supported',
        'the target screen cannot accept a handoff',
      );
    }
    final owner = kernel.kHandoffs.ownerOf(chatId);
    if (owner != null && owner.ownerSessionId != session.id) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_handed_off',
        'the chat is controlled by another screen',
      );
    }
    final wantsWorkspace = body['workspace'] == true;
    ClientWorkspace? workspace;
    if (wantsWorkspace) {
      // Старый клиент не умеет открыть остальные чаты: он показал бы только
      // один и оставил остальные висеть в источнике. Поэтому нужен отдельный
      // манифест, а не только `handoff`.
      if (target.capabilities?.workspace != true) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'workspace_not_supported',
          'the target screen cannot restore a workspace',
        );
      }
      workspace = await _buildWorkspace(session, chatId, chat: chat);
      final foreign = _foreignOwnedChatIds(workspace, session.id);
      if (foreign.isNotEmpty) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'chat_handed_off',
          'one of the workspace chats is controlled by another screen',
        );
      }
    }
    final anchor = body['anchorSeq'];
    final requestRecord = kernel.kHandoffs.request(
      chatId: chatId,
      chatTitle: chat.title,
      fromSessionId: session.id,
      toSessionId: target.id,
      mode: mode,
      anchorSeq: anchor is num && anchor.isFinite && anchor >= 0
          ? anchor.toInt()
          : null,
      workspace: workspace,
    );
    if (requestRecord == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_in_progress',
        'another handoff for this chat is already waiting',
      );
    }
    kernel.kEmitHandoffEvent(
      name: 'handoffRequested',
      chatId: chatId,
      targetSessionId: target.id,
      data: kernel.kHandoffRequestJson(requestRecord),
    );
    kernel.kJson(
      request.response,
      HttpStatus.accepted,
      kernel.kHandoffRequestJson(requestRecord),
    );
  }

  /// Собирает снимок рабочей области источника.
  ///
  /// Набор берётся из присутствия: клиент присылает открытые чаты, а активный
  /// чат всегда входит в него. Заголовки читаются из агента: целевой экран
  /// мог ещё не загрузить список, а показывать «3 чата» без названий неудобно.
  /// Размер ограничен: десять-двадцать вкладок — уже не контекст, а свалка.
  Future<ClientWorkspace> _buildWorkspace(
    ClientSession source,
    String activeChatId, {
    Chat? chat,
  }) async {
    final ids = <String>[activeChatId];
    for (final id in source.workspaceChatIds) {
      if (id.isEmpty || ids.contains(id)) continue;
      if (ids.length >= ApiKernel.kMaxWorkspaceChats) break;
      ids.add(id);
    }
    final chats = <ClientWorkspaceChat>[];
    for (var index = 0; index < ids.length; index++) {
      final id = ids[index];
      final resolved = index == 0 && chat != null && chat.id == id
          ? chat
          : await kernel.kBackend.chat(id);
      if (resolved == null) continue;
      chats.add(ClientWorkspaceChat(id: id, title: resolved.title));
    }
    return ClientWorkspace(
      chats: chats,
      activeChatId: activeChatId,
      activeArea: ClientWorkspaceArea.parse(source.activeArea),
      activeProjectId: source.activeProjectId,
    );
  }

  /// Чаты рабочей области, которыми уже управляет другой экран.
  ///
  /// Перенос всей области не должен отнимать чат, открытый на третьем экране:
  /// иначе один пользователь получил бы два владельца и гонку, от которой
  /// защищает транзакция.
  List<String> _foreignOwnedChatIds(
    ClientWorkspace workspace,
    String sourceSessionId,
  ) {
    final result = <String>[];
    for (final chat in workspace.chats) {
      final owner = kernel.kHandoffs.ownerOf(chat.id);
      if (owner != null && owner.ownerSessionId != sourceSessionId) {
        result.add(chat.id);
      }
    }
    return result;
  }

  /// Подтверждает входящий запрос от имени целевого экрана.
  Future<void> acceptHandoff(HttpRequest request, String id) {
    final session = kernel.kRequireHandoffSession(request);
    final accepted = kernel.kHandoffs.accept(id, session.id);
    if (accepted == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff request is no longer available',
      );
    }
    // `mirror` — не передача управления, а второй экран. Если целевой клиент
    // умеет follow, после подтверждения он становится наблюдателем: следует
    // за активным чатом и позицией источника, а сервер отклоняет его
    // изменения. Старый клиент с одним `handoff` открывает чат как раньше и
    // остаётся полноценным экраном. Владение чатом не меняется.
    final target = kernel.kClientSessions.byId(accepted.toSessionId);
    if (accepted.mode == HandoffMode.mirror &&
        target?.capabilities?.follow == true) {
      kernel.kClientSessions.startFollowing(
        accepted.toSessionId,
        accepted.fromSessionId,
        chatId: accepted.chatId,
      );
    }
    kernel.kEmitHandoffAccepted(accepted);
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      kernel.kHandoffAcceptedJson(accepted),
    );
    return Future<void>.value();
  }

  /// Отклоняет входящий запрос. Источник сразу узнаёт ответ.
  Future<void> declineHandoff(HttpRequest request, String id) {
    final session = kernel.kRequireHandoffSession(request);
    final declined = kernel.kHandoffs.decline(id, session.id);
    if (declined == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff request is no longer available',
      );
    }
    kernel.kEmitHandoffEvent(
      name: 'handoffDeclined',
      chatId: declined.chatId,
      targetSessionId: declined.fromSessionId,
      data: {
        'handoffId': declined.id,
        'chatId': declined.chatId,
        'revision': kernel.kHandoffs.revision,
      },
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Отменяет запрос или уже принятую передачу.
  ///
  /// Источник может передумать до подтверждения, а любой участник — отпустить
  /// управление после. В обоих случаях чат снова доступен для ввода.
  Future<void> cancelHandoff(HttpRequest request, String id) {
    final session = kernel.kRequireHandoffSession(request);
    final cancelled = kernel.kHandoffs.cancel(id, session.id);
    if (cancelled == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'handoff_unavailable',
        'the handoff is no longer active',
      );
    }
    final record = cancelled.request;
    kernel.kEmitHandoffEvent(
      name: 'handoffCancelled',
      chatId: record.chatId,
      targetSessionId: record.fromSessionId == session.id
          ? record.toSessionId
          : record.fromSessionId,
      data: {
        'handoffId': record.id,
        'chatId': record.chatId,
        'reason': 'cancelled',
        'revision': kernel.kHandoffs.revision,
      },
    );
    if (cancelled.releasedOwners.isNotEmpty) {
      for (final owner in cancelled.releasedOwners) {
        kernel.kEmitHandoffEnded(owner, reason: 'cancelled');
      }
    } else if (cancelled.released case final owner?) {
      kernel.kEmitHandoffEnded(owner, reason: 'cancelled');
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок запросов, адресованных устройству текущего экрана.
  Future<void> listDeviceRequests(HttpRequest request) {
    final session = kernel.kRequireHandoffSession(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    kernel.kJson(request.response, HttpStatus.ok, {
      'revision': kernel.kDeviceRequests.revision,
      'supportsDeviceRequests': true,
      'pending': [
        for (final item in kernel.kDeviceRequests.pendingForDevice(deviceKey))
          {...item.toJson(), 'revision': kernel.kDeviceRequests.revision},
      ],
    });
    return Future<void>.value();
  }

  /// Создаёт адресный запрос агента к устройству.
  ///
  /// Маршрут нужен агентским интеграциям и контрактным тестам: встроенный
  /// инструмент модели вызывает тот же сервис напрямую. Возможность выбирает
  /// сервер по манифесту, а риск действия — по его имени, а не по телу
  /// запроса.
  Future<void> createDeviceRequest(HttpRequest request) async {
    final session = kernel.kRequireHandoffSession(request);
    kernel.kRequireNotFollowing(session);
    final body = await kernel.kBody(request);
    final action = DeviceRequestAction.parse(body['action']);
    if (action == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_request_action',
        'action must be a known device action',
      );
    }
    final declared = body['targetCapability'] == null
        ? null
        : DeviceRequestCapability.parse(body['targetCapability']);
    if (declared == null && body['targetCapability'] != null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_capability',
        'targetCapability must be a known capability',
      );
    }
    final chatId = kernel.kOptionalString(body, 'chatId');
    if (chatId != null) {
      kernel.kRequireChatOwner(request, chatId);
      final chat = await kernel.kBackend.chat(chatId);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $chatId not found',
        );
      }
    }
    final ttl = kernel.kDeviceRequestTtl(body['expiresInMs']);
    try {
      final start = kernel.kDeviceRequests.request(
        action: action,
        origin: ActionOrigin(
          actor: ActionActor.agent,
          sessionFingerprint: ApiAccessLog.fingerprint(session.id),
          deviceKey: ClientSessionRegistry.deviceKeyOf(session),
          clientId: session.clientId,
          deviceName: kernel.kDeviceNameFor(session),
          at: kernel.kClientSessions.now,
        ),
        requestId: kernel.kOptionalString(body, 'requestId'),
        deviceKey: kernel.kOptionalString(body, 'deviceId'),
        deviceHint:
            kernel.kOptionalString(body, 'device') ??
            kernel.kOptionalString(body, 'deviceName'),
        chatId: chatId,
        title: kernel.kOptionalString(body, 'title'),
        payload: kernel.kDeviceRequestMap(body['payload']),
        expiresIn: ttl,
        declaredCapability: declared,
      );
      kernel.kJson(request.response, HttpStatus.accepted, {
        'revision': kernel.kDeviceRequests.revision,
        'request': {
          ...start.request.toJson(),
          'revision': kernel.kDeviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(kernel.kDeviceRequestFailure(error), stack);
    }
  }

  /// Подтверждает запрос с экрана адресованного устройства.
  Future<void> acceptDeviceRequest(HttpRequest request, String id) async {
    final session = kernel.kRequireHandoffSession(request);
    // Следящий экран — наблюдатель, а не второй пульт: подтверждение меняет
    // состояние запроса и может дать агенту право продолжить опасный шаг.
    kernel.kRequireNotFollowing(session);
    final body = await kernel.kBody(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    try {
      final outcome = kernel.kDeviceRequests.accept(
        id,
        deviceKey: deviceKey,
        capabilities:
            kernel.kDeviceRequestCapabilitiesFor(deviceKey) ??
            session.capabilities,
        trusted: kernel.kIsDeviceTrustedNow(session, deviceKey),
        mayApproveDestructive: kernel
            .kApprovalPolicyFor(session)
            .allowsDestructiveApprovals,
        result: kernel.kDeviceRequestMap(body['result']),
        reason: kernel.kOptionalString(body, 'reason'),
      );
      kernel.kJson(request.response, HttpStatus.ok, {
        'revision': kernel.kDeviceRequests.revision,
        'request': {
          ...outcome.request.toJson(),
          'revision': kernel.kDeviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(kernel.kDeviceRequestFailure(error), stack);
    }
  }

  /// Отклоняет запрос. Отказ доступен с любого экрана устройства.
  Future<void> declineDeviceRequest(HttpRequest request, String id) async {
    final session = kernel.kRequireHandoffSession(request);
    final body = await kernel.kBody(request);
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    try {
      final outcome = kernel.kDeviceRequests.decline(
        id,
        deviceKey: deviceKey,
        reason: kernel.kOptionalString(body, 'reason'),
      );
      kernel.kJson(request.response, HttpStatus.ok, {
        'revision': kernel.kDeviceRequests.revision,
        'request': {
          ...outcome.request.toJson(),
          'revision': kernel.kDeviceRequests.revision,
        },
      });
    } on DeviceRequestException catch (error, stack) {
      Error.throwWithStackTrace(kernel.kDeviceRequestFailure(error), stack);
    }
  }

  /// Проверяет перенос чата на другой Host без копирования файлов.
  ///
  /// GET не меняет состояние и не требует владельца чата: любой экран,
  /// который видит чат, может показать предупреждение о непустой цели.
  Future<void> previewHostHandoff(HttpRequest request, String chatId) async {
    final api = kernel.kRequireHostHandoffApi();
    final targetHostId =
        request.uri.queryParameters['targetHostId']?.trim() ?? '';
    if (targetHostId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected query parameter "targetHostId"',
      );
    }
    final targetWorkspace = request.uri.queryParameters['targetWorkspace']
        ?.trim();
    final preview = await api.previewHostHandoff(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: targetWorkspace == null || targetWorkspace.isEmpty
          ? null
          : targetWorkspace,
    );
    kernel.kJson(request.response, HttpStatus.ok, preview.toJson());
  }

  /// Переносит чат на другой Host вместе с рабочей папкой.
  ///
  /// Проверка владельца уже выполнена в [_routeChats] для всех изменяющих
  /// маршрутов чата. Отдельно запрещаем перенос во время хода: рабочее дерево
  /// нельзя копировать, пока агент пишет в него.
  Future<void> hostHandoff(HttpRequest request, String chatId) async {
    final api = kernel.kRequireHostHandoffApi();
    if (kernel.kBackend.runningChatIds.contains(chatId)) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_running',
        'the chat is still running',
      );
    }
    final body = await kernel.kBody(request);
    final targetHostId = kernel.kString(body, 'targetHostId').trim();
    if (targetHostId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected non-empty string field "targetHostId"',
      );
    }
    final result = await api.handoffHost(
      chatId,
      targetHostId: targetHostId,
      targetWorkspace: kernel.kOptionalString(body, 'targetWorkspace'),
      expectedRevision: kernel.kRevisionOf(body),
    );
    kernel.kScheduleChatChanged(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'chat': chatJson(
        result.chat,
        running: kernel.kBackend.runningChatIds.contains(result.chat.id),
        waiting: kernel.kBackend.waitingChatIds.contains(result.chat.id),
      ),
      'workspaceCopied': result.workspaceCopied,
      'workspace': result.workspace,
      'bytes': result.bytes,
    });
  }
}
