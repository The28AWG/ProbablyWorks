import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/app/profiles/local_daemon_discovery.dart';
import 'package:pw_agent/core/config/app_paths.dart';
import 'package:pw_agent/core/config/local_daemon_info.dart';
import 'package:pw_agent/core/security/secret_store.dart';

void main() {
  late Directory temp;
  late HttpServer server;
  late String base;
  late List<String> requests;
  const token = 'daemon-token';

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('pw_daemon_discovery');
    requests = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((request) {
      requests.add('${request.method} ${request.uri.path}');
      if (request.uri.path == '/api/v1/health') {
        request.response
          ..statusCode = HttpStatus.ok
          ..write('{}')
          ..close();
        return;
      }
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      final authorized = auth == 'Bearer $token';
      // find() проверяет токен отдельным probe-запросом: он не создаёт
      // клиентскую сессию и не требует X-Client-Session.
      if (request.uri.path == '/api/v1/client/probe' && authorized) {
        request.response
          ..statusCode = HttpStatus.ok
          ..write(jsonEncode({'ok': true, 'protocol': 1}))
          ..close();
        return;
      }
      request.response
        ..statusCode = authorized ? HttpStatus.ok : HttpStatus.unauthorized
        ..write('{}')
        ..close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    temp.deleteSync(recursive: true);
  });

  test('returns a valid daemon and verifies its token', () async {
    final paths = AppPaths.forSupport(temp);
    paths.daemonInfo.writeAsStringSync(
      LocalDaemonInfo(
        pid: 42,
        port: server.port,
        token: token,
        startedAt: DateTime.utc(2026, 11, 12),
      ).encode(),
    );

    final discovery = LocalDaemonDiscovery(paths);
    addTearDown(discovery.dispose);
    final info = await discovery.find();

    expect(info?.port, server.port);
    expect(discovery.baseUriFor(info!), Uri.parse(base));
    // Проверка идёт probe-запросом и не создаёт клиентскую сессию.
    expect(requests, contains('GET /api/v1/client/probe'));
    expect(requests, isNot(contains('POST /api/v1/client/handshake')));
    expect(requests, isNot(contains('DELETE /api/v1/client/session')));
  });

  test('keeps the local bootstrap token for the GUI', () async {
    // Токен из `daemon.json` не должен теряться, когда discovery подставляет
    // API-токен: без него приложение на машине агента не выдаст bootstrap.
    final paths = AppPaths.forSupport(temp);
    paths.daemonInfo.writeAsStringSync(
      LocalDaemonInfo(
        pid: 42,
        port: server.port,
        token: token,
        localToken: 'local-bootstrap',
        startedAt: DateTime.utc(2026, 11, 12),
      ).encode(),
    );

    final discovery = LocalDaemonDiscovery(paths);
    addTearDown(discovery.dispose);
    final info = await discovery.find();

    expect(info?.token, token);
    expect(info?.localToken, 'local-bootstrap');
  });

  test('ignores a daemon with an invalid token', () async {
    final paths = AppPaths.forSupport(temp);
    paths.daemonInfo.writeAsStringSync(
      LocalDaemonInfo(
        pid: 42,
        port: server.port,
        token: 'wrong-token',
        startedAt: DateTime.utc(2026, 11, 12),
      ).encode(),
    );

    final discovery = LocalDaemonDiscovery(paths);
    addTearDown(discovery.dispose);

    expect(await discovery.find(), isNull);
  });

  test('ignores a stale protocol and a missing file', () async {
    final paths = AppPaths.forSupport(temp);
    final missing = LocalDaemonDiscovery(paths);
    addTearDown(missing.dispose);
    expect(await missing.find(), isNull);

    paths.daemonInfo.writeAsStringSync(
      LocalDaemonInfo(
        protocol: 999,
        pid: 42,
        port: server.port,
        token: token,
        startedAt: DateTime.utc(2026, 11, 12),
      ).encode(),
    );
    final discovery = LocalDaemonDiscovery(paths);
    addTearDown(discovery.dispose);
    expect(await discovery.find(), isNull);
  });

  test(
    'reads the token from the secret store when it is absent in file',
    () async {
      final paths = AppPaths.forSupport(temp);
      paths.daemonInfo.writeAsStringSync(
        LocalDaemonInfo(
          pid: 42,
          port: server.port,
          startedAt: DateTime.utc(2026, 11, 12),
        ).encode(),
      );
      final secrets = MemorySecretStore()..values[apiTokenKey] = token;
      final discovery = LocalDaemonDiscovery(paths, secrets: secrets);
      addTearDown(discovery.dispose);

      final info = await discovery.find();

      expect(info?.token, token);
      expect(info?.port, server.port);
    },
  );

  test('ignores a daemon without a token in file and secret store', () async {
    final paths = AppPaths.forSupport(temp);
    paths.daemonInfo.writeAsStringSync(
      LocalDaemonInfo(
        pid: 42,
        port: server.port,
        startedAt: DateTime.utc(2026, 11, 12),
      ).encode(),
    );
    final discovery = LocalDaemonDiscovery(paths, secrets: MemorySecretStore());
    addTearDown(discovery.dispose);

    expect(await discovery.find(), isNull);
  });

  test('ignores an unreadable discovery file', () async {
    final paths = AppPaths.forSupport(temp);
    paths.daemonInfo.createSync(recursive: true);

    final discovery = LocalDaemonDiscovery(paths);
    addTearDown(discovery.dispose);

    expect(await discovery.find(), isNull);
  });
}
