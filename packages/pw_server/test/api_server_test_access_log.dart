part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «access log».
void _registerAccessLogTests() {
  group('access log', () {
    late Directory temp;
    late ApiAccessLog accessLog;
    late ApiServer logServer;
    late String logBase;

    setUp(() async {
      temp = Directory.systemTemp.createTempSync('pw_api_access');
      accessLog = ApiAccessLog(temp);
      logServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        accessLog: accessLog,
      );
      final port = await logServer.start();
      logBase = 'http://127.0.0.1:$port';
    });

    tearDown(() async {
      await logServer.stop();
      temp.deleteSync(recursive: true);
    });

    test('logs SSE connection open', () async {
      final eventClient = HttpClient();
      addTearDown(() => eventClient.close(force: true));
      final request = await eventClient.getUrl(
        Uri.parse('$logBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');
      await lines.cancel();

      final file = File(p.join(temp.path, 'api-access.log'));
      final entries = [
        for (final line in file.readAsLinesSync())
          jsonDecode(line) as Map<String, dynamic>,
      ];
      expect(entries.map((entry) => entry['event']), contains('api.sse.open'));
    });

    test('accepts and echoes a valid request id', () async {
      final request = await client.openUrl(
        'GET',
        Uri.parse('$logBase/api/v1/chats'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-request-id', 'client-request-1');
      request.headers.set('x-client-app', 'ProbablyWorks');
      request.headers.set('x-client-id', 'client-install-1');
      request.headers.set('x-client-version', '1.2.3');
      request.headers.set('x-client-build', '42');
      request.headers.set('x-client-platform', 'linux');
      final response = await request.close();
      await response.drain<void>();

      expect(response.headers.value('x-request-id'), 'client-request-1');
      final entries = [
        for (final line in File(
          p.join(temp.path, 'api-access.log'),
        ).readAsLinesSync())
          jsonDecode(line) as Map<String, dynamic>,
      ];
      expect(entries.single['requestId'], 'client-request-1');
      expect(entries.single['clientApp'], 'ProbablyWorks');
      expect(
        entries.single['clientId'],
        ApiAccessLog.fingerprint('client-install-1'),
      );
      expect(entries.single['clientVersion'], '1.2.3');
      expect(entries.single['clientBuild'], '42');
      expect(entries.single['clientPlatform'], 'linux');
    });

    test('replaces an invalid request id', () async {
      final request = await client.openUrl(
        'GET',
        Uri.parse('$logBase/api/v1/chats'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-request-id', 'bad id with spaces');
      final response = await request.close();
      await response.drain<void>();

      final echoed = response.headers.value('x-request-id');
      expect(echoed, isNotNull);
      expect(echoed, isNot('bad id with spaces'));
      expect(echoed, matches(RegExp(r'^[a-f0-9]{16}$')));
    });

    test('logs metadata without health, bodies, query or token', () async {
      await _request(client, logBase, 'GET', '/api/v1/health', token: _token);
      await _request(client, logBase, 'GET', '/api/v1/chats');
      await _request(
        client,
        logBase,
        'GET',
        '/api/v1/chats?secret=value',
        token: 'wrong-token',
      );
      await _request(
        client,
        logBase,
        'GET',
        '/api/v1/chats?secret=value',
        token: _token,
      );

      final file = File(p.join(temp.path, 'api-access.log'));
      final entries = [
        for (final line in file.readAsLinesSync())
          jsonDecode(line) as Map<String, dynamic>,
      ];
      expect(entries, hasLength(3));

      expect(entries.first['status'], HttpStatus.unauthorized);
      expect(entries.first['auth'], 'missing');
      expect(entries.first['token'], isNull);
      expect(entries.first['error'], 'unauthorized');
      expect(entries.first['path'], '/api/v1/chats');

      expect(entries[1]['auth'], 'invalid');
      expect(entries[1]['token'], ApiAccessLog.fingerprint('wrong-token'));
      expect(entries[1]['path'], '/api/v1/chats');

      expect(entries[2]['status'], HttpStatus.ok);
      expect(entries[2]['auth'], 'ok');
      expect(entries[2]['token'], ApiAccessLog.fingerprint(_token));
      expect(entries[2]['method'], 'GET');
      expect(entries[2]['durationMs'], isA<int>());
      expect(entries[2].containsKey('body'), isFalse);
      expect(entries[2]['path'], '/api/v1/chats');
    });
  });
}
