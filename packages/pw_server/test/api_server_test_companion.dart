part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «companion upload api».
void _registerCompanionUploadTests() {
  group('companion upload api', () {
    late _FakeDraftStore store;
    late _FakeDraftChatApi chatApi;
    late ApiServer companionServer;
    late String companionBase;
    late String sessionId;

    setUp(() async {
      store = _FakeDraftStore();
      chatApi = _FakeDraftChatApi(store);
      companionServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        chat: chatApi,
        clientSessions: ClientSessionRegistry(
          sweepInterval: const Duration(hours: 1),
        ),
      );
      final port = await companionServer.start();
      companionBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {'x-client-id': 'desktop-install'},
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      sessionId = (jsonDecode(body) as Map)['sessionId'] as String;
    });

    tearDown(() => companionServer.stop());

    test('serves the phone page without a token', () async {
      final (status, body) = await _request(
        client,
        companionBase,
        'GET',
        '/companion',
        headers: {'accept-language': 'ru'},
      );
      expect(status, HttpStatus.ok);
      expect(body, contains('Добавить в чат'));
      // Маршрут API строится с префиксом страницы, а не жёстко от корня.
      expect(body, contains('/api/v1/companion'));
      expect(body, contains('COMPANION_API'));
    });

    test('upload link appends text and file to the draft', () async {
      final (status, body) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/client/companion/grants',
        token: _token,
        session: sessionId,
        body: {'chatId': 'c1'},
      );
      expect(status, HttpStatus.ok);
      final grant = jsonDecode(body) as Map;
      final secret = grant['secret'] as String;
      expect(secret, isNotEmpty);
      expect(grant['code'], isNotEmpty);
      expect(grant['path'], '/companion');
      expect(grant['maxBytes'], greaterThan(0));
      // Остаток срока считает сервер, чтобы телефон не зависел от своих часов.
      expect(grant['expiresInMs'], greaterThan(0));

      // Страница телефона не присылает Bearer-токен и не имеет сессии.
      final (claimStatus, claimBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/claim',
        body: {'secret': secret},
      );
      expect(claimStatus, HttpStatus.ok);
      final claimed = jsonDecode(claimBody) as Map;
      expect(claimed['chatId'], 'c1');
      expect(claimed['chatTitle'], 'Test chat');
      expect(claimed['allowText'], isTrue);

      final (textStatus, textBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/text',
        headers: {'x-companion-grant': secret},
        body: {'text': 'dictated thought', 'clientUploadId': 'text-1'},
      );
      expect(textStatus, HttpStatus.ok);
      expect((jsonDecode(textBody) as Map)['revision'], 1);
      expect(store.draft?.text, 'dictated thought');

      final bytes = base64Encode(utf8.encode('hello from phone'));
      final (uploadStatus, uploadBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/upload',
        headers: {'x-companion-grant': secret},
        body: {'name': 'note.txt', 'bytes': bytes, 'clientUploadId': 'file-1'},
      );
      expect(uploadStatus, HttpStatus.ok);
      final uploaded = jsonDecode(uploadBody) as Map;
      final attachmentId = uploaded['attachmentId'] as String;
      expect(store.draft?.attachments, hasLength(1));
      final attachment = store.draft!.attachments.single;
      expect(attachment.id, attachmentId);
      expect(attachment.mode, AttachmentMode.attach);

      // Повтор с тем же clientUploadId не создаёт второе вложение: телефон
      // мог не получить ответ и повторить запрос.
      final (repeatStatus, repeatBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/upload',
        headers: {'x-companion-grant': secret},
        body: {'name': 'note.txt', 'bytes': bytes, 'clientUploadId': 'file-1'},
      );
      expect(repeatStatus, HttpStatus.ok);
      expect((jsonDecode(repeatBody) as Map)['duplicate'], isTrue);
      expect(store.draft!.attachments.single.id, attachmentId);

      // Отправка из десктопа несёт только id: сервер подставляет байты.
      final (sendStatus, _) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {
          'text': '',
          'attachments': [
            {
              'name': 'note.txt',
              'mode': 'attach',
              'id': attachmentId,
              'sizeBytes': 16,
            },
          ],
        },
      );
      expect(sendStatus, HttpStatus.accepted);
      final sent = _backend.sentAttachments.single.single;
      expect(sent.id, isNull);
      expect(sent.content, 'hello from phone');
    });

    test('deposit link chooses a target chat and appends a quote', () async {
      final (status, body) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/client/companion/grants',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'deposit': true,
          'chatIds': ['c1', 'c2'],
        },
      );
      expect(status, HttpStatus.ok);
      final grant = jsonDecode(body) as Map;
      final secret = grant['secret'] as String;
      expect(grant['mode'], 'deposit');
      expect(grant['chatId'], 'c1');
      final chats = grant['chats'] as List;
      expect(chats, hasLength(2));
      expect((chats.first as Map)['id'], 'c1');
      expect((chats[1] as Map)['id'], 'c2');

      final (claimStatus, claimBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/claim',
        body: {'secret': secret},
      );
      expect(claimStatus, HttpStatus.ok);
      final claimed = jsonDecode(claimBody) as Map;
      expect(claimed['mode'], 'deposit');
      expect(claimed['chats'], hasLength(2));

      final (depositStatus, depositBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/deposit',
        headers: {'x-companion-grant': secret},
        body: {
          'chatId': 'c2',
          'kind': 'url',
          'text': 'https://example.com',
          'clientUploadId': 'deposit-1',
        },
      );
      expect(depositStatus, HttpStatus.ok);
      final deposited = jsonDecode(depositBody) as Map;
      expect(deposited['chatId'], 'c2');
      expect(deposited['kind'], 'url');
      // Контекст остаётся цитатой в черновике выбранного чата, а не уходит
      // в модель и не попадает в соседний чат.
      expect(store.draftFor('c2').text, '> https://example.com');
      expect(store.draftFor('c1').isEmpty, isTrue);

      // Повтор после потерянного ответа не создаёт вторую цитату.
      final (repeatStatus, repeatBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/deposit',
        headers: {'x-companion-grant': secret},
        body: {
          'chatId': 'c2',
          'kind': 'url',
          'text': 'https://example.com',
          'clientUploadId': 'deposit-1',
        },
      );
      expect(repeatStatus, HttpStatus.ok);
      final repeated = jsonDecode(repeatBody) as Map;
      expect(repeated['duplicate'], isTrue);
      expect(repeated['chatId'], 'c2');

      // Чат вне списка окна — отказ, даже если он принадлежит тому же агенту.
      final (denied, deniedBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/deposit',
        headers: {'x-companion-grant': secret},
        body: {
          'chatId': 'c3',
          'kind': 'text',
          'text': 'wrong chat',
          'clientUploadId': 'deposit-2',
        },
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        (jsonDecode(deniedBody) as Map)['error']['code'],
        'companion_chat_not_allowed',
      );
    });

    test('unknown secret and revoked link are rejected', () async {
      final (status, body) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/client/companion/grants',
        token: _token,
        session: sessionId,
        body: {'chatId': 'c1'},
      );
      expect(status, HttpStatus.ok);
      final grant = jsonDecode(body) as Map;
      final secret = grant['secret'] as String;

      final (bad, badBody) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/claim',
        body: {'secret': 'wrong'},
      );
      expect(bad, HttpStatus.forbidden);
      expect(
        (jsonDecode(badBody) as Map)['error']['code'],
        'companion_grant_invalid',
      );

      final (revoked, _) = await _request(
        client,
        companionBase,
        'DELETE',
        '/api/v1/client/companion/grants/${grant['grantId']}',
        token: _token,
        session: sessionId,
      );
      expect(revoked, HttpStatus.noContent);

      final (after, _) = await _request(
        client,
        companionBase,
        'POST',
        '/api/v1/companion/claim',
        body: {'secret': secret},
      );
      expect(after, HttpStatus.forbidden);
    });
  });
}
