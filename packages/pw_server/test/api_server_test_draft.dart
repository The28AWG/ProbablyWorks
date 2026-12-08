part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «draft api».
void _registerDraftApiTests() {
  group('draft api', () {
    late _FakeDraftStore store;
    late _FakeDraftChatApi chatApi;
    late ApiServer draftServer;
    late String draftBase;

    setUp(() async {
      store = _FakeDraftStore();
      chatApi = _FakeDraftChatApi(store);
      draftServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        chat: chatApi,
      );
      final port = await draftServer.start();
      draftBase = 'http://127.0.0.1:$port';
    });

    tearDown(() => draftServer.stop());

    test('saves drafts and rejects a stale revision', () async {
      final (status, body) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft',
        token: _token,
        body: {
          'text': 'hello @app.dart',
          'attachments': [],
          'mentions': [
            {'kind': 'file', 'path': 'src/app.dart', 'start': 6, 'end': 15},
          ],
          'revision': 0,
        },
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['revision'], 1);
      expect(store.draft?.text, 'hello @app.dart');
      expect(store.draft?.mentions.single.path, 'src/app.dart');

      final (conflict, _) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft',
        token: _token,
        body: {'text': 'stale', 'attachments': [], 'revision': 0},
      );
      expect(conflict, HttpStatus.conflict);
    });

    test('merges CRDT states and returns the shared text', () async {
      final phone = DraftCrdtState.fromText('hello')
          .editText('hello', 'hello phone', siteId: 'phone');
      final laptop = DraftCrdtState.fromText('hello')
          .editText('hello', 'laptop hello', siteId: 'laptop');

      final (firstStatus, firstBody) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft/crdt',
        token: _token,
        body: {'state': phone.toJson()},
      );
      expect(firstStatus, HttpStatus.ok);
      expect((jsonDecode(firstBody) as Map)['text'], 'hello phone');

      final (secondStatus, secondBody) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft/crdt',
        token: _token,
        body: {'state': laptop.toJson()},
      );
      expect(secondStatus, HttpStatus.ok);
      final merged = jsonDecode(secondBody) as Map;
      expect(merged['text'], contains('phone'));
      expect(merged['text'], contains('laptop'));
      // Слияние подтверждено: клиенту не нужно переносить присланное заново.
      expect(merged['accepted'], isTrue);

      final (status, body) = await _request(
        client,
        draftBase,
        'GET',
        '/api/v1/chats/c1/draft/crdt',
        token: _token,
      );
      expect(status, HttpStatus.ok);
      final snapshot = jsonDecode(body) as Map;
      expect(DraftCrdtState.fromJson(snapshot['state']).text, merged['text']);
      expect(snapshot['revision'], merged['revision']);
      expect((snapshot['draft'] as Map)['text'], merged['text']);

      // Открытый чат получает текст, вложения и ревизию из одного снимка:
      // иначе параллельное слияние выглядело бы как чужое состояние.
      final (chatStatus, chatBody) = await _request(
        client,
        draftBase,
        'GET',
        '/api/v1/chats/c1',
        token: _token,
      );
      expect(chatStatus, HttpStatus.ok);
      final chatJson = jsonDecode(chatBody) as Map;
      final chat = chatJson['chat'] as Map;
      expect((chat['draft'] as Map)['text'], merged['text']);
      expect(chat['draftRevision'], merged['draftRevision']);
      expect(
        DraftCrdtState.fromJson(chatJson['draftCrdt']).text,
        merged['text'],
      );

      // Удаление всего текста сжимает историю и поднимает эпоху.
      final currentState = DraftCrdtState.fromJson(merged['state']);
      final currentText = currentState.text;
      final deleted = currentState.editText(currentText, '', siteId: 'clear');
      final (clearStatus, clearBody) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft/crdt',
        token: _token,
        body: {'state': deleted.toJson()},
      );
      expect(clearStatus, HttpStatus.ok);
      final cleared = jsonDecode(clearBody) as Map;
      expect(cleared['text'], isEmpty);
      expect((cleared['state'] as Map)['epoch'], 1);
    });

    test('accepts a cursor position without changing the draft', () async {
      final (status, _) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/draft/presence',
        token: _token,
        body: {'offset': 4, 'selectionEnd': 6},
      );
      expect(status, HttpStatus.noContent);
      expect(store.draft, isNull);
    });

    test('rejects a cursor for a missing chat', () async {
      final (status, _) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/missing/draft/presence',
        token: _token,
        body: {'offset': 1},
      );
      expect(status, HttpStatus.notFound);
    });

    test('saves an answer draft for an open card', () async {
      final interactions = _BrokerInteractions(InteractionBroker());
      interactions.broker.askUser('c1', 'q1', 'continue?');
      final cardServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        chat: _InteractionChatApi(interactions),
      );
      final port = await cardServer.start();
      addTearDown(cardServer.stop);
      final base = 'http://127.0.0.1:$port';

      final (status, body) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/questions/q1/draft',
        token: _token,
        body: {'text': 'first', 'expectedRevision': 0},
      );
      expect(status, HttpStatus.ok);
      final draft = (jsonDecode(body) as Map)['draft'] as Map;
      expect(draft['text'], 'first');
      expect(draft['revision'], 1);

      final (conflict, _) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/questions/q1/draft',
        token: _token,
        body: {'text': 'stale', 'expectedRevision': 0},
      );
      expect(conflict, HttpStatus.conflict);

      // Тело без строкового текста не должно очищать общий черновик.
      final (bad, _) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/questions/q1/draft',
        token: _token,
        body: {'expectedRevision': 1},
      );
      expect(bad, HttpStatus.badRequest);
      expect(
        interactions.broker.pendingQuestion('q1')?.answerDraft.text,
        'first',
      );

      final (missing, _) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/questions/closed/draft',
        token: _token,
        body: {'text': 'too late'},
      );
      expect(missing, HttpStatus.notFound);
    });

    test('saves a deny reason for an approval card', () async {
      final interactions = _BrokerInteractions(InteractionBroker());
      interactions.broker.requestApproval(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );
      final cardServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        chat: _InteractionChatApi(interactions),
      );
      final port = await cardServer.start();
      addTearDown(cardServer.stop);
      final base = 'http://127.0.0.1:$port';

      final (status, body) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/approvals/a1/draft',
        token: _token,
        body: {'text': 'not now'},
      );
      expect(status, HttpStatus.ok);
      final draft = (jsonDecode(body) as Map)['draft'] as Map;
      expect(draft['text'], 'not now');
      expect(draft['revision'], 1);
    });

    test('saves message edits', () async {
      final (status, body) = await _request(
        client,
        draftBase,
        'PUT',
        '/api/v1/chats/c1/message-edits',
        token: _token,
        body: {
          'edits': {
            'm1': {'text': 'edited', 'attachments': []},
          },
          'revision': 0,
        },
      );

      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['revision'], 1);
      expect(store.edits['m1']?.text, 'edited');
    });
  });
}
