part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «guest handoff api».
void _registerGuestHandoffTests() {
  group('guest handoff api', () {
    late ApiServer guestServer;
    late String guestBase;
    late String guestSession;

    setUp(() async {
      guestServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        clientSessions: ClientSessionRegistry(
          sweepInterval: const Duration(hours: 1),
        ),
      );
      final port = await guestServer.start();
      guestBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {'x-client-id': 'desktop-install'},
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      guestSession = (jsonDecode(body) as Map)['sessionId'] as String;
    });

    tearDown(() => guestServer.stop());

    test('serves the guest page without a token', () async {
      final (status, body) = await _request(
        client,
        guestBase,
        'GET',
        '/handoff',
        headers: {'accept-language': 'ru'},
      );
      expect(status, HttpStatus.ok);
      expect(body, contains('Открыть чат на этом экране'));
      expect(body, contains('/api/v1/handoff'));
      expect(body, contains('location.hash'));
      expect(body, isNot(contains('__GUEST_STRINGS__')));
    });

    test('read link shows the chat without a token or session', () async {
      final (created, createdBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest',
        token: _token,
        session: guestSession,
        body: {'chatId': 'c1', 'scope': 'read'},
      );
      expect(created, HttpStatus.ok);
      final grant = jsonDecode(createdBody) as Map;
      final secret = grant['secret'] as String;
      expect(secret, isNotEmpty);
      expect(grant['path'], '/handoff');
      expect(grant['scope'], 'read');
      // Код не отдаётся исходному устройству: его показывает гостевой экран.
      expect(grant.containsKey('code'), isFalse);
      expect(grant['expiresInMs'], greaterThan(0));

      final (claimedStatus, claimedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': secret, 'name': 'TV'},
      );
      expect(claimedStatus, HttpStatus.ok);
      final claimed = jsonDecode(claimedBody) as Map;
      expect(claimed['chatTitle'], 'Test chat');
      final code = claimed['code'] as String;
      expect(code, matches(RegExp(r'^[A-Z2-9]{3}-[A-Z2-9]{3}$')));

      // До подтверждения capability нет и чат не отдаётся.
      final (pendingStatus, pendingBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/status',
        body: {'secret': secret},
      );
      expect(pendingStatus, HttpStatus.ok);
      expect((jsonDecode(pendingBody) as Map)['status'], 'pending');
      final (denied, _) = await _request(
        client,
        guestBase,
        'GET',
        '/api/v1/handoff/chat',
        headers: {'x-handoff-grant': secret},
      );
      expect(denied, HttpStatus.forbidden);

      // Неверный код не открывает доступ и не сжигает правильный.
      final (wrong, wrongBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest/${grant['grantId']}/confirm',
        token: _token,
        session: guestSession,
        body: {'code': 'AAA-AAA'},
      );
      expect(wrong, HttpStatus.badRequest);
      expect(
        (jsonDecode(wrongBody) as Map)['error']['code'],
        'guest_handoff_code_invalid',
      );

      final (confirmed, _) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest/${grant['grantId']}/confirm',
        token: _token,
        session: guestSession,
        body: {'code': code},
      );
      expect(confirmed, HttpStatus.ok);

      final (approvedStatus, approvedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/status',
        body: {'secret': secret},
      );
      expect(approvedStatus, HttpStatus.ok);
      final approved = jsonDecode(approvedBody) as Map;
      expect(approved['status'], 'approved');
      expect(approved['generation'], 1);
      final capability = approved['capability'] as String;

      final (chatStatus, chatBody) = await _request(
        client,
        guestBase,
        'GET',
        '/api/v1/handoff/chat',
        headers: {'x-handoff-grant': capability},
      );
      expect(chatStatus, HttpStatus.ok);
      final chat = jsonDecode(chatBody) as Map;
      expect(chat['chatId'], 'c1');
      expect(chat['scope'], 'read');
      expect((chat['messages'] as List).single['text'], 'hello');
      expect(chat['approvals'], isEmpty);
      expect(chat.containsKey('draft'), isFalse);

      // Отзыв закрывает capability сразу.
      final (revoked, _) = await _request(
        client,
        guestBase,
        'DELETE',
        '/api/v1/client/handoff/guest/${grant['grantId']}',
        token: _token,
        session: guestSession,
      );
      expect(revoked, HttpStatus.noContent);
      final (afterRevoke, _) = await _request(
        client,
        guestBase,
        'GET',
        '/api/v1/handoff/chat',
        headers: {'x-handoff-grant': capability},
      );
      expect(afterRevoke, HttpStatus.forbidden);
    });

    test('approve link decides only a non-destructive card', () async {
      _backend.emit(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );
      final (created, createdBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest',
        token: _token,
        session: guestSession,
        body: {'chatId': 'c1', 'scope': 'approve'},
      );
      expect(created, HttpStatus.ok);
      final grant = jsonDecode(createdBody) as Map;
      final secret = grant['secret'] as String;
      final (_, claimedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': secret},
      );
      final code = (jsonDecode(claimedBody) as Map)['code'] as String;
      await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest/${grant['grantId']}/confirm',
        token: _token,
        session: guestSession,
        body: {'code': code},
      );
      final (_, approvedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/status',
        body: {'secret': secret},
      );
      final capability =
          (jsonDecode(approvedBody) as Map)['capability'] as String;

      final (chatStatus, chatBody) = await _request(
        client,
        guestBase,
        'GET',
        '/api/v1/handoff/chat',
        headers: {'x-handoff-grant': capability},
      );
      expect(chatStatus, HttpStatus.ok);
      final cards = (jsonDecode(chatBody) as Map)['approvals'] as List;
      expect(cards.single['id'], 'a1');
      expect(cards.single['requiresTrustedDevice'], isFalse);

      // Расширять политику чата гость не может: только «один раз» или отказ.
      final (allow, allowBody) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/a1',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'allowTurn'},
      );
      expect(allow, HttpStatus.badRequest);
      expect((jsonDecode(allowBody) as Map)['error']['code'], 'bad_action');

      final (decided, _) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/a1',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'allowOnce'},
      );
      expect(decided, HttpStatus.noContent);
      expect(_backend.decisions, contains(ApprovalAction.allowOnce));

      // Опасное действие гость может только отклонить: проверка идёт по
      // живой карточке, а не по тому, что прислал клиент.
      _backend.emit(
        const ApprovalRequest(
          id: 'ga2',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
      final (dangerous, dangerousBody) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/ga2',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'allowOnce'},
      );
      expect(dangerous, HttpStatus.forbidden);
      expect(
        (jsonDecode(dangerousBody) as Map)['error']['code'],
        'approval_requires_trusted_device',
      );
      final (denied, _) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/ga2',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'deny'},
      );
      expect(denied, HttpStatus.noContent);
    });

    test('a read link cannot approve actions', () async {
      final (created, createdBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest',
        token: _token,
        session: guestSession,
        body: {'chatId': 'c1', 'scope': 'read'},
      );
      expect(created, HttpStatus.ok);
      final grant = jsonDecode(createdBody) as Map;
      final secret = grant['secret'] as String;
      final (_, claimedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': secret},
      );
      final code = (jsonDecode(claimedBody) as Map)['code'] as String;
      await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest/${grant['grantId']}/confirm',
        token: _token,
        session: guestSession,
        body: {'code': code},
      );
      final (_, approvedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/status',
        body: {'secret': secret},
      );
      final capability =
          (jsonDecode(approvedBody) as Map)['capability'] as String;

      final (denied, deniedBody) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/anything',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'deny'},
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        (jsonDecode(deniedBody) as Map)['error']['code'],
        'guest_handoff_scope_denied',
      );
    });

    test('deny survives a chat handoff but allowOnce does not', () async {
      _backend.emit(
        const ApprovalRequest(
          id: 'handoff-deny',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );
      final (created, createdBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest',
        token: _token,
        session: guestSession,
        body: {'chatId': 'c1', 'scope': 'approve'},
      );
      expect(created, HttpStatus.ok);
      final grant = jsonDecode(createdBody) as Map;
      final secret = grant['secret'] as String;
      final (_, claimedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': secret},
      );
      final code = (jsonDecode(claimedBody) as Map)['code'] as String;
      await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest/${grant['grantId']}/confirm',
        token: _token,
        session: guestSession,
        body: {'code': code},
      );
      final (_, approvedBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/status',
        body: {'secret': secret},
      );
      final capability =
          (jsonDecode(approvedBody) as Map)['capability'] as String;

      // Передаём чат другому экрану: гостевая ссылка остаётся у прежнего.
      final (targetStatus, targetBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {'x-client-id': 'tablet-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;
      final (requestStatus, requestBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: guestSession,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(targetSession),
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'] as String;
      final (acceptStatus, _) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptStatus, HttpStatus.ok);

      // Разрешение меняет чат и требует его владельца.
      final (allow, allowBody) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/handoff-deny',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'allowOnce'},
      );
      expect(allow, HttpStatus.conflict);
      expect(
        (jsonDecode(allowBody) as Map)['error']['code'],
        'chat_handed_off',
      );

      // Отказ — остановка, а не изменение: он должен проходить с любого
      // экрана, который показывает карточку.
      final (denied, _) = await _request(
        client,
        guestBase,
        'PUT',
        '/api/v1/handoff/approvals/handoff-deny',
        headers: {'x-handoff-grant': capability},
        body: {'action': 'deny'},
      );
      expect(denied, HttpStatus.noContent);
      expect(_backend.decisions, contains(ApprovalAction.deny));
    });

    test('unknown secret and revoked link are rejected', () async {
      final (bad, badBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': 'wrong'},
      );
      expect(bad, HttpStatus.forbidden);
      expect(
        (jsonDecode(badBody) as Map)['error']['code'],
        'guest_handoff_invalid',
      );

      final (created, createdBody) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/client/handoff/guest',
        token: _token,
        session: guestSession,
        body: {'chatId': 'c1'},
      );
      expect(created, HttpStatus.ok);
      final grant = jsonDecode(createdBody) as Map;
      await _request(
        client,
        guestBase,
        'DELETE',
        '/api/v1/client/handoff/guest/${grant['grantId']}',
        token: _token,
        session: guestSession,
      );
      final (after, _) = await _request(
        client,
        guestBase,
        'POST',
        '/api/v1/handoff/claim',
        body: {'secret': grant['secret']},
      );
      expect(after, HttpStatus.forbidden);
    });
  });
}
