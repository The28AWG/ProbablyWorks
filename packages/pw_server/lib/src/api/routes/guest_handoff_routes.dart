import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/guest_handoff.dart';
import 'package:pw_server/src/api/support/guest_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';

/// Гостевая ссылка на один чат без клиентской сессии.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class GuestHandoffRoutes {
  GuestHandoffRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Открывает гостевую ссылку на один чат.
  ///
  /// Секрет и QR живут только в ответе: в реестре остаётся хеш. Гостевой экран
  /// не получает Bearer-токен и не становится клиентской сессией — у него
  /// отдельная узкая capability.
  Future<void> startGuestHandoff(HttpRequest request) async {
    final session = kernel.kRequireHandoffSession(request);
    final body = await kernel.kBody(request);
    final chatId = kernel.kString(body, 'chatId');
    kernel.kRequireChatOwner(request, chatId);
    final scope = GuestHandoffScope.parse(
      body['scope'] ?? GuestHandoffScope.read.name,
    );
    if (scope == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_guest_handoff_scope',
        'scope must be "read" or "approve"',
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
    final started = kernel.kGuestHandoffs.start(
      chatId: chatId,
      chatTitle: chat.title,
      sessionId: session.id,
      scope: scope,
    );
    final grant = started.grant;
    kernel.kJson(request.response, HttpStatus.ok, {
      'grantId': grant.id,
      'chatId': grant.chatId,
      'chatTitle': grant.chatTitle,
      'scope': grant.scope.name,
      'secret': started.secret,
      'path': '/handoff',
      'baseUrl': kernel.companionBaseUrl,
      'createdAt': grant.createdAt.toUtc().toIso8601String(),
      'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      'expiresInMs': max(
        0,
        grant.expiresAt.difference(kernel.kGuestHandoffs.now).inMilliseconds,
      ),
    });
  }

  /// Подтверждает гостевой экран кодом, который он показал.
  ///
  /// Код привязан к конкретной записи: подменённый QR приведёт к другому
  /// grant, и код с чужого экрана не подойдёт к этой ссылке.
  Future<void> confirmGuestHandoff(HttpRequest request, String id) async {
    final session = kernel.kRequireHandoffSession(request);
    final body = await kernel.kBody(request);
    final code = body['code'];
    if (code is! String || code.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_guest_handoff_code',
        'code must be a non-empty string',
      );
    }
    final result = kernel.kGuestHandoffs.confirm(
      id: id,
      code: code,
      sessionId: session.id,
    );
    final grant = result.grant;
    if (grant == null) {
      throw switch (result.failure) {
        GuestHandoffConfirmFailure.wrongCode => const AgentApiException(
          HttpStatus.badRequest,
          'guest_handoff_code_invalid',
          'the code does not match this link',
        ),
        GuestHandoffConfirmFailure.attemptsExhausted => const AgentApiException(
          HttpStatus.forbidden,
          'guest_handoff_attempts_exhausted',
          'too many wrong codes; open a new link',
        ),
        _ => const AgentApiException(
          HttpStatus.notFound,
          'guest_handoff_unavailable',
          'the guest link is no longer available',
        ),
      };
    }
    kernel
      ..kEmitGuestHandoffEvent(
        name: 'guestHandoffApproved',
        chatId: grant.chatId,
        targetSessionId: grant.createdBySessionId,
        data: {
          'grantId': grant.id,
          'chatId': grant.chatId,
          'chatTitle': grant.chatTitle,
          'scope': grant.scope.name,
          'deviceName': grant.targetName,
          'generation': grant.generation,
          'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
        },
      )
      ..kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'grantId': grant.id,
        'scope': grant.scope.name,
        'generation': grant.generation,
        'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      });
  }

  /// Закрывает гостевой доступ досрочно. Идемпотентно.
  Future<void> revokeGuestHandoff(HttpRequest request, String id) {
    final session = kernel.kRequireHandoffSession(request);
    final grant = kernel.kGuestHandoffs.revoke(id, session.id);
    if (grant != null) {
      kernel.kEmitGuestHandoffEvent(
        name: 'guestHandoffClosed',
        chatId: grant.chatId,
        targetSessionId: grant.createdBySessionId,
        data: {
          'grantId': grant.id,
          'chatId': grant.chatId,
          'reason': 'revoked',
        },
      );
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Публичные маршруты гостевого экрана.
  Future<void> routeGuestHandoff(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 && rest.first == 'claim' && request.method == 'POST') {
      return _claimGuestHandoff(request);
    }
    if (rest.length == 1 &&
        rest.first == 'status' &&
        request.method == 'POST') {
      return _guestHandoffStatus(request);
    }
    if (rest.length == 1 && rest.first == 'chat' && request.method == 'GET') {
      return _guestChat(request);
    }
    if (rest.length == 2 &&
        rest.first == 'approvals' &&
        request.method == 'PUT') {
      return _guestApproval(request, rest[1]);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown guest handoff endpoint',
    );
  }

  /// Проверяет секрет из QR и отдаёт гостевому экрану код и параметры.
  Future<void> _claimGuestHandoff(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidGuestHandoff();
    }
    final grant = kernel.kGuestHandoffs.find(secret);
    if (grant == null) throw _invalidGuestHandoff();
    final name = body['name'];
    if (name is String) {
      kernel.kGuestHandoffs.rememberTarget(
        grant,
        ClientDevice.sanitizeName(name),
      );
    }
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      _guestHandoffJson(grant, includeCode: true),
    );
  }

  /// Опрос статуса. После подтверждения отдаёт capability для запросов гостя.
  Future<void> _guestHandoffStatus(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidGuestHandoff();
    }
    final grant = kernel.kGuestHandoffs.find(secret);
    if (grant == null) throw _invalidGuestHandoff();
    kernel.kJson(request.response, HttpStatus.ok, {
      ..._guestHandoffJson(grant, includeCode: true),
      if (grant.status == GuestHandoffStatus.approved)
        'capability': grant.capability,
      'generation': grant.generation,
    });
  }

  /// Снимок одного чата для гостя.
  ///
  /// Отдаётся только то, что нужно для просмотра: история без черновика,
  /// вложений и служебных полей. Размер ограничен, чтобы телевизор не
  /// скачивал всю переписку за год.
  Future<void> _guestChat(HttpRequest request) async {
    final grant = _requireGuestGrant(request);
    final chat = await kernel.kBackend.chat(grant.chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat ${grant.chatId} not found',
      );
    }
    final messages = await kernel.kBackend.messages(grant.chatId);
    final start = messages.length > ApiKernel.kGuestMaxMessages
        ? messages.length - ApiKernel.kGuestMaxMessages
        : 0;
    final visible = messages.sublist(start);
    final approvals = grant.scope == GuestHandoffScope.approve
        ? await kernel.kBackend.pendingApprovals(grant.chatId)
        : const <ApprovalRequest>[];
    kernel.kJson(request.response, HttpStatus.ok, {
      'grantId': grant.id,
      'chatId': grant.chatId,
      'chatTitle': chat.title,
      'scope': grant.scope.name,
      'generation': grant.generation,
      'running': kernel.kBackend.runningChatIds.contains(chat.id),
      'waiting': kernel.kBackend.waitingChatIds.contains(chat.id),
      'truncated': start > 0,
      'messages': [for (final message in visible) _guestMessageJson(message)],
      'approvals': [
        for (final approval in approvals)
          if (approval.chatId == grant.chatId)
            {
              'id': approval.id,
              'toolName': approval.toolName,
              'summary': approval.summary,
              'reason': approval.reason,
              'risk': approval.risk.name,
              // Гость не является доверенным устройством: опасное действие
              // он сможет только отклонить.
              'requiresTrustedDevice':
                  approval.risk == ApprovalRisk.destructive,
            },
      ],
    });
  }

  /// Решение по карточке подтверждения с гостевого экрана.
  ///
  /// Разрешены только «один раз» и отказ. `allowTurn`/`allowChat` расширяют
  /// политику чата и остаются на основном устройстве.
  Future<void> _guestApproval(HttpRequest request, String id) async {
    final grant = _requireGuestGrant(request);
    if (grant.scope != GuestHandoffScope.approve) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'guest_handoff_scope_denied',
        'this guest link cannot approve actions',
      );
    }
    final body = await kernel.kBody(request);
    final action = switch (kernel.kString(body, 'action')) {
      'allowOnce' => ApprovalAction.allowOnce,
      'deny' => ApprovalAction.deny,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_action',
        'guest approval allows only allowOnce or deny: $value',
      ),
    };
    final pending = requireApprovalLookup(kernel.kBackend).pendingApproval(id);
    if (pending == null || pending.chatId != grant.chatId) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'approval_not_found',
        'the approval request is no longer waiting in this chat',
      );
    }
    // Решение меняет общий чат, поэтому с экрана, которому чат не принадлежит,
    // оно отклоняется так же, как правка сообщения. Отказ — исключение: это
    // остановка, а не изменение, и она должна работать с любого экрана, как и
    // в обычном маршруте подтверждений.
    if (action != ApprovalAction.deny) {
      final owner = kernel.kHandoffs.ownerOf(grant.chatId);
      if (owner != null && owner.ownerSessionId != grant.createdBySessionId) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'chat_handed_off',
          'the chat is controlled by another screen',
        );
      }
    }
    if (action == ApprovalAction.allowOnce &&
        pending.risk == ApprovalRisk.destructive) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'approval_requires_trusted_device',
        'destructive actions can be approved from a trusted device only',
      );
    }
    await kernel.kBackend.resolveApproval(
      id,
      action,
      origin: ActionOrigin(
        actor: ActionActor.user,
        deviceName: grant.targetName,
        at: DateTime.now().toUtc(),
      ),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Гость по capability из заголовка. Неизвестный и истёкший токен
  /// неразличимы: подбор не должен подтверждаться разными ответами.
  GuestHandoffGrant _requireGuestGrant(HttpRequest request) {
    final token = request.headers.value('x-handoff-grant');
    final grant = token == null
        ? null
        : kernel.kGuestHandoffs.byCapability(token);
    if (grant == null) throw _invalidGuestHandoff();
    return grant;
  }

  AgentApiException _invalidGuestHandoff() => const AgentApiException(
    HttpStatus.forbidden,
    'guest_handoff_invalid',
    'the guest link is invalid or has expired',
  );

  /// JSON записи для гостевого экрана. [includeCode] выключен при создании:
  /// код должен прийти с чужого экрана, а не из ответа исходному устройству.
  Map<String, Object?> _guestHandoffJson(
    GuestHandoffGrant grant, {
    required bool includeCode,
  }) => {
    'grantId': grant.id,
    'chatId': grant.chatId,
    'chatTitle': grant.chatTitle,
    'scope': grant.scope.name,
    'status': grant.status.name,
    if (includeCode) 'code': grant.code,
    'createdAt': grant.createdAt.toUtc().toIso8601String(),
    'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
    'expiresInMs': max(
      0,
      grant.expiresAt.difference(kernel.kGuestHandoffs.now).inMilliseconds,
    ),
  };

  /// Компактное сообщение для гостевого экрана.
  Map<String, Object?> _guestMessageJson(ChatMessage message) => {
    'seq': message.seq,
    'role': message.role.name,
    'text': message.text,
    'toolNames': [for (final call in message.toolCalls) call.name],
    'createdAt': message.createdAt.toUtc().toIso8601String(),
  };
}
