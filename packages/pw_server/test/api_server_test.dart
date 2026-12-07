import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:plugin_api/plugin_api.dart' as plugins;
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/chat_snooze.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/mcp/mcp_client_manager.dart';
import 'package:pw_agent/agent/mcp/mcp_service.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/domain/mcp_server.dart';
import 'package:pw_agent/core/security/security_audit.dart';
import 'package:pw_agent/providers/ai/llama_cpp/llama_cpp_connection.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/openrouter/openrouter_llm_provider.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _token = 'test-token';

/// Токен локального bootstrap политики подтверждений.
const _localBootstrapToken = 'test-local-bootstrap-token';

void main() {
  late _FakeBackend backend;
  late _FakeMcp mcp;
  late _FakePlugins pluginApi;
  late _FakeSecurityAudit securityAudit;
  late _FakePush push;
  late _FakeProjects projectsApi;
  late _FakeData dataApi;
  late DomainChangeBus domainChanges;
  late ApiServer server;
  late HttpClient client;
  late String base;

  setUp(() async {
    backend = _FakeBackend();
    mcp = _FakeMcp();
    pluginApi = _FakePlugins();
    securityAudit = _FakeSecurityAudit();
    push = _FakePush();
    projectsApi = _FakeProjects();
    dataApi = _FakeData();
    domainChanges = DomainChangeBus();
    server = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      projects: projectsApi,
      dataApi: dataApi,
      mcpApi: mcp,
      pluginApi: pluginApi,
      securityAuditApi: securityAudit,
      pushApi: push,
      domainChanges: domainChanges,
      allowedOrigins: const {'http://localhost:8080'},
    );
    final port = await server.start();
    base = 'http://127.0.0.1:$port';
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await domainChanges.close();
    await backend.dispose();
  });

  test('allows CORS preflight only for configured origins', () async {
    Future<String?> originHeader(HttpClient client, String origin) async {
      final request = await client.openUrl(
        'OPTIONS',
        Uri.parse('$base/api/v1/settings'),
      );
      request.headers
        ..set('Origin', origin)
        ..set('Access-Control-Request-Method', 'GET')
        ..set('Access-Control-Request-Headers', 'authorization');
      final response = await request.close();
      await response.drain<void>();
      return response.headers.value('access-control-allow-origin');
    }

    expect(await originHeader(client, 'http://localhost:8080'), isNotNull);
    expect(await originHeader(client, 'http://evil.test'), isNull);
  });

  test('CORS allows client identity headers', () async {
    final request = await client.openUrl(
      'OPTIONS',
      Uri.parse('$base/api/v1/chats'),
    );
    request.headers
      ..set('Origin', 'http://localhost:8080')
      ..set('Access-Control-Request-Method', 'GET')
      ..set('Access-Control-Request-Headers', 'x-client-session, x-client-id');
    final response = await request.close();
    final allowed = response.headers.value('access-control-allow-headers');
    expect(allowed, contains('x-client-session'));
    expect(allowed, contains('x-client-id'));
    await response.drain<void>();
  });

  test('client probe checks the token without creating a session', () async {
    final registry = ClientSessionRegistry(
      sweepInterval: const Duration(hours: 1),
    );
    final probeServer = ApiServer(
      backend,
      _token,
      port: 0,
      clientSessions: registry,
    );
    final port = await probeServer.start();
    addTearDown(probeServer.stop);
    final base = 'http://127.0.0.1:$port';

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/client/probe',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    expect(jsonDecode(body), containsPair('protocol', 1));
    // Probe не должен появляться в списке клиентов и тратить TTL.
    expect(registry.list(), isEmpty);
  });

  test('monitor handshake is read-only and never becomes presence', () async {
    final (status, body) = await _request(
      client,
      base,
      'POST',
      '/api/v1/client/handshake',
      token: _token,
      headers: {'x-client-id': 'tablet-install'},
      body: {'protocol': 1, 'mode': 'monitor'},
    );
    expect(status, HttpStatus.ok);
    final handshake = jsonDecode(body) as Map;
    expect(handshake['mode'], 'monitor');
    expect(handshake['supportsMonitor'], isTrue);
    final session = handshake['sessionId'] as String;

    // Присутствие монитора не делает его активным и не открывает чат.
    final (presenceStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/client/session',
      token: _token,
      session: session,
      body: {
        'focused': true,
        'activeChatId': 'c1',
        'visibility': 'foreground',
        'presenceRevision': 1,
      },
    );
    expect(presenceStatus, HttpStatus.ok);

    final (listStatus, listBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/client/sessions',
      token: _token,
      session: session,
    );
    expect(listStatus, HttpStatus.ok);
    final list = jsonDecode(listBody) as Map;
    final current = (list['sessions'] as List).cast<Map>().firstWhere(
      (item) => item['current'] == true,
    );
    expect(current['mode'], 'monitor');
    expect(current['active'], isFalse);
    expect(current['activeChatId'], isNull);
    expect(current['attention'], isFalse);

    // Изменение общих данных отклоняется до маршрута.
    final (mutationStatus, mutationBody) = await _request(
      client,
      base,
      'POST',
      '/api/v1/data/settings/reset',
      token: _token,
      session: session,
      body: const {},
    );
    expect(mutationStatus, HttpStatus.forbidden);
    expect(
      ((jsonDecode(mutationBody) as Map)['error'] as Map)['code'],
      'monitor_read_only',
    );

    // Чтение остаётся доступным.
    final (readStatus, _) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats',
      token: _token,
      session: session,
    );
    expect(readStatus, HttpStatus.ok);
  });

  test('validates data cleanup parameters', () async {
    final (badStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/data/history/clear',
      token: _token,
      body: {'olderThanDays': 0.5},
    );
    expect(badStatus, HttpStatus.badRequest);
    expect(dataApi.clearCalls, 0);

    final (okStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/data/history/clear',
      token: _token,
      body: {'olderThanDays': 30},
    );
    expect(okStatus, HttpStatus.ok);
    expect(dataApi.lastDays, 30);

    final (usageStatus, usageBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/data/usage',
      token: _token,
    );
    expect(usageStatus, HttpStatus.ok);
    expect(jsonDecode(usageBody), containsPair('scheduledTasks', 1));
  });

  test('health is open and reports ok', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/health',
    );

    expect(status, HttpStatus.ok);
    expect(jsonDecode(body), containsPair('ok', true));
  });

  test('serves web without token and keeps API protected', () async {
    final temp = Directory.systemTemp.createTempSync('pw_api_web_');
    addTearDown(() => temp.deleteSync(recursive: true));
    File(p.join(temp.path, 'index.html')).writeAsStringSync('<html>web</html>');
    final webServer = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      web: StaticWeb.open(temp.path),
    );
    final webPort = await webServer.start();
    final webClient = HttpClient();
    addTearDown(() async {
      webClient.close(force: true);
      await webServer.stop();
    });
    final webBase = 'http://127.0.0.1:$webPort';

    expect((await _request(webClient, webBase, 'GET', '/')).$1, HttpStatus.ok);
    expect(
      (await _request(webClient, webBase, 'GET', '/a/x/chats')).$1,
      HttpStatus.ok,
    );
    expect(
      (await _request(webClient, webBase, 'GET', '/api/v1/health')).$1,
      HttpStatus.ok,
    );
    expect(
      (await _request(webClient, webBase, 'GET', '/api/v1/chats')).$1,
      HttpStatus.unauthorized,
    );
  });

  test('rate limits requests and returns Retry-After', () async {
    final limitedBackend = _FakeBackend();
    final limited = ApiServer(
      limitedBackend,
      _token,
      port: 0,
      requireSession: false,
      rateLimiter: ApiRateLimiter(
        maxRequests: 2,
        window: const Duration(minutes: 1),
      ),
    );
    final port = await limited.start();
    final limitedClient = HttpClient();
    addTearDown(() async {
      limitedClient.close(force: true);
      await limited.stop();
      await limitedBackend.dispose();
    });
    final limitedBase = 'http://127.0.0.1:$port';

    for (var attempt = 0; attempt < 2; attempt++) {
      expect(
        (await _request(
          limitedClient,
          limitedBase,
          'GET',
          '/api/v1/health',
        )).$1,
        HttpStatus.ok,
        reason: 'attempt $attempt must pass before the limit is exhausted',
      );
    }

    final request = await limitedClient.getUrl(
      Uri.parse('$limitedBase/api/v1/health'),
    );
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, HttpStatus.tooManyRequests);
    expect(response.headers.value(HttpHeaders.retryAfterHeader), isNotNull);
  });

  test('rejects requests above the concurrency limit', () async {
    backend
      ..chatsStarted = Completer<void>()
      ..chatsGate = Completer<void>();
    final limited = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      maxConcurrentRequests: 1,
      requestTimeout: const Duration(seconds: 10),
    );
    final port = await limited.start();
    final limitedClient = HttpClient();
    addTearDown(() async {
      if (!backend.chatsGate!.isCompleted) backend.chatsGate!.complete();
      limitedClient.close(force: true);
      await limited.stop();
    });
    final limitedBase = 'http://127.0.0.1:$port';

    final first = _request(
      limitedClient,
      limitedBase,
      'GET',
      '/api/v1/chats',
      token: _token,
    );
    await backend.chatsStarted!.future;

    final (busyStatus, busyBody) = await _request(
      limitedClient,
      limitedBase,
      'GET',
      '/api/v1/chats',
      token: _token,
    );
    expect(busyStatus, HttpStatus.serviceUnavailable);
    expect(busyBody, contains('server_busy'));

    backend.chatsGate!.complete();
    expect((await first).$1, HttpStatus.ok);
  });

  test('returns 504 when the backend does not finish in time', () async {
    backend
      ..chatsStarted = Completer<void>()
      ..chatsGate = Completer<void>();
    final limited = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      requestTimeout: const Duration(milliseconds: 50),
    );
    final port = await limited.start();
    final limitedClient = HttpClient();
    addTearDown(() async {
      if (!backend.chatsGate!.isCompleted) backend.chatsGate!.complete();
      limitedClient.close(force: true);
      await limited.stop();
    });

    final (status, body) = await _request(
      limitedClient,
      'http://127.0.0.1:$port',
      'GET',
      '/api/v1/chats',
      token: _token,
    );

    expect(status, HttpStatus.gatewayTimeout);
    expect(body, contains('request_timeout'));
  });

  test('does not expose internal error details', () async {
    backend.chatsError = StateError('secret /home/user/.ssh/config');

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats',
      token: _token,
    );

    expect(status, HttpStatus.internalServerError);
    expect(body, contains('internal server error'));
    expect(body, isNot(contains('/home/user')));
    expect(body, isNot(contains('ssh')));
  });

  test('reads and revises project memory through the API', () async {
    final (emptyStatus, emptyBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/projects/p1/memory',
      token: _token,
    );
    expect(emptyStatus, HttpStatus.ok);
    expect(jsonDecode(emptyBody), containsPair('memory', null));

    final (status, body) = await _request(
      client,
      base,
      'POST',
      '/api/v1/projects/p1/memory',
      token: _token,
      body: {'instruction': 'add the build command'},
    );
    expect(status, HttpStatus.ok);
    final memory = (jsonDecode(body) as Map)['memory'] as Map;
    expect(memory['summary'], contains('pnpm'));
    expect(projectsApi.instruction, 'add the build command');

    final (badStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/projects/p1/memory',
      token: _token,
      body: {'instruction': '   '},
    );
    expect(badStatus, HttpStatus.badRequest);
  });

  test(
    'looks up a project and searches mentions without client limits',
    () async {
      final now = DateTime.utc(2026, 11, 19);
      projectsApi
        ..found = Project(
          id: 'p1',
          hostId: 'local',
          name: 'app',
          workspace: '/work/app',
          workspaceKey: '/work/app',
          createdAt: now,
          updatedAt: now,
        )
        ..entries = const [
          WorkspaceEntry(path: 'src/app.dart', isDirectory: false),
          WorkspaceEntry(path: 'lib/features', isDirectory: true),
        ];

      final (lookupStatus, lookupBody) = await _request(
        client,
        base,
        'GET',
        '/api/v1/projects/lookup?hostId=local&workspace=%2Fwork%2Fapp',
        token: _token,
      );
      expect(lookupStatus, HttpStatus.ok);
      expect(((jsonDecode(lookupBody) as Map)['project'] as Map)['id'], 'p1');

      final (mentionsStatus, mentionsBody) = await _request(
        client,
        base,
        'GET',
        '/api/v1/projects/p1/mentions?q=rdm&depth=100000&limit=1',
        token: _token,
      );
      expect(mentionsStatus, HttpStatus.ok);
      final entries = (jsonDecode(mentionsBody) as Map)['entries'] as List;
      expect(entries, hasLength(2));
      expect((entries.first as Map)['path'], 'src/app.dart');
    },
  );

  test('searches chats and messages through the API', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/search?q=alpha&scope=project&projectId=p1&limit=5',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final hits = (jsonDecode(body) as Map)['hits'] as List;
    expect(hits, hasLength(1));
    expect(hits.single['kind'], 'message');
    expect(hits.single['chatId'], 'c1');
    expect(backend.searchQueries.single.text, 'alpha');
    expect(backend.searchQueries.single.scope, SearchScope.project);
    expect(backend.searchQueries.single.projectId, 'p1');
    expect(backend.searchQueries.single.limit, 5);
  });

  test('protected endpoints require a bearer token', () async {
    final (status, body) = await _request(client, base, 'GET', '/api/v1/chats');

    expect(status, HttpStatus.unauthorized);
    expect(jsonDecode(body), contains('error'));
  });

  test('wrong token is rejected', () async {
    final (status, _) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats',
      token: 'wrong',
    );

    expect(status, HttpStatus.unauthorized);
  });

  test('lists main chats', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final chats = (jsonDecode(body) as Map)['chats'] as List;
    expect(chats, hasLength(1));
    expect(chats.single['title'], 'Test chat');
    expect(chats.single['lastReadSeq'], 0);
    expect(chats.single['lastMessageSeq'], 3);
    expect(chats.single['unreadCount'], 2);
    expect(chats.single['readRevision'], 0);
  });

  test('returns the attention snapshot and dismisses one chat', () async {
    backend.attentionValue = AttentionSnapshot(
      revision: 3,
      unreadTotal: 5,
      items: [
        ChatAttention(
          chatId: 'c1',
          hostId: 'local',
          title: 'Test chat',
          reasons: const {ChatAttentionReason.unread},
          approvals: const [],
          questions: const [],
          editFileChanges: const [],
          unreadCount: 2,
          lastReadSeq: 1,
          lastMessageSeq: 3,
          running: false,
          updatedAt: DateTime(2026, 11, 27, 12),
        ),
      ],
    );

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/attention',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final snapshot = jsonDecode(body) as Map;
    expect(snapshot['revision'], 3);
    // Сумма для бейджа не зависит от состава items: она включает отложенные.
    expect(snapshot['unreadTotal'], 5);
    final items = snapshot['items'] as List;
    expect(items, hasLength(1));
    expect(items.single['chatId'], 'c1');
    expect(items.single['reasons'], ['unread']);
    expect(items.single['unreadCount'], 2);

    final (deleteStatus, _) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/attention/c1',
      token: _token,
    );
    expect(deleteStatus, HttpStatus.noContent);
    expect(backend.dismissedAttention, ['c1']);
  });

  test('snoozes and unsnoozes a chat through the attention routes', () async {
    final until = DateTime.utc(2026, 11, 28, 9);
    final (status, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/attention/c1/snooze',
      token: _token,
      body: {'until': until.toIso8601String()},
    );
    expect(status, HttpStatus.noContent);
    expect(backend.snoozed, [('c1', until)]);

    final (deleteStatus, _) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/attention/c1/snooze',
      token: _token,
    );
    expect(deleteStatus, HttpStatus.noContent);
    expect(backend.unsnoozed, ['c1']);
  });

  test('rejects a snooze without a valid deadline', () async {
    final (status, body) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/attention/c1/snooze',
      token: _token,
      body: {'until': 'tomorrow'},
    );
    expect(status, HttpStatus.badRequest);
    final error = (jsonDecode(body) as Map)['error'] as Map;
    expect(error['code'], 'bad_field');
    expect(backend.snoozed, isEmpty);
  });

  test('treats a snooze deadline without a zone as UTC', () async {
    final (status, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/attention/c1/snooze',
      token: _token,
      body: {'until': '2026-11-28T09:00:00'},
    );
    expect(status, HttpStatus.noContent);
    expect(backend.snoozed, [('c1', DateTime.utc(2026, 11, 28, 9))]);
  });

  test('the attention snapshot includes snoozed chats', () async {
    backend.attentionValue = AttentionSnapshot(
      revision: 5,
      items: const [],
      snoozed: [
        ChatSnooze(
          chatId: 'c1',
          until: DateTime.utc(2026, 11, 28, 9),
          revision: 2,
        ),
      ],
    );

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/attention',
      token: _token,
    );
    expect(status, HttpStatus.ok);
    final snapshot = jsonDecode(body) as Map;
    expect(snapshot['items'], isEmpty);
    final snoozed = snapshot['snoozed'] as List;
    expect(snoozed.single['chatId'], 'c1');
    expect(snoozed.single['until'], '2026-11-28T09:00:00.000Z');
    expect(snoozed.single['revision'], 2);
  });

  test(
    'pauses and resumes notifications through the attention route',
    () async {
      final until = DateTime.utc(2026, 11, 28, 9);
      final (status, _) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/attention/pause',
        token: _token,
        body: {'until': until.toIso8601String(), 'reason': 'meeting'},
      );
      expect(status, HttpStatus.noContent);
      expect(backend.paused, [(until, NotificationPauseReason.meeting)]);

      final (deleteStatus, _) = await _request(
        client,
        base,
        'DELETE',
        '/api/v1/attention/pause',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(backend.resumed, 1);
    },
  );

  test('rejects a pause with an unknown reason', () async {
    final (status, body) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/attention/pause',
      token: _token,
      body: {'until': '2026-11-28T09:00:00Z', 'reason': 'silent'},
    );
    expect(status, HttpStatus.badRequest);
    final error = (jsonDecode(body) as Map)['error'] as Map;
    expect(error['code'], 'bad_field');
    expect(backend.paused, isEmpty);
  });

  test('the attention snapshot includes the shared pause', () async {
    backend.attentionValue = AttentionSnapshot(
      revision: 6,
      items: const [],
      pause: NotificationPause(
        until: DateTime.utc(2026, 11, 28, 9),
        reason: NotificationPauseReason.overnight,
        revision: 3,
      ),
    );

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/attention',
      token: _token,
    );
    expect(status, HttpStatus.ok);
    final snapshot = jsonDecode(body) as Map;
    final pause = snapshot['pause'] as Map;
    expect(pause['until'], '2026-11-28T09:00:00.000Z');
    expect(pause['reason'], 'overnight');
    expect(pause['revision'], 3);
  });

  test('streams an answer draft change over SSE', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emitInteractionDraft(
      const InteractionDraftChange(
        kind: InteractionDraftKind.question,
        cardId: 'q1',
        chatId: 'c1',
        draft: InteractionDraft(
          text: 'draft from the phone',
          revision: 2,
          authorDeviceName: 'iPhone',
        ),
      ),
    );

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: questionDraftChanged');
    final json = jsonDecode(data!.replaceFirst('data: ', '')) as Map;
    expect(json['chatId'], 'c1');
    expect(json['questionId'], 'q1');
    final draft = json['draft'] as Map;
    expect(draft['text'], 'draft from the phone');
    expect(draft['revision'], 2);
    expect(draft['authorName'], 'iPhone');
  });

  test('streams the pause digest over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emitPauseDigest(
      const AttentionDigest(
        items: [
          AttentionDigestItem(
            chatId: 'c1',
            hostId: 'local',
            title: 'Chat',
            unreadMessages: 2,
          ),
        ],
      ),
    );

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: notificationDigestDue');
    final digest = jsonDecode(data!.replaceFirst('data: ', '')) as Map;
    expect(digest['newMessages'], 2);
    expect((digest['items'] as List).single['chatId'], 'c1');
  });

  test('streams the pause digest to a chat-filtered stream', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emitPauseDigest(
      const AttentionDigest(
        items: [
          AttentionDigestItem(
            chatId: 'c1',
            hostId: 'local',
            title: 'Chat',
            unreadMessages: 1,
          ),
        ],
      ),
    );

    String? event;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current;
        break;
      }
    }
    await lines.cancel();
    expect(event, 'event: notificationDigestDue');
  });

  test('returns the attention digest', () async {
    backend.digestValue = const AttentionDigest(
      items: [
        AttentionDigestItem(
          chatId: 'c1',
          hostId: 'local',
          title: 'Test chat',
          unreadMessages: 4,
          finishedTurns: 2,
          approvals: 1,
          problems: 1,
        ),
      ],
    );

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/attention/digest',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final digest = jsonDecode(body) as Map;
    expect(digest['newMessages'], 4);
    expect(digest['finishedTurns'], 2);
    expect(digest['approvals'], 1);
    expect(digest['problems'], 1);
    final items = digest['items'] as List;
    expect(items, hasLength(1));
    expect(items.single['chatId'], 'c1');
    expect(items.single['unreadMessages'], 4);
  });

  test('streams attention changes over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emitAttention(const AttentionSnapshot(revision: 4, items: []));

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: chatStatusChanged');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['revision'], 4);
  });

  test('streams attention due reminders over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emitDue('c1');

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: attentionDue');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['chatId'], 'c1');
  });

  test('marks a chat read and streams the new cursor', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    final (status, body) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/chats/c1/read',
      token: _token,
      body: {'seq': 2},
    );

    expect(status, HttpStatus.ok);
    final chat = jsonDecode(body) as Map;
    expect(chat['lastReadSeq'], 2);
    expect(chat['lastMessageSeq'], 3);
    expect(chat['unreadCount'], 0);
    expect(chat['readRevision'], 1);
    expect(backend.lastReadSeq, 2);

    String? event;
    Map<String, dynamic>? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current.replaceFirst('event:', '').trim();
      } else if (lines.current.startsWith('data:') && event != null) {
        data = Map<String, dynamic>.from(
          jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
        );
        if (event == 'chatReadChanged') break;
      }
    }
    await lines.cancel();

    expect(event, 'chatReadChanged');
    expect(data, containsPair('chatId', 'c1'));
    expect(data, containsPair('lastReadSeq', 2));
    expect(data, containsPair('unreadCount', 0));
    expect(data, containsPair('readRevision', 1));
  });

  test('rejects an invalid read cursor', () async {
    for (final seq in [-1, 'two']) {
      final (status, body) = await _request(
        client,
        base,
        'PUT',
        '/api/v1/chats/c1/read',
        token: _token,
        body: {'seq': seq},
      );
      expect(status, HttpStatus.badRequest);
      expect((jsonDecode(body) as Map)['error']['code'], 'bad_seq');
    }
  });

  test('lists hosts and creates a chat', () async {
    final (hostsStatus, hostsBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/hosts',
      token: _token,
    );
    final (createStatus, createBody) = await _request(
      client,
      base,
      'POST',
      '/api/v1/chats',
      token: _token,
      body: {'hostId': 'local'},
    );

    expect(hostsStatus, HttpStatus.ok);
    final host =
        ((jsonDecode(hostsBody) as Map)['hosts'] as List).single as Map;
    expect(host['systemLabel'], 'Ubuntu 24.04.1 LTS');
    expect(createStatus, HttpStatus.created);
    expect((jsonDecode(createBody) as Map)['hostId'], 'local');
  });

  test('serializes host timestamps as UTC', () async {
    final source = (await backend.hosts()).single;
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/hosts',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final host = ((jsonDecode(body) as Map)['hosts'] as List).single as Map;
    for (final key in ['createdAt', 'updatedAt', 'lastCheckAt']) {
      expect(host[key], endsWith('Z'), reason: key);
    }
    expect(
      DateTime.parse(host['createdAt'] as String)
          .isAtSameMomentAs(source.createdAt),
      isTrue,
    );
    expect(
      DateTime.parse(host['lastCheckAt'] as String)
          .isAtSameMomentAs(source.lastCheckAt!),
      isTrue,
    );
  });

  test('serializes chat and message timestamps as UTC', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    final chat = json['chat'] as Map;
    final messages = json['messages'] as List;
    expect(chat['createdAt'], endsWith('Z'));
    expect(chat['updatedAt'], endsWith('Z'));
    expect((messages.single as Map)['createdAt'], endsWith('Z'));
  });

  test('returns MCP servers and states', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/mcp',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    final server = (json['servers'] as List).single as Map;
    final state = (json['states'] as Map)['mcp-1'] as Map;
    expect(server['id'], 'mcp-1');
    expect(server['createdAt'], endsWith('Z'));
    expect(state['status'], 'connected');
    expect((state['tools'] as List).single['name'], 'search');
  });

  test('saves, restarts and deletes an MCP server', () async {
    final server = {
      'name': 'Docs',
      'transport': 'stdio',
      'source': 'user',
      'command': 'npx',
      'args': ['-y', 'docs'],
      'enabled': true,
    };
    final (saveStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/mcp/servers/mcp-1',
      token: _token,
      body: server,
    );
    final (restartStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/mcp/servers/mcp-1/restart',
      token: _token,
    );
    final (toolsStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/mcp/servers/mcp-1/tools/refresh',
      token: _token,
    );
    final (deleteStatus, _) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/mcp/servers/mcp-1',
      token: _token,
    );

    expect(saveStatus, HttpStatus.noContent);
    expect(restartStatus, HttpStatus.noContent);
    expect(toolsStatus, HttpStatus.noContent);
    expect(deleteStatus, HttpStatus.noContent);
    expect(mcp.saved?.name, 'Docs');
    expect(mcp.restarted, 'mcp-1');
    expect(mcp.refreshed, 'mcp-1');
    expect(mcp.deleted, 'mcp-1');
  });

  test('imports and exports MCP config', () async {
    const raw = '{"mcpServers":{}}';
    final (importStatus, importBody) = await _request(
      client,
      base,
      'POST',
      '/api/v1/mcp/import',
      token: _token,
      body: {'text': raw, 'sourcePath': '/tmp/mcp.json'},
    );
    final (exportStatus, exportBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/mcp/export',
      token: _token,
    );

    expect(importStatus, HttpStatus.ok);
    expect((jsonDecode(importBody) as Map)['status'], 'imported');
    expect(mcp.importedText, raw);
    expect(mcp.importedFrom, '/tmp/mcp.json');
    expect(exportStatus, HttpStatus.ok);
    expect((jsonDecode(exportBody) as Map)['text'], '{"mcpServers":{}}');
  });

  test('returns plugin cores and enabled state', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/plugins',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    expect((json['plugins'] as List), hasLength(2));
    expect(json['enabled'], ['first']);
  });

  test('returns plugin dependencies and updates enabled state', () async {
    final (missingStatus, missingBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/plugins/second/missing-dependencies',
      token: _token,
    );
    final (dependentsStatus, dependentsBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/plugins/first/dependents',
      token: _token,
    );
    final (setStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/plugins/enabled',
      token: _token,
      body: {
        'ids': ['first', 'second'],
        'enabled': false,
      },
    );

    expect(missingStatus, HttpStatus.ok);
    expect((jsonDecode(missingBody) as Map)['ids'], ['first']);
    expect(dependentsStatus, HttpStatus.ok);
    expect((jsonDecode(dependentsBody) as Map)['ids'], ['second']);
    expect(setStatus, HttpStatus.noContent);
    expect(pluginApi.lastIds, {'first', 'second'});
    expect(pluginApi.lastEnabled, isFalse);
  });

  test('rejects plugin changes while the agent is running', () async {
    pluginApi.busy = true;

    final (status, body) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/plugins/enabled',
      token: _token,
      body: {
        'ids': ['first'],
        'enabled': false,
      },
    );

    expect(status, HttpStatus.conflict);
    expect((jsonDecode(body) as Map)['error']['code'], 'agent_busy');
    expect(pluginApi.lastIds, isNull);
  });

  test('reads and writes plugin settings', () async {
    final (readStatus, readBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/plugins/first/settings',
      token: _token,
    );
    final (writeStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/plugins/first/settings',
      token: _token,
      body: {
        'value': {'commands': []},
      },
    );

    expect(readStatus, HttpStatus.ok);
    expect((jsonDecode(readBody) as Map)['version'], 1);
    expect(writeStatus, HttpStatus.noContent);
    expect(pluginApi.savedSettings, {'commands': []});
  });

  test('returns a server-side security report', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/security/audit',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    expect(json['status'], 'baseline');
    expect(json['mode'], 'headless');
    expect(json['generatedAt'], endsWith('Z'));
    expect((json['findings'] as List).single['code'], 'headlessApi');
    expect(securityAudit.mode, SecurityRunMode.headless);
  });

  test('reads and saves push settings', () async {
    final (getStatus, getBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/push',
      token: _token,
    );
    final (putStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/push',
      token: _token,
      body: {
        'enabled': true,
        'relayUrl': 'https://relay.test',
        'token': 'relay-token',
      },
    );
    final (testStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/push/test',
      token: _token,
    );

    expect(getStatus, HttpStatus.ok);
    expect((jsonDecode(getBody) as Map)['hasToken'], isFalse);
    expect(putStatus, HttpStatus.noContent);
    expect(push.saved?.enabled, isTrue);
    expect(push.saved?.relayUrl, 'https://relay.test');
    expect(push.token, 'relay-token');
    expect(testStatus, HttpStatus.noContent);
    expect(push.tested, isTrue);
  });

  test('rejects a push test without configuration', () async {
    push.busy = true;

    final (status, body) = await _request(
      client,
      base,
      'POST',
      '/api/v1/push/test',
      token: _token,
    );

    expect(status, HttpStatus.conflict);
    expect((jsonDecode(body) as Map)['error']['code'], 'push_not_configured');
  });

  test('unknown chat subresources return 404', () async {
    for (final path in [
      '/api/v1/chats/missing/messages',
      '/api/v1/chats/missing/runs',
      '/api/v1/chats/missing/events',
    ]) {
      final (status, _) = await _request(
        client,
        base,
        'GET',
        path,
        token: _token,
      );
      expect(status, HttpStatus.notFound, reason: path);
    }
  });

  test('unknown host is rejected when creating a chat', () async {
    final (status, body) = await _request(
      client,
      base,
      'POST',
      '/api/v1/chats',
      token: _token,
      body: {'hostId': 'missing'},
    );

    expect(status, HttpStatus.notFound);
    expect((jsonDecode(body) as Map)['error'], contains('code'));
  });

  test('upserts a chat by id', () async {
    final (status, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/chats/new-chat',
      token: _token,
      body: {
        'hostId': 'local',
        'title': 'New chat',
        'policyMode': 'ask',
        'createdAt': '2026-11-11T00:00:00Z',
        'updatedAt': '2026-11-11T00:00:00Z',
      },
    );

    expect(status, HttpStatus.noContent);
    expect(backend.savedChatId, 'new-chat');
    expect(backend.savedChatTitle, 'New chat');
  });

  test('updates chat model, policy and workspace', () async {
    final (status, _) = await _request(
      client,
      base,
      'PATCH',
      '/api/v1/chats/c1',
      token: _token,
      body: {
        'title': 'Renamed',
        'model': 'model/x',
        'policyMode': 'yolo',
        'workspace': '/work',
        'workspaceSpecified': true,
      },
    );

    expect(status, HttpStatus.noContent);
    expect(backend.updatedTitle, 'Renamed');
    expect(backend.updatedModel, 'model/x');
    expect(backend.updatedPolicy, PolicyMode.yolo);
    expect(backend.updatedWorkspace, '/work');
  });

  test('chat state endpoints report unsupported without ChatApi', () async {
    for (final path in [
      '/api/v1/settings',
      '/api/v1/models',
      '/api/v1/chats/c1/usage',
      '/api/v1/chats/c1/project',
    ]) {
      final (status, _) = await _request(
        client,
        base,
        'GET',
        path,
        token: _token,
      );
      expect(status, HttpStatus.notImplemented, reason: path);
    }
  });

  test('session endpoints report unsupported without ChatApi', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1/session',
      token: _token,
    );

    expect(status, HttpStatus.notImplemented);
    expect((jsonDecode(body) as Map)['error'], contains('code'));
  });

  test('returns chat journal and pending cards', () async {
    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1',
      token: _token,
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    expect((json['messages'] as List).single['text'], 'hello');
    expect((json['approvals'] as List).single['id'], 'a1');
    expect((json['questions'] as List).single['text'], 'continue?');
  });

  test(
    'accepts a message and forwards sendNow, kind and clientMessageId',
    () async {
      final (status, _) = await _request(
        client,
        base,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        body: {'text': 'do it', 'sendNow': true, 'clientMessageId': 'client-1'},
      );
      final (queued, _) = await _request(
        client,
        base,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        body: {'text': 'later', 'kind': 'queue'},
      );

      expect(status, HttpStatus.accepted);
      expect(queued, HttpStatus.accepted);
      expect(backend.sent, [('c1', 'do it', true), ('c1', 'later', false)]);
      expect(backend.clientMessageIds, ['client-1', null]);
      expect(backend.sentKinds, [
        QueuedPromptKind.steer,
        QueuedPromptKind.queue,
      ]);
    },
  );

  test('resolves approvals with the requested scope', () async {
    final (status, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/approvals/a1/decision',
      token: _token,
      body: {'action': 'allowTurn'},
    );

    expect(status, HttpStatus.noContent);
    expect(backend.decisions, [ApprovalAction.allowTurn]);
  });

  test('a destructive approval without a session has no policy', () async {
    backend.emit(
      const ApprovalRequest(
        id: 'a-destructive-anonymous',
        chatId: 'c1',
        toolName: 'run_command',
        summary: 'rm -rf build',
        reason: 'ask',
        risk: ApprovalRisk.destructive,
      ),
    );

    final (approvedStatus, approvedBody) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/approvals/a-destructive-anonymous/decision',
      token: _token,
      body: {'action': 'allowOnce'},
    );
    expect(approvedStatus, HttpStatus.forbidden);
    final error = (jsonDecode(approvedBody) as Map)['error'] as Map;
    expect(error['code'], 'approval_policy_forbidden');
    expect(backend.decisions, isEmpty);

    // Отказ не требует политики: опасное действие можно остановить с любого
    // экрана, который умеет показывать решения.
    final (deniedStatus, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/approvals/a-destructive-anonymous/decision',
      token: _token,
      body: {'action': 'deny'},
    );
    expect(deniedStatus, HttpStatus.noContent);
    expect(backend.decisions, [ApprovalAction.deny]);
  });

  test('an agent without a risk registry refuses approval', () async {
    final limited = ApiServer(
      _NoLookupBackend(),
      _token,
      port: 0,
      requireSession: false,
    );
    final port = await limited.start();
    addTearDown(limited.stop);
    final (status, body) = await _request(
      client,
      'http://127.0.0.1:$port',
      'PUT',
      '/api/v1/approvals/a1/decision',
      token: _token,
      body: {'action': 'allowOnce'},
    );

    // Без риска нельзя понять, опасно ли действие: пропускать решение молча
    // нельзя, иначе проверка доверия отключается вместе с необязательным
    // интерфейсом.
    expect(status, HttpStatus.serviceUnavailable);
    final error = (jsonDecode(body) as Map)['error'] as Map;
    expect(error['code'], 'approval_risk_unavailable');
  });

  test('exposes messages and runs as subresources', () async {
    final (messagesStatus, messagesBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1/messages',
      token: _token,
    );
    final (runsStatus, runsBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1/runs',
      token: _token,
    );

    expect(messagesStatus, HttpStatus.ok);
    expect((jsonDecode(messagesBody) as Map)['messages'], hasLength(1));
    expect(runsStatus, HttpStatus.ok);
    expect((jsonDecode(runsBody) as Map)['runs'], isEmpty);
  });

  test('reports pending scheduled tasks and passes the fork choice', () async {
    backend.pendingTasks = 2;
    final (countStatus, countBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1/scheduled-tasks?untilMessageId=a1',
      token: _token,
    );
    expect(countStatus, HttpStatus.ok);
    expect((jsonDecode(countBody) as Map)['count'], 2);
    // Счётчик обязан знать линию форка: ниже неё задачи не переносятся.
    expect(backend.countsUntilMessageId, 'a1');

    final (forkStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/chats/c1/forks',
      token: _token,
      body: {'title': 'copy', 'untilMessageId': 'a1', 'copyPendingTasks': true},
    );
    expect(forkStatus, HttpStatus.created);
    expect(backend.copiedPendingTasks, isTrue);
    expect(backend.forkedUntilMessageId, 'a1');
  });

  test('creates and lists side chats from a message', () async {
    final (createStatus, createBody) = await _request(
      client,
      base,
      'POST',
      '/api/v1/chats/c1/side-chats',
      token: _token,
      body: {'messageId': 'a1', 'title': 'Why this file?'},
    );
    expect(createStatus, HttpStatus.created);
    expect(backend.sideChatMessageId, 'a1');
    expect(backend.sideChatTitle, 'Why this file?');
    final created = jsonDecode(createBody) as Map;
    expect(created['kind'], 'side');
    expect(created['originMessageId'], 'a1');
    expect(created['parentChatId'], 'c1');

    final (listStatus, listBody) = await _request(
      client,
      base,
      'GET',
      '/api/v1/chats/c1/side-chats',
      token: _token,
    );
    expect(listStatus, HttpStatus.ok);
    final chats = (jsonDecode(listBody) as Map)['chats'] as List;
    expect(chats, hasLength(1));
    expect((chats.single as Map)['originMessageId'], 'a1');
  });

  test('uses resources for presence and stopping a turn', () async {
    final (presence, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/chats/c1/presence',
      token: _token,
    );
    final (turn, _) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/chats/c1/turn',
      token: _token,
    );

    expect(presence, HttpStatus.noContent);
    expect(turn, HttpStatus.noContent);
    expect(backend.opened, 1);
    expect(backend.stopped, 1);
  });

  test('answers questions and resolves edit changes', () async {
    final (answer, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/questions/q1/answer',
      token: _token,
      body: {'answer': 'yes'},
    );
    final (choice, _) = await _request(
      client,
      base,
      'PUT',
      '/api/v1/edit-file-changes/e1/decision',
      token: _token,
      body: {'choice': 'cancel'},
    );

    expect(answer, HttpStatus.noContent);
    expect(choice, HttpStatus.noContent);
    expect(backend.answers, ['yes']);
    expect(backend.choices, [EditFileChangesChoice.cancel]);
  });

  test('streams more than one event on the same connection', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend
      ..emit(const AgentTurnStarted('c1'))
      ..emit(
        const ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );

    final data = <String>[];
    while (await lines.moveNext()) {
      if (lines.current.startsWith('data:')) data.add(lines.current);
      if (data.length == 2) break;
    }
    await lines.cancel();
    expect(data, hasLength(2));
  });

  test('queue mutations require item id and expected revision', () async {
    final queueSession = _FakeQueueSession();
    final queueServer = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      chat: _FakeQueueChatApi(queueSession),
    );
    final port = await queueServer.start();
    addTearDown(queueServer.stop);
    final queueBase = 'http://127.0.0.1:$port';

    final (snapshotStatus, snapshotBody) = await _request(
      client,
      queueBase,
      'GET',
      '/api/v1/chats/c1/session',
      token: _token,
    );
    expect(snapshotStatus, HttpStatus.ok);
    final snapshot = jsonDecode(snapshotBody) as Map;
    expect(snapshot['queueRevision'], 3);
    expect(
      [for (final item in snapshot['queue'] as List) item['id']],
      ['q1', 'q2', 'q3'],
    );

    final (staleStatus, staleBody) = await _request(
      client,
      queueBase,
      'PATCH',
      '/api/v1/chats/c1/queue/q3',
      token: _token,
      body: {'position': 0, 'expectedRevision': 2},
    );
    expect(staleStatus, HttpStatus.conflict);
    expect((jsonDecode(staleBody) as Map)['error']['code'], 'queue_conflict');
    expect(
      [for (final item in queueSession.items) item.id],
      ['q1', 'q2', 'q3'],
    );

    final (missingStatus, _) = await _request(
      client,
      queueBase,
      'PATCH',
      '/api/v1/chats/c1/queue/missing',
      token: _token,
      body: {'position': 0, 'expectedRevision': 3},
    );
    expect(missingStatus, HttpStatus.conflict);

    final (promoteStatus, _) = await _request(
      client,
      queueBase,
      'PATCH',
      '/api/v1/chats/c1/queue/q3',
      token: _token,
      body: {'position': 0, 'expectedRevision': 3},
    );
    expect(promoteStatus, HttpStatus.noContent);
    expect(
      [for (final item in queueSession.items) item.id],
      ['q3', 'q1', 'q2'],
    );
    expect(queueSession.revision, 4);

    final (staleDeleteStatus, _) = await _request(
      client,
      queueBase,
      'DELETE',
      '/api/v1/chats/c1/queue/q1?expectedRevision=3',
      token: _token,
    );
    expect(staleDeleteStatus, HttpStatus.conflict);
    expect(queueSession.items, hasLength(3));

    final (deleteStatus, _) = await _request(
      client,
      queueBase,
      'DELETE',
      '/api/v1/chats/c1/queue/q1?expectedRevision=4',
      token: _token,
    );
    expect(deleteStatus, HttpStatus.noContent);
    expect([for (final item in queueSession.items) item.id], ['q3', 'q2']);
    expect(queueSession.revision, 5);
  });

  test('pause asks the running turn to stop at a step boundary', () async {
    final queueSession = _FakeQueueSession()..running = true;
    final queueServer = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      chat: _FakeQueueChatApi(queueSession),
    );
    final port = await queueServer.start();
    addTearDown(queueServer.stop);
    final queueBase = 'http://127.0.0.1:$port';

    final (status, body) = await _request(
      client,
      queueBase,
      'POST',
      '/api/v1/chats/c1/turn/pause',
      token: _token,
    );

    expect(status, HttpStatus.accepted);
    final payload = jsonDecode(body) as Map;
    expect(payload['pauseRequested'], isTrue);
    // Запрос без сессии всё равно получает пользовательский origin.
    expect((payload['origin'] as Map)['actor'], 'user');
    expect(queueSession.pauseRequests, 1);
    expect(queueSession.pauseOrigins.single?.actor, ActionActor.user);
  });

  test(
    'pause without a running turn reports that nothing was requested',
    () async {
      final queueSession = _FakeQueueSession()..running = false;
      final queueServer = ApiServer(
        backend,
        _token,
        port: 0,
        requireSession: false,
        chat: _FakeQueueChatApi(queueSession),
      );
      final port = await queueServer.start();
      addTearDown(queueServer.stop);
      final queueBase = 'http://127.0.0.1:$port';

      final (status, body) = await _request(
        client,
        queueBase,
        'POST',
        '/api/v1/chats/c1/turn/pause',
        token: _token,
      );

      // Запрос принят, но паузы не будет: ответ не должен обещать обратное.
      expect(status, HttpStatus.accepted);
      expect((jsonDecode(body) as Map)['pauseRequested'], isFalse);
      expect(queueSession.pauseRequests, 1);
    },
  );

  test('queue mutation without expected revision is rejected', () async {
    final queueServer = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      chat: _FakeQueueChatApi(_FakeQueueSession()),
    );
    final port = await queueServer.start();
    addTearDown(queueServer.stop);
    final queueBase = 'http://127.0.0.1:$port';

    final (patchStatus, patchBody) = await _request(
      client,
      queueBase,
      'PATCH',
      '/api/v1/chats/c1/queue/q1',
      token: _token,
      body: {'position': 0},
    );
    expect(patchStatus, HttpStatus.badRequest);
    expect(
      (jsonDecode(patchBody) as Map)['error']['code'],
      'revision_required',
    );

    final (deleteStatus, deleteBody) = await _request(
      client,
      queueBase,
      'DELETE',
      '/api/v1/chats/c1/queue/q1',
      token: _token,
    );
    expect(deleteStatus, HttpStatus.badRequest);
    expect(
      (jsonDecode(deleteBody) as Map)['error']['code'],
      'revision_required',
    );
  });

  test('streams chatChanged and full queue snapshots', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emit(
      AgentQueueChanged('c1', [const QueuedPrompt.user('queued')], revision: 4),
    );

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    expect(event, 'event: queueChanged');
    final queue = jsonDecode(data!.replaceFirst('data: ', '')) as Map;
    expect(queue['queueRevision'], 4);
    expect((queue['items'] as List).single['text'], 'queued');

    event = null;
    data = null;
    final (status, _) = await _request(
      client,
      base,
      'PATCH',
      '/api/v1/chats/c1',
      token: _token,
      body: {'title': 'Renamed'},
    );
    expect(status, HttpStatus.noContent);
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current;
        continue;
      }
      if (lines.current.startsWith('data:')) {
        data = lines.current;
        if (event == 'event: chatChanged') break;
      }
    }
    await lines.cancel();
    expect(event, 'event: chatChanged');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['chatId'], 'c1');
  });

  test('sends stateAreaChanged before chatChanged', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    // Сохранение чата публикует область `chats` до того, как маршрут
    // запланирует `chatChanged`; окна должны получить их в этом же порядке.
    backend.onUpdateChat = () => domainChanges.publish(SharedResource.chats);
    addTearDown(() => backend.onUpdateChat = null);

    final (status, _) = await _request(
      client,
      base,
      'PATCH',
      '/api/v1/chats/c1',
      token: _token,
      body: {'title': 'Renamed'},
    );
    expect(status, HttpStatus.noContent);

    final seen = <(String, Map<String, dynamic>)>[];
    String? event;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current.replaceFirst('event:', '').trim();
      } else if (lines.current.startsWith('data:') && event != null) {
        final data = Map<String, dynamic>.from(
          jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
        );
        if (event == 'stateAreaChanged' || event == 'chatChanged') {
          seen.add((event, data));
        }
        if (seen.length == 2) break;
      }
    }
    await lines.cancel();

    expect(
      [for (final (name, _) in seen) name],
      ['stateAreaChanged', 'chatChanged'],
    );
    expect(seen.first.$2['area'], 'chats');
    expect(seen.last.$2['chatId'], 'c1');
  });

  test('streams chatDeleted after a chat is removed', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    final (status, body) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/chats/c1',
      token: _token,
    );
    expect(status, HttpStatus.ok);
    expect((jsonDecode(body) as Map)['chatIds'], ['c1']);

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event == 'event: chatDeleted' && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: chatDeleted');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['chatId'], 'c1');
  });

  test('streams chatDeleted for subagents removed with the chat', () async {
    backend.deletedChatIds = ['c1', 's1'];
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    final (status, body) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/chats/c1',
      token: _token,
    );
    expect(status, HttpStatus.ok);
    expect((jsonDecode(body) as Map)['chatIds'], ['c1', 's1']);

    final deleted = <String>[];
    String? event;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) {
        if (event == 'event: chatDeleted') {
          deleted.add(
            jsonDecode(lines.current.replaceFirst('data: ', ''))['chatId']
                as String,
          );
          if (deleted.length == 2) break;
        }
      }
    }
    await lines.cancel();
    expect(deleted, ['c1', 's1']);
  });

  test(
    'streams chatDeleted for every chat removed by history cleanup',
    () async {
      final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (status, _) = await _request(
        client,
        base,
        'POST',
        '/api/v1/data/history/clear',
        token: _token,
        body: {'olderThanDays': 30},
      );
      expect(status, HttpStatus.ok);

      String? event;
      String? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) event = lines.current;
        if (lines.current.startsWith('data:')) data = lines.current;
        if (event == 'event: chatDeleted' && data != null) break;
      }
      await lines.cancel();
      expect(event, 'event: chatDeleted');
      expect(jsonDecode(data!.replaceFirst('data: ', ''))['chatId'], 'c1');
    },
  );

  test('streams resolved cards over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend.emit(const ApprovalResolved(chatId: 'c1', requestId: 'a1'));

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: approvalResolved');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['requestId'], 'a1');
  });

  test('forwards domain state changes over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/api/v1/events'));
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    // Сервис публикует изменение сам; маршрут для этого не нужен.
    domainChanges
      ..publish(SharedResource.mcp)
      ..publish(SharedResource.plugins)
      ..publish(SharedResource.push)
      ..publish(SharedResource.data);

    final areas = <String>[];
    while (areas.length < 4 && await lines.moveNext()) {
      if (!lines.current.startsWith('data:')) continue;
      final json = jsonDecode(lines.current.replaceFirst('data: ', ''));
      areas.add('${(json as Map)['area']}');
    }
    await lines.cancel();
    expect(areas, ['mcp', 'plugins', 'push', 'data']);
  });

  test('streams agent events over SSE', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    // Первая строка подтверждает, что сервер подписался на события.
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');
    backend.emit(const AgentTurnStarted('c1'));

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: turnStarted');
    expect(jsonDecode(data!.replaceFirst('data: ', ''))['chatId'], 'c1');
  });

  test('coalesces text deltas into one SSE event', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend
      ..emit(const AgentTextDelta('c1', 'one '))
      ..emit(const AgentTextDelta('c1', 'two '))
      ..emit(const AgentTextDelta('c1', 'three'));

    String? event;
    Map<String, dynamic>? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current.replaceFirst('event:', '').trim();
      } else if (lines.current.startsWith('data:') && event != null) {
        data = Map<String, dynamic>.from(
          jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
        );
        if (event == 'textDelta') break;
      }
    }
    await lines.cancel();

    expect(event, 'textDelta');
    expect(data!['text'], 'one two three');
    expect(data['reset'], isFalse);
  });

  test('a reset discards deltas accumulated before it', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');

    backend
      ..emit(const AgentTextDelta('c1', 'old'))
      ..emit(const AgentTextDelta('c1', '', reset: true))
      ..emit(const AgentTextDelta('c1', 'new'));

    String? event;
    Map<String, dynamic>? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) {
        event = lines.current.replaceFirst('event:', '').trim();
      } else if (lines.current.startsWith('data:') && event != null) {
        data = Map<String, dynamic>.from(
          jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
        );
        if (event == 'textDelta') break;
      }
    }
    await lines.cancel();

    // «old» попал в ту же пачку до reset и не должен дойти до клиента.
    expect(event, 'textDelta');
    expect(data!['text'], 'new');
    expect(data['reset'], isTrue);
  });

  test('streams unknown context window in usage events', () async {
    final request = await client.getUrl(
      Uri.parse('$base/api/v1/events?chatId=c1'),
    );
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    final response = await request.close();
    final lines = StreamIterator(
      response
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .timeout(const Duration(seconds: 3)),
    );
    expect(await lines.moveNext(), isTrue);
    expect(lines.current, ': connected');
    backend.emit(
      const AgentUsageUpdated('c1', 123, 32000, contextWindowKnown: false),
    );

    String? event;
    String? data;
    while (await lines.moveNext()) {
      if (lines.current.startsWith('event:')) event = lines.current;
      if (lines.current.startsWith('data:')) data = lines.current;
      if (event != null && data != null) break;
    }
    await lines.cancel();
    expect(event, 'event: usage');
    final json = jsonDecode(data!.replaceFirst('data: ', '')) as Map;
    expect(json['contextWindowKnown'], false);
  });

  group('settings api', () {
    late _FakeSettings settings;
    late ApiServer settingsServer;
    late String settingsBase;

    setUp(() async {
      settings = _FakeSettings();
      settingsServer = ApiServer(
        backend,
        _token,
        port: 0,
        requireSession: false,
        settingsApi: settings,
      );
      final port = await settingsServer.start();
      settingsBase = 'http://127.0.0.1:$port';
    });

    tearDown(() => settingsServer.stop());

    test('returns the settings snapshot', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/settings',
        token: _token,
      );

      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['defaultModel'], 'openai/gpt-4o');
      expect(json['defaultReasoning'], 'high');
      expect(json['dictationModel'], 'openai/gpt-4o-mini');
      expect(json['dictationReasoning'], 'high');
      expect(json['pinnedModels'], ['openai/gpt-4o']);
      expect(json['steps'], containsPair('thoughts', 'all'));
      expect((json['catalog'] as Map)['models'], hasLength(1));
    });

    test('exposes model runtime and routes load/unload', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/models/runtime',
        token: _token,
      );
      expect(status, HttpStatus.ok);
      expect(jsonDecode(body), containsPair('providers', isEmpty));

      final (loadStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/runtime/load',
        token: _token,
        body: {'model': 'llamacpp:qwen'},
      );
      expect(loadStatus, HttpStatus.noContent);
      expect(settings.runtime.loads, ['llamacpp:qwen']);

      final (unloadStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/runtime/unload',
        token: _token,
        body: {'model': 'llamacpp:qwen'},
      );
      expect(unloadStatus, HttpStatus.noContent);
      expect(settings.runtime.unloads, ['llamacpp:qwen']);
    });

    test('serves local model files and routes actions', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/models/files',
        token: _token,
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['supported'], isTrue);

      final (installStatus, installBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/install',
        token: _token,
        body: {'source': 'hf://owner/repo/model.gguf', 'name': 'Model'},
      );
      expect(installStatus, HttpStatus.ok);
      expect(jsonDecode(installBody), {'id': 'model-1'});
      expect(settings.localModelsApi.installs, ['hf://owner/repo/model.gguf']);

      final (importStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/import',
        token: _token,
        body: {'path': '/models/local.gguf'},
      );
      expect(importStatus, HttpStatus.ok);
      expect(settings.localModelsApi.imports, ['/models/local.gguf']);

      final (settingsStatus, _) = await _request(
        client,
        settingsBase,
        'PATCH',
        '/api/v1/models/files/model-1',
        token: _token,
        body: {
          'settings': {'contextSize': 8192, 'supportsTools': false},
        },
      );
      expect(settingsStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.settings?.contextSize, 8192);
      expect(settings.localModelsApi.settings?.supportsTools, isFalse);

      final (autoStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/models/files/auto-unload',
        token: _token,
        body: {'minutes': 30},
      );
      expect(autoStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.autoUnload, 30);

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/models/files/model-1',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.deleted, ['model-1']);

      final (clearStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/clear',
        token: _token,
      );
      expect(clearStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.cleared, 1);
    });

    test('reads and writes provider settings', () async {
      final (listStatus, listBody) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/providers',
        token: _token,
      );
      expect(listStatus, HttpStatus.ok);
      final listJson = jsonDecode(listBody) as Map<String, dynamic>;
      expect(listJson['providers'], hasLength(2));

      final (snapshotStatus, snapshotBody) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/settings',
        token: _token,
      );
      expect(snapshotStatus, HttpStatus.ok);
      final json = jsonDecode(snapshotBody) as Map<String, dynamic>;
      final catalog = json['catalog'] as Map;
      expect(catalog['providers'], hasLength(2));
      expect(catalog['providerStatuses'], contains(llamaCppProviderId));

      final (baseUrlStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/providers/$llamaCppProviderId',
        token: _token,
        body: {'baseUrl': 'http://127.0.0.1:9000'},
      );
      expect(baseUrlStatus, HttpStatus.noContent);
      expect(settings.llamaCppBaseUrl, 'http://127.0.0.1:9000');

      final (enabledStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/providers/$llamaCppProviderId',
        token: _token,
        body: {'enabled': false},
      );
      expect(enabledStatus, HttpStatus.noContent);
      expect(settings.llamaCppEnabled, isFalse);

      final (keyStatus, keyBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$llamaCppProviderId/key',
        token: _token,
        body: {'key': 'secret-key'},
      );
      expect(keyStatus, HttpStatus.ok);
      expect(settings.llamaCppApiKey, isTrue);
      final keyJson = jsonDecode(keyBody) as Map<String, dynamic>;
      expect(keyJson['apiKeySet'], isTrue);

      final (checkStatus, checkBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$llamaCppProviderId/check',
        token: _token,
      );
      expect(checkStatus, HttpStatus.ok);
      final statusJson = jsonDecode(checkBody) as Map<String, dynamic>;
      expect(statusJson['enabled'], isFalse);
      expect(statusJson['baseUrl'], 'http://127.0.0.1:9000');
      expect(statusJson['apiKeySet'], isTrue);
      expect(settings.llamaCppChecked, 1);

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/providers/$llamaCppProviderId/key',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.llamaCppApiKey, isFalse);
    });

    test('writes an arbitrary setting', () async {
      final (status, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/titleModel',
        token: _token,
        body: {'value': 'openai/gpt-4o-mini'},
      );

      expect(status, HttpStatus.noContent);
      expect(settings.written, {'titleModel': 'openai/gpt-4o-mini'});
    });

    test('writes several keys as one action', () async {
      final (status, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings',
        token: _token,
        body: {
          'values': {'model': 'a', 'reasoning': 'high'},
        },
      );

      expect(status, HttpStatus.noContent);
      expect(settings.written, {'model': 'a', 'reasoning': 'high'});
    });

    test('saves structured settings without treating them as keys', () async {
      final (pinnedStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/pinned',
        token: _token,
        body: {
          'pinnedModels': ['a', 'b'],
        },
      );
      final (stepsStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/steps',
        token: _token,
        body: {
          'group': false,
          'expandWhileActive': false,
          'thoughts': 'expanded',
          'tools': 'active',
        },
      );
      final (denylistStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/denylist',
        token: _token,
        body: {
          'denylist': ['rm -rf', 'mkfs'],
        },
      );
      final (limitsStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/limits',
        token: _token,
        body: {'limits': const AppLimits(attachmentsPerMessage: 3).toMap()},
      );

      expect(pinnedStatus, HttpStatus.noContent);
      expect(stepsStatus, HttpStatus.noContent);
      expect(denylistStatus, HttpStatus.noContent);
      expect(limitsStatus, HttpStatus.noContent);
      expect(settings.pinned, ['a', 'b']);
      expect(settings.steps.group, isFalse);
      expect(settings.steps.thoughts, ThoughtsVisibility.expanded);
      expect(settings.denylist, ['rm -rf', 'mkfs']);
      expect(settings.limits.attachmentsPerMessage, 3);
      expect(settings.written, isEmpty);
    });

    test('saves and deletes the OpenRouter key', () async {
      final (saveStatus, saveBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$openRouterProviderId/key',
        token: _token,
        body: {'key': 'sk-or-v1-secret-abc'},
      );
      expect(saveStatus, HttpStatus.ok);
      expect(settings.savedKey, 'sk-or-v1-secret-abc');
      expect((jsonDecode(saveBody) as Map)['apiKeySet'], isTrue);

      final (checkStatus, checkBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$openRouterProviderId/check',
        token: _token,
      );
      expect(checkStatus, HttpStatus.ok);
      expect(
        ((jsonDecode(checkBody) as Map)['keyInfo'] as Map)['label'],
        'sk-or-v1-...abc',
      );

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/providers/$openRouterProviderId/key',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.savedKey, isNull);
    });

    test('refreshes and remembers models', () async {
      final (refreshStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/refresh',
        token: _token,
      );
      final (rememberStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/remember',
        token: _token,
        body: {
          'ids': ['openai/gpt-4o'],
        },
      );

      expect(refreshStatus, HttpStatus.accepted);
      expect(rememberStatus, HttpStatus.noContent);
      expect(settings.refreshed, 1);
      expect(settings.remembered, ['openai/gpt-4o']);
    });
  });

  group('access log', () {
    late Directory temp;
    late ApiAccessLog accessLog;
    late ApiServer logServer;
    late String logBase;

    setUp(() async {
      temp = Directory.systemTemp.createTempSync('pw_api_access');
      accessLog = ApiAccessLog(temp);
      logServer = ApiServer(
        backend,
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

  group('draft api', () {
    late _FakeDraftStore store;
    late _FakeDraftChatApi chatApi;
    late ApiServer draftServer;
    late String draftBase;

    setUp(() async {
      store = _FakeDraftStore();
      chatApi = _FakeDraftChatApi(store);
      draftServer = ApiServer(
        backend,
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
        backend,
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
        backend,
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
        backend,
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
      final sent = backend.sentAttachments.single.single;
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

  group('guest handoff api', () {
    late ApiServer guestServer;
    late String guestBase;
    late String guestSession;

    setUp(() async {
      guestServer = ApiServer(
        backend,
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
      backend.emit(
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
      expect(backend.decisions, contains(ApprovalAction.allowOnce));

      // Опасное действие гость может только отклонить: проверка идёт по
      // живой карточке, а не по тому, что прислал клиент.
      backend.emit(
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
      backend.emit(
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
      expect(backend.decisions, contains(ApprovalAction.deny));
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

  group('client sessions', () {
    const clientHeaders = {
      'x-client-id': 'client-install-1',
      'x-client-app': 'ProbablyWorks',
      'x-client-package': 'probably_works',
      'x-client-version': '1.0.0',
      'x-client-build': '1',
      'x-client-platform': 'linux',
    };

    late ApiServer sessionServer;
    late String sessionBase;
    late DateTime sessionNow;
    late String sessionId;
    late String resumeSecret;
    late String instanceId;
    late String deviceId;
    late _FakeClientDeviceStore deviceStore;
    late _FakeDevicePushStore devicePushStore;
    late _FakeDevicePushApi devicePushApi;

    setUp(() async {
      sessionNow = DateTime.utc(2026, 11, 24, 12);
      deviceStore = _FakeClientDeviceStore();
      devicePushStore = _FakeDevicePushStore();
      devicePushApi = _FakeDevicePushApi(devicePushStore);
      sessionServer = ApiServer(
        backend,
        _token,
        port: 0,
        clientSessions: ClientSessionRegistry(
          ttl: const Duration(seconds: 60),
          sweepInterval: const Duration(hours: 1),
          now: () => sessionNow,
        ),
        clientDevices: deviceStore,
        devicePush: devicePushStore,
        devicePushApi: devicePushApi,
        localBootstrapToken: _localBootstrapToken,
      );
      final port = await sessionServer.start();
      sessionBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      sessionId = json['sessionId'] as String;
      resumeSecret = json['resumeSecret'] as String;
      instanceId = json['instanceId'] as String;
      deviceId = json['deviceId'] as String;
    });

    tearDown(() => sessionServer.stop());

    test('health exposes the running instance id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/health',
      );

      expect(status, HttpStatus.ok);
      expect(jsonDecode(body), containsPair('instanceId', instanceId));
    });

    test(
      'a destructive request is rejected for a trusted safe-policy device',
      () async {
        const headers = {
          'x-client-id': 'policy-install',
          'x-client-app': 'ProbablyWorks',
          'x-client-package': 'probably_works',
          'x-client-version': '1.0.0',
          'x-client-build': '1',
          'x-client-platform': 'linux',
        };
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: headers,
          body: {
            'protocol': 1,
            'capabilities': {'approvalActions': true, 'diffView': true},
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final handshake = jsonDecode(handshakeBody) as Map;
        final policySession = handshake['sessionId'] as String;
        // В реестре и адресации используется clientId, а не deviceId сессии.
        final policyDevice = 'policy-install';

        // Сопряжение по коду даёт trusted + политику safe: устройство видит
        // карточки, но не должно подтверждать опасный шаг.
        await _pairSelf(
          client,
          sessionBase,
          token: _token,
          session: policySession,
          deviceHeaders: headers,
        );
        expect(deviceStore.devices[policyDevice]?.trusted, isTrue);
        expect(
          deviceStore.devices[policyDevice]?.approvalPolicy,
          DeviceApprovalPolicy.safe,
        );

        final (status, body) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/device-requests',
          token: _token,
          session: policySession,
          body: {'action': 'confirm', 'deviceId': policyDevice},
        );

        expect(status, HttpStatus.forbidden);
        expect(body, contains('device_destructive_forbidden'));
        expect(
          sessionServer.deviceRequests.pendingForDevice(policyDevice),
          isEmpty,
        );
      },
    );

    test('actions carry the device origin from the request session', () async {
      // Безопасная запись требует политики не ниже safe: самопарение даёт её.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      backend.emit(
        const ApprovalRequest(
          id: 'a-origin',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);

      final (decisionStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-origin/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(decisionStatus, HttpStatus.noContent);
      final decisionOrigin = backend.decisionOrigins.single!;
      expect(decisionOrigin.actor, ActionActor.user);
      expect(decisionOrigin.deviceKey, 'client-install-1');
      expect(decisionOrigin.clientId, 'client-install-1');
      expect(decisionOrigin.sessionFingerprint, isNotEmpty);
      expect(decisionOrigin.deviceName, isNotEmpty);
      expect(decisionOrigin.at, isNotNull);

      // Закрытие карточки подписано тем же устройством, а событие получило id.
      backend.emit(
        ApprovalResolved(
          chatId: 'c1',
          requestId: 'a-origin',
          action: ApprovalAction.allowOnce,
          origin: decisionOrigin,
        ),
      );
      final resolved = await _waitSseEvent(lines, 'approvalResolved');
      expect(resolved['action'], 'allowOnce');
      expect(resolved['eventId'], isA<String>());
      final resolvedOrigin = resolved['origin'] as Map;
      expect(resolvedOrigin['actor'], 'user');
      expect(resolvedOrigin['deviceKey'], 'client-install-1');
      expect(resolvedOrigin['deviceName'], decisionOrigin.deviceName);

      final (sendStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'queued from the same screen'},
      );
      expect(sendStatus, HttpStatus.accepted);
      final sendOrigin = backend.sentOrigins.single!;
      expect(sendOrigin.deviceKey, 'client-install-1');

      backend.emit(
        AgentQueueChanged('c1', [
          QueuedPrompt.user('queued', id: 'q-origin', origin: sendOrigin),
        ], revision: 1),
      );
      final queue = await _waitSseEvent(lines, 'queueChanged');
      final item = (queue['items'] as List).single as Map;
      expect((item['origin'] as Map)['deviceName'], sendOrigin.deviceName);

      final (stopStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/chats/c1/turn',
        token: _token,
        session: sessionId,
      );
      expect(stopStatus, HttpStatus.noContent);
      final stopOrigin = backend.stopOrigins.single!;
      expect(stopOrigin.deviceKey, 'client-install-1');

      backend.emit(
        AgentTurnFinished('c1', TurnEnd.stopped, origin: stopOrigin),
      );
      final finished = await _waitSseEvent(lines, 'turnFinished');
      expect((finished['origin'] as Map)['deviceName'], sendOrigin.deviceName);
      await lines.cancel();
    });

    test('handshake announces side chat support', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );

      expect(status, HttpStatus.ok);
      // _FakeBackend реализует SideChatsApi, поэтому маршруты веток доступны.
      expect((jsonDecode(body) as Map)['supportsSideChats'], isTrue);
    });

    test('requires a session after handshake', () async {
      final (without, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
      );
      expect(without, HttpStatus.badRequest);

      final (withSession, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(withSession, HttpStatus.ok);
    });

    test('two handshakes are two sessions with the same device id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;

      expect(json['sessionId'], isNot(sessionId));
      expect(json['deviceId'], deviceId);
      expect(json['clientId'], 'client-install-1');
      expect(json['instanceId'], instanceId);

      final (listStatus, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(listBody) as Map)['sessions'] as List;
      expect(sessions, hasLength(2));
      expect(
        sessions.map((entry) => (entry as Map)['deviceId']),
        everyElement(deviceId),
      );
      expect(
        sessions.map((entry) => (entry as Map)['clientId']),
        everyElement('client-install-1'),
      );
    });

    test('handshake keeps the manifests of different devices', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            approvalActions: true,
            maxPayload: 4096,
          ).toJson(),
        },
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['capabilities'], {
        'diffView': false,
        'terminal': false,
        'camera': false,
        'voice': false,
        'approvalActions': true,
        'readState': false,
        'handoff': false,
        'workspace': false,
        'follow': false,
        'maxPayload': 4096,
      });
      expect(
        deviceStore.devices['phone-install']?.capabilities?.maxPayload,
        4096,
      );
      expect(
        deviceStore.devices['phone-install']?.capabilities?.diffView,
        isFalse,
      );

      final (listStatus, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(listBody) as Map)['sessions'] as List;
      final phone = sessions.cast<Map>().firstWhere(
        (item) => item['clientId'] == 'phone-install',
      );
      expect((phone['capabilities'] as Map)['maxPayload'], 4096);
      expect((phone['capabilities'] as Map)['diffView'], isFalse);
    });

    test(
      'capabilities update refreshes snapshots and ignores stale revisions',
      () async {
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'live-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 2,
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final handshake = jsonDecode(handshakeBody) as Map;
        final liveSession = handshake['sessionId'] as String;
        expect(handshake['capabilitiesRevision'], 2);
        expect(handshake['supportsCapabilitiesUpdate'], isTrue);

        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: liveSession,
          body: {
            'capabilitiesRevision': 3,
            'capabilities': const DeviceCapabilities(diffView: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final updated = jsonDecode(updateBody) as Map;
        expect(updated['accepted'], isTrue);
        expect(updated['capabilitiesRevision'], 3);
        expect((updated['capabilities'] as Map)['diffView'], isTrue);

        // Запоздавшее обновление не возвращает старый манифест.
        final (staleStatus, staleBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: liveSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
          },
        );
        expect(staleStatus, HttpStatus.ok);
        final stale = jsonDecode(staleBody) as Map;
        expect(stale['accepted'], isFalse);
        expect(stale['capabilitiesRevision'], 3);
        expect((stale['capabilities'] as Map)['diffView'], isTrue);

        // Второе окно того же устройства объединяется по «или»: push не
        // теряет diff из-за сессии с более узким манифестом.
        final (secondStatus, secondBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'live-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(maxPayload: 2048).toJson(),
            'capabilitiesRevision': 3,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        final secondSession =
            (jsonDecode(secondBody) as Map)['sessionId'] as String;
        // Второе окно не откатывает устройство своей старой ревизией: реестр
        // уже принял третью, и запоздавшее обновление игнорируется.
        final (rollbackStatus, rollbackBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: secondSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(rollbackStatus, HttpStatus.ok);
        final rollback = jsonDecode(rollbackBody) as Map;
        expect(rollback['accepted'], isFalse);
        expect(rollback['capabilitiesRevision'], 3);
        expect((rollback['capabilities'] as Map)['maxPayload'], 2048);
        expect((rollback['capabilities'] as Map)['terminal'], isFalse);

        final (listStatus, listBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );
        expect(listStatus, HttpStatus.ok);
        final list = jsonDecode(listBody) as Map;
        final sessions = list['sessions'] as List;
        final live = sessions.cast<Map>().firstWhere(
          (item) => item['clientId'] == 'live-install',
        );
        expect(live['capabilitiesRevision'], 3);
        expect((live['capabilities'] as Map)['diffView'], isTrue);
        final device = (list['devices'] as List).cast<Map>().firstWhere(
          (item) => item['id'] == 'live-install',
        );
        expect(device['capabilitiesRevision'], 3);
        expect((device['capabilities'] as Map)['diffView'], isTrue);
        expect((device['capabilities'] as Map)['maxPayload'], 2048);
        expect(deviceStore.devices['live-install']?.capabilitiesRevision, 3);
      },
    );

    test(
      'a stale handshake keeps the window manifest and the device revision',
      () async {
        const newest = DeviceCapabilities(diffView: true, maxPayload: 4096);
        final (firstStatus, firstBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'stale-install'},
          body: {
            'protocol': 1,
            'capabilities': newest.toJson(),
            'capabilitiesRevision': 5,
          },
        );
        expect(firstStatus, HttpStatus.ok);

        // Второе окно перезапустилось: его локальный счётчик начался с нуля,
        // но манифест описывает поверхности именно этого окна.
        final (secondStatus, secondBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'stale-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 0,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        final second = jsonDecode(secondBody) as Map;
        final secondSession = second['sessionId'] as String;
        // Сессия получает свой манифест, а ревизия продолжает сохранённую.
        expect(second['capabilitiesRevision'], 5);
        expect((second['capabilities'] as Map)['approvalActions'], isTrue);
        // Реестр устройств не откатывается на старый набор.
        expect(deviceStore.devices['stale-install']?.capabilitiesRevision, 5);
        expect(
          deviceStore.devices['stale-install']?.capabilities?.diffView,
          isTrue,
        );
        expect(
          deviceStore.devices['stale-install']?.capabilities?.approvalActions,
          isFalse,
        );

        // Следующее изменение этого окна уже выше сохранённого и сохраняется.
        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: secondSession,
          body: {
            'capabilitiesRevision': 6,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final update = jsonDecode(updateBody) as Map;
        expect(update['accepted'], isTrue);
        expect(update['capabilitiesRevision'], 6);
        expect(deviceStore.devices['stale-install']?.capabilitiesRevision, 6);
        expect(
          deviceStore.devices['stale-install']?.capabilities?.terminal,
          isTrue,
        );
      },
    );

    test(
      'a window behind the device revision keeps its own manifest',
      () async {
        // Окно B подключается первым и остаётся на ревизии 1.
        final (firstStatus, firstBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'two-windows'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 1,
          },
        );
        expect(firstStatus, HttpStatus.ok);
        final firstSession =
            (jsonDecode(firstBody) as Map)['sessionId'] as String;

        // Окно A поднимает ревизию устройства до 2 своим манифестом.
        final (secondStatus, _) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'two-windows'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(
              diffView: true,
              maxPayload: 4096,
            ).toJson(),
            'capabilitiesRevision': 2,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        expect(deviceStore.devices['two-windows']?.capabilitiesRevision, 2);

        // B отправляет своё изменение с ревизией 2. Номер не выше сохранённого,
        // но он выше ревизии самой сессии, поэтому манифест окна принимается.
        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: firstSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final update = jsonDecode(updateBody) as Map;
        expect(update['accepted'], isTrue);
        expect(update['capabilitiesRevision'], 2);
        expect((update['capabilities'] as Map)['terminal'], isTrue);
        // Сохранённый манифест устройства остаётся от A: та же ревизия.
        expect(
          deviceStore.devices['two-windows']?.capabilities?.diffView,
          isTrue,
        );
        expect(
          deviceStore.devices['two-windows']?.capabilities?.terminal,
          isFalse,
        );

        // Следующее изменение B уже выше сохранённого и обновляет реестр.
        final (nextStatus, nextBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: firstSession,
          body: {
            'capabilitiesRevision': 3,
            'capabilities': const DeviceCapabilities(
              terminal: true,
              maxPayload: 2048,
            ).toJson(),
          },
        );
        expect(nextStatus, HttpStatus.ok);
        expect((jsonDecode(nextBody) as Map)['accepted'], isTrue);
        expect(deviceStore.devices['two-windows']?.capabilitiesRevision, 3);
        expect(
          deviceStore.devices['two-windows']?.capabilities?.terminal,
          isTrue,
        );
      },
    );

    test('capabilities update reaches the SSE presence snapshot', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'sse-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
          'capabilitiesRevision': 1,
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final liveSession =
          (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', liveSession);
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/capabilities',
        token: _token,
        session: liveSession,
        body: {
          'capabilitiesRevision': 2,
          'capabilities': const DeviceCapabilities(diffView: true).toJson(),
        },
      );
      expect(status, HttpStatus.ok);

      final changed = await _waitSseEvent(lines, 'clientSessionsChanged');
      final sessions = (changed['sessions'] as List).cast<Map>();
      final live = sessions.firstWhere(
        (item) => item['clientId'] == 'sse-install',
      );
      expect(live['capabilitiesRevision'], 2);
      expect((live['capabilities'] as Map)['diffView'], isTrue);
      final devices = (changed['devices'] as List).cast<Map>();
      final device = devices.firstWhere((item) => item['id'] == 'sse-install');
      expect(device['capabilitiesRevision'], 2);
      expect((device['capabilities'] as Map)['diffView'], isTrue);
      await lines.cancel();
    });

    test('a manifest without approval actions cannot approve', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'kiosk-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities().toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a1/decision',
        token: _token,
        session: limited,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.forbidden);
      final error = (jsonDecode(body) as Map)['error'] as Map;
      expect(error['code'], 'capability_not_supported');
      expect(backend.decisions, isEmpty);
    });

    test('destructive approval needs an explicit approval policy', () async {
      const destructive = ApprovalRequest(
        id: 'a-destructive',
        chatId: 'c1',
        toolName: 'run_command',
        summary: 'rm -rf build',
        reason: 'ask',
        risk: ApprovalRisk.destructive,
      );
      backend.emit(destructive);

      final (deniedStatus, deniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(deniedStatus, HttpStatus.forbidden);
      final error = (jsonDecode(deniedBody) as Map)['error'] as Map;
      expect(error['code'], 'approval_policy_forbidden');
      expect(backend.decisions, isEmpty);

      // Самопарение даёт только безопасный минимум: ключ устройства не
      // является правом на опасные действия.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
      final (stillDenied, stillDeniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(stillDenied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(stillDeniedBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );

      // Явный локальный bootstrap этого устройства открывает destructive.
      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );
      expect(grantStatus, HttpStatus.ok);
      final (approvedStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(approvedStatus, HttpStatus.noContent);
      expect(backend.decisions, [ApprovalAction.allowOnce]);
    });

    test('approval policy is visible in the device snapshot', () async {
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final snapshot = jsonDecode(body) as Map;
      expect(snapshot['supportsApprovalPolicy'], isTrue);
      final device = (snapshot['devices'] as List).single as Map;
      expect(device['approvalPolicy'], 'safe');
      expect(device['approvalPolicyRevision'], 1);

      // Устаревшая ревизия не перезаписывает политику и возвращает текущую.
      final (conflictStatus, conflictBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.none,
        expectedRevision: 0,
      );
      expect(conflictStatus, HttpStatus.conflict);
      expect(
        ((jsonDecode(conflictBody) as Map)['error'] as Map)['code'],
        'approval_policy_revision_conflict',
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
    });

    test('a destructive device can grant and revoke another device', () async {
      // Первое устройство получает полное право локальным bootstrap.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
        'x-client-app': 'ProbablyWorks',
      };
      final (_, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1},
      );
      final phoneSession =
          (jsonDecode(phoneBody) as Map)['sessionId'] as String;
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: phoneSession,
        deviceHeaders: phoneHeaders,
      );
      expect(
        deviceStore.devices['phone-install']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );

      // Безопасное устройство не может само выдать destructive даже себе.
      final (selfGrantStatus, selfGrantBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: phoneSession,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      expect(selfGrantStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(selfGrantBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );

      // Полное устройство выдаёт право телефону явным действием.
      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      expect(grantStatus, HttpStatus.ok);

      backend.emit(
        const ApprovalRequest(
          id: 'a-phone-destructive',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
      final (approved, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-phone-destructive/decision',
        token: _token,
        session: phoneSession,
        body: {'action': 'allowOnce'},
      );
      expect(approved, HttpStatus.noContent);

      // Понижение политики возвращает запрет без отзыва ключа.
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.safe,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      backend.emit(
        const ApprovalRequest(
          id: 'a-phone-after-downgrade',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
      final (denied, deniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-phone-after-downgrade/decision',
        token: _token,
        session: phoneSession,
        body: {'action': 'allowOnce'},
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );
    });

    test('revoking trust clears the approval policy', () async {
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );
      final (revokeStatus, revokeBody) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/trust',
        token: _token,
        session: sessionId,
      );
      expect(revokeStatus, HttpStatus.ok);
      final revoked = jsonDecode(revokeBody) as Map;
      expect(revoked['approvalPolicy'], 'none');
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.none,
      );

      // Повторное сопряжение начинает с безопасного минимума, а не с
      // прежнего полного права.
      expect(revoked['approvalPolicyRevision'], greaterThan(1));
      final (_, freshBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      final freshSession =
          (jsonDecode(freshBody) as Map)['sessionId'] as String;
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: freshSession,
        deviceHeaders: clientHeaders,
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
    });

    test('bootstrap needs the local token, not just loopback', () async {
      // Тест ходит по loopback, но туннель и reverse proxy дают тот же адрес.
      // Поэтому без токена из `daemon.json` повышение запрещено.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final revision =
          deviceStore.devices['client-install-1']!.approvalPolicyRevision;

      final (noTokenStatus, noTokenBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
        localToken: null,
      );
      expect(noTokenStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(noTokenBody) as Map)['error'] as Map)['code'],
        'bootstrap_local_required',
      );

      final (wrongTokenStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
        localToken: 'not-the-local-token',
      );
      expect(wrongTokenStatus, HttpStatus.forbidden);

      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );

      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
      );
      expect(grantStatus, HttpStatus.ok);
    });

    test('denying a destructive approval does not need a policy', () async {
      backend.emit(
        const ApprovalRequest(
          id: 'a-destructive-deny',
          chatId: 'c1',
          toolName: 'delete_file',
          summary: 'build/',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive-deny/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'deny'},
      );

      expect(status, HttpStatus.noContent);
      expect(backend.decisions, [ApprovalAction.deny]);
    });

    test('a safe approval works on a device with the safe policy', () async {
      // Самопарение даёт `safe`: обычная запись подтверждается, хотя
      // destructive на этом устройстве ещё запрещён.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      backend.emit(
        const ApprovalRequest(
          id: 'a-write',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          risk: ApprovalRisk.write,
        ),
      );

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-write/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.noContent);
      expect(backend.decisions, [ApprovalAction.allowOnce]);
    });

    test('a device with the none policy cannot approve even a write', () async {
      backend.emit(
        const ApprovalRequest(
          id: 'a-write-none',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          risk: ApprovalRisk.write,
        ),
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-write-none/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.forbidden);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );
      expect(backend.decisions, isEmpty);
    });

    test('snapshots explain that a destructive card needs trust', () async {
      backend.attentionValue = AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Test chat',
            reasons: const {ChatAttentionReason.approval},
            approvals: const [
              ApprovalRequest(
                id: 'a-destructive-snapshot',
                chatId: 'c1',
                toolName: 'delete_file',
                summary: 'build/',
                reason: 'ask',
                risk: ApprovalRisk.destructive,
              ),
            ],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 0,
            lastReadSeq: 0,
            lastMessageSeq: 0,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 24, 12),
          ),
        ],
      );

      Future<Map> approval() async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/attention',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.ok);
        return ((((jsonDecode(body) as Map)['items'] as List).single
                        as Map)['approvals']
                    as List)
                .single
            as Map;
      }

      expect((await approval())['requiresTrustedDevice'], isTrue);
      expect((await approval())['requiresApprovalPolicy'], isTrue);
      expect((await approval())['risk'], 'destructive');
      expect((await approval())['approvalPolicy'], 'none');

      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );

      // Ключ устройства открыл только безопасные действия.
      final afterPairing = await approval();
      expect(afterPairing['requiresTrustedDevice'], isTrue);
      expect(afterPairing['requiresApprovalPolicy'], isTrue);
      expect(afterPairing['approvalPolicy'], 'safe');

      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );

      expect((await approval())['requiresTrustedDevice'], isFalse);
      expect((await approval())['requiresApprovalPolicy'], isFalse);
      expect((await approval())['approvalPolicy'], 'destructive');
    });

    test('the attention event carries the same approval policy', () async {
      // `chatStatusChanged` — основной живой путь «Входящих». Политика должна
      // приходить и там, иначе сопряжённое устройство с `safe` увидит approve
      // на опасной карточке и получит 403.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);

      backend.emitAttention(
        AttentionSnapshot(
          revision: 2,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-sse-policy',
                  chatId: 'c1',
                  toolName: 'run_command',
                  summary: 'rm -rf build',
                  reason: 'ask',
                  risk: ApprovalRisk.destructive,
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        ),
      );

      String? event;
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current;
          continue;
        }
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (event != 'event: chatStatusChanged') continue;
        final items = data['items'] as List;
        approval =
            ((items.single as Map)['approvals'] as List).single
                as Map<String, dynamic>;
        break;
      }
      await lines.cancel();

      expect(approval, isNotNull);
      expect(approval!['approvalPolicy'], 'safe');
      expect(approval['requiresApprovalPolicy'], isTrue);
      expect(approval['requiresTrustedDevice'], isTrue);
    });

    test('a manifest without diff view keeps diff out of SSE', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-sse-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events?chatId=c1'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', limited);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      backend.emit(
        const ApprovalRequest(
          id: 'a-diff',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      );
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (data['id'] == 'a-diff') {
          approval = data;
          break;
        }
      }
      await lines.cancel();
      expect(approval, isNotNull);
      expect(approval!.containsKey('diff'), isFalse);
      expect(approval['summary'], 'file.txt');
    });

    test(
      'a manifest without diff view strips diff from REST snapshots',
      () async {
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'phone-rest-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final limited =
            (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

        final attention = AttentionSnapshot(
          revision: 1,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-diff',
                  chatId: 'c1',
                  toolName: 'write_file',
                  summary: 'inbox.txt',
                  reason: 'ask',
                  diff: '@@ -1 +1 @@\n-old\n+new',
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        );
        backend.attentionValue = attention;

        // Старый клиент без манифеста по-прежнему получает diff целиком.
        final (legacyChatStatus, legacyChatBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats/c1',
          token: _token,
          session: sessionId,
        );
        expect(legacyChatStatus, HttpStatus.ok);
        final legacyChatApproval =
            (((jsonDecode(legacyChatBody) as Map)['approvals'] as List).single
                as Map);
        expect(legacyChatApproval.containsKey('diff'), isTrue);

        // Явный манифест без diffView убирает diff и из снимка чата, и из
        // входящих: оба маршрута сериализуют те же карточки, что и SSE.
        final (chatStatus, chatBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats/c1',
          token: _token,
          session: limited,
        );
        expect(chatStatus, HttpStatus.ok);
        final chatApproval =
            (((jsonDecode(chatBody) as Map)['approvals'] as List).single
                as Map);
        expect(chatApproval.containsKey('diff'), isFalse);

        final (attentionStatus, attentionBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/attention',
          token: _token,
          session: limited,
        );
        expect(attentionStatus, HttpStatus.ok);
        final attentionApproval =
            ((((jsonDecode(attentionBody) as Map)['items'] as List).single
                            as Map)['approvals']
                        as List)
                    .single
                as Map;
        expect(attentionApproval.containsKey('diff'), isFalse);
        expect(attentionApproval['summary'], 'inbox.txt');
      },
    );

    test('a manifest without diff view strips diff from inbox SSE', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-inbox-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', limited);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);

      backend.emitAttention(
        AttentionSnapshot(
          revision: 2,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-sse-diff',
                  chatId: 'c1',
                  toolName: 'write_file',
                  summary: 'sse.txt',
                  reason: 'ask',
                  diff: '@@ -1 +1 @@\n-old\n+new',
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        ),
      );

      String? event;
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current;
          continue;
        }
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (event != 'event: chatStatusChanged') continue;
        final items = data['items'] as List;
        approval =
            ((items.single as Map)['approvals'] as List).single
                as Map<String, dynamic>;
        break;
      }
      await lines.cancel();
      expect(approval, isNotNull);
      expect(approval!.containsKey('diff'), isFalse);
      expect(approval['summary'], 'sse.txt');
    });

    test(
      'an attention snapshot marks the own draft for this session',
      () async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
          ..set('x-client-session', sessionId);
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        expect(await lines.moveNext(), isTrue);

        backend.emitAttention(
          AttentionSnapshot(
            revision: 5,
            items: [
              ChatAttention(
                chatId: 'c1',
                hostId: 'local',
                title: 'Test chat',
                reasons: const {ChatAttentionReason.question},
                approvals: const [],
                questions: [
                  UserQuestion(
                    id: 'q-own',
                    chatId: 'c1',
                    text: 'continue?',
                    answerDraft: InteractionDraft(
                      text: 'started here',
                      revision: 1,
                      authorDeviceName: 'Desktop',
                      authorSessionId: sessionId,
                    ),
                  ),
                ],
                editFileChanges: const [],
                unreadCount: 0,
                lastReadSeq: 0,
                lastMessageSeq: 0,
                running: false,
                updatedAt: DateTime.utc(2026, 11, 24, 12),
              ),
            ],
          ),
        );

        String? event;
        Map<String, dynamic>? draft;
        while (await lines.moveNext()) {
          if (lines.current.startsWith('event:')) {
            event = lines.current;
            continue;
          }
          if (!lines.current.startsWith('data:')) continue;
          final data =
              jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map;
          if (event != 'event: chatStatusChanged') continue;
          final question =
              (((data['items'] as List).single as Map)['questions'] as List)
                      .single
                  as Map;
          draft = Map<String, dynamic>.from(question['answerDraft'] as Map);
          break;
        }
        await lines.cancel();
        expect(draft, isNotNull);
        expect(draft!['own'], isTrue);
        // Внутренний ключ представления наружу не отдаётся.
        expect(draft, isNot(contains('authorSessionId')));
      },
    );

    test('device snapshot uses the freshest session manifest', () async {
      final (firstStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'dual-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(firstStatus, HttpStatus.ok);

      sessionNow = sessionNow.add(const Duration(seconds: 30));
      final (secondStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'dual-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            approvalActions: true,
            diffView: true,
          ).toJson(),
        },
      );
      expect(secondStatus, HttpStatus.ok);

      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final device = ((jsonDecode(body) as Map)['devices'] as List)
          .cast<Map>()
          .firstWhere((item) => item['id'] == 'dual-install');
      expect((device['capabilities'] as Map)['diffView'], isTrue);
    });

    test('previous session id is reused only with its secret', () async {
      final (withoutSecretStatus, withoutSecretBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'previousSessionId': sessionId},
      );
      expect(withoutSecretStatus, HttpStatus.ok);
      expect(
        (jsonDecode(withoutSecretBody) as Map)['sessionId'],
        isNot(sessionId),
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );

      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], sessionId);
    });

    test('another client id cannot resume a session', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'client-install-2'},
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );

      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], isNot(sessionId));
      expect((jsonDecode(body) as Map)['clientId'], 'client-install-2');
    });

    test(
      'the session list exposes fingerprints, not raw ids or secrets',
      () async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );

        expect(status, HttpStatus.ok);
        final json = jsonDecode(body) as Map;
        final sessions = json['sessions'] as List;
        final entry = sessions.cast<Map>().firstWhere(
          (item) => item['current'] == true,
        );
        expect(entry['id'], isNot(sessionId));
        expect(entry['id'], ApiAccessLog.fingerprint(sessionId));
        expect(entry, isNot(contains('resumeSecret')));
        expect(json['currentSessionId'], ApiAccessLog.fingerprint(sessionId));
      },
    );

    test('heartbeat keeps the session and reports presence', () async {
      sessionNow = sessionNow.add(const Duration(seconds: 30));
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1'},
      );
      expect(status, HttpStatus.ok);

      final (listStatus, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(body) as Map)['sessions'] as List;
      final current = sessions.cast<Map>().firstWhere(
        (entry) => entry['current'] == true,
      );
      expect(current['focused'], isTrue);
      expect(current['activeChatId'], 'c1');
      expect(current['current'], isTrue);
      expect(current['online'], isTrue);
    });

    test('heartbeat exposes the open chats and active section', () async {
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'openChatIds': ['c1', 'c2', 'c3'],
          'activeArea': 'projects',
          'activeProjectId': 'p1',
          'presenceRevision': 1,
        },
      );
      expect(status, HttpStatus.ok);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['openChatIds'], ['c1', 'c2', 'c3']);
      expect(current['activeArea'], 'projects');
      expect(current['activeProjectId'], 'p1');
    });

    test('heartbeat reports activity and the end of the chat', () async {
      sessionNow = sessionNow.add(const Duration(seconds: 5));
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'visibility': 'foreground',
          'idleMs': 0,
          'activeChatAtEnd': false,
        },
      );
      expect(status, HttpStatus.ok);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['visibility'], 'foreground');
      expect(current['lastInteractionAt'], isNotNull);
      expect(current['activeChatAtEnd'], isFalse);
      // Единственная сессия активна и получает уведомления, но чат
      // прокручен вверх: push по нему всё равно нужен.
      expect(current['active'], isTrue);
      expect(current['attention'], isTrue);
    });

    test('an out-of-order presence request does not roll back', () async {
      final (ackStatus, ackBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c2', 'presenceRevision': 2},
      );
      expect(ackStatus, HttpStatus.ok);
      expect((jsonDecode(ackBody) as Map)['presenceRevision'], 2);

      // Периодический heartbeat со старым снимком приходит позже свежего
      // запроса: сервер обязан сохранить более новое присутствие и вернуть
      // принятую ревизию, чтобы отставший клиент догнал её.
      final (staleStatus, staleBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': false, 'activeChatId': null, 'presenceRevision': 1},
      );
      expect(staleStatus, HttpStatus.ok);
      expect((jsonDecode(staleBody) as Map)['presenceRevision'], 2);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['focused'], isTrue);
      expect(current['activeChatId'], 'c2');
      expect(current['presenceRevision'], 2);
    });

    test('handshake advertises SSE replay support', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['supportsSseReplay'], isTrue);
    });

    test('replays missed events from Last-Event-ID over SSE', () async {
      Future<(HttpClientResponse, StreamIterator<String>)> openEvents({
        String? lastEventId,
      }) async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
        request.headers.set('x-client-session', sessionId);
        if (lastEventId != null) {
          request.headers.set('Last-Event-ID', lastEventId);
        }
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        return (response, lines);
      }

      final (firstResponse, firstLines) = await openEvents();
      expect(await firstLines.moveNext(), isTrue);
      expect(firstLines.current, ': connected');
      backend.emit(const AgentTurnStarted('c1'));
      final started = await _waitSseEvent(firstLines, 'turnStarted');
      final startedSeq = started['seq'] as int;
      final startedId = started['eventId'] as String;
      expect(startedId, '$instanceId:$startedSeq');

      // Обрыв: события ниже записываются в журнал без подключённого окна.
      await firstLines.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      backend
        ..emit(const AgentTurnFinished('c1', TurnEnd.completed))
        ..emit(
          AgentMessageAdded(
            'c1',
            ChatMessage(
              id: 'm-replay',
              chatId: 'c1',
              seq: 2,
              role: MessageRole.assistant,
              createdAt: DateTime.utc(2026, 11, 24, 12, 1),
              text: 'while you were away',
            ),
          ),
        );

      final (secondResponse, secondLines) = await openEvents(
        lastEventId: startedId,
      );
      expect(secondResponse.headers.value('x-sse-replay'), 'replayed');
      expect(await secondLines.moveNext(), isTrue);
      expect(secondLines.current, ': connected');

      final finished = await _waitSseEvent(secondLines, 'turnFinished');
      final message = await _waitSseEvent(secondLines, 'messageAdded');
      expect(finished['seq'], greaterThan(startedSeq));
      expect(finished['eventId'], '$instanceId:${finished['seq']}');
      expect(message['seq'], greaterThan(finished['seq'] as int));
      expect((message['message'] as Map)['text'], 'while you were away');
      await secondLines.cancel();
      // firstResponse закрыт вместе с итератором; сервер уже отпустил поток.
      expect(firstResponse.statusCode, HttpStatus.ok);
    });

    test('journals events without an open SSE connection', () async {
      // Событие происходит, пока ни одно окно не подключено. Журнал сервера
      // всё равно обязан его запомнить, иначе короткий обрыв нечего догонять.
      backend.emit(const AgentTurnStarted('c1'));

      final request = await client.getUrl(
        Uri.parse(
          '$sessionBase/api/v1/events?afterSeq=0&instanceId=$instanceId',
        ),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      final response = await request.close();
      expect(response.headers.value('x-sse-replay'), 'replayed');
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');
      final started = await _waitSseEvent(lines, 'turnStarted');
      expect(started['chatId'], 'c1');
      await lines.cancel();
    });

    test('sends reset for a Last-Event-ID from another instance', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      request.headers.set('Last-Event-ID', 'another-instance:5');
      final response = await request.close();
      expect(response.headers.value('x-sse-replay'), 'reset');
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');
      final reset = await _waitSseEvent(lines, 'reset');
      expect(reset['reason'], 'instance_changed');
      await lines.cancel();
    });

    test('a non-finite presence revision is treated as missing', () async {
      // jsonEncode не воспроизводит бесконечность, а разбор тела получает её
      // из 1e400: без проверки toInt() бросает и запрос отвечает 500.
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        rawBody: '{"focused": true, "presenceRevision": 1e400}',
      );
      expect(status, HttpStatus.ok);

      final (_, list) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(list) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      // Ревизия как у старого клиента: присутствие применяется, номер не растёт.
      expect(current['focused'], isTrue);
      expect(current['presenceRevision'], 0);
    });

    test('handshake returns the presence revision for reload', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1', 'presenceRevision': 9},
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      expect(json['sessionId'], sessionId);
      expect(json['presenceRevision'], 9);
    });

    test(
      'expired session gets 410 and a new handshake gets a new id',
      () async {
        sessionNow = sessionNow.add(const Duration(seconds: 61));

        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.gone);
        expect((jsonDecode(body) as Map)['error']['code'], 'session_expired');

        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: clientHeaders,
          body: {'protocol': 1, 'previousSessionId': sessionId},
        );
        expect(handshakeStatus, HttpStatus.ok);
        final json = jsonDecode(handshakeBody) as Map;
        expect(json['sessionId'], isNot(sessionId));
        expect(json['instanceId'], instanceId);
      },
    );

    test(
      'subscriptions keep heavy events of other chats off the wire',
      () async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
          ..set('x-client-session', sessionId);
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        expect(await lines.moveNext(), isTrue);
        expect(lines.current, ': connected');

        final (status, _) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/subscriptions',
          token: _token,
          session: sessionId,
          body: {
            'chatIds': ['c1'],
          },
        );
        expect(status, HttpStatus.noContent);

        backend
          ..emit(const AgentTextDelta('c2', 'hidden'))
          ..emit(
            AgentQueueChanged('c2', [
              const QueuedPrompt.user('hidden'),
            ], revision: 1),
          )
          ..emit(const AgentTextDelta('c1', 'shown'))
          // Лёгкий маркер: всё, что было до него, уже пришло в поток.
          ..emit(const AgentTurnFinished('c2', TurnEnd.completed));

        final seen = <(String, Map<String, dynamic>)>[];
        String? event;
        while (await lines.moveNext()) {
          if (lines.current.startsWith('event:')) {
            event = lines.current.replaceFirst('event:', '').trim();
          } else if (lines.current.startsWith('data:') && event != null) {
            final data = Map<String, dynamic>.from(
              jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
            );
            seen.add((event, data));
            if (event == 'turnFinished' && data['chatId'] == 'c2') break;
          }
        }
        await lines.cancel();

        expect(
          [
            for (final (name, data) in seen)
              if (name == 'textDelta') data['chatId'],
          ],
          ['c1'],
        );
        expect(seen.where((entry) => entry.$1 == 'queueChanged'), isEmpty);
      },
    );

    test('a message in an unopened chat becomes a light list change', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/subscriptions',
        token: _token,
        session: sessionId,
        body: {'chatIds': <String>[]},
      );
      expect(status, HttpStatus.noContent);

      backend.emit(
        AgentMessageAdded(
          'c2',
          ChatMessage(
            id: 'm2',
            chatId: 'c2',
            seq: 1,
            role: MessageRole.assistant,
            createdAt: DateTime.utc(2026, 11, 24, 12),
            text: 'not for this window',
          ),
        ),
      );

      String? event;
      Map<String, dynamic>? data;
      var sawMessage = false;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'messageAdded') sawMessage = true;
          if (event == 'stateAreaChanged') break;
        }
      }
      await lines.cancel();

      expect(event, 'stateAreaChanged');
      expect(data!['area'], 'chats');
      expect(sawMessage, isFalse);
    });

    test('clientSessionsChanged carries the presence snapshot', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1', 'presenceRevision': 1},
      );
      expect(status, HttpStatus.ok);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'clientSessionsChanged') break;
        }
      }
      await lines.cancel();

      expect(event, 'clientSessionsChanged');
      expect(data, isNotNull);
      expect(data!['presenceRevision'], isA<int>());
      final sessions = (data['sessions'] as List).cast<Map>();
      expect(sessions, hasLength(1));
      expect(sessions.single['current'], isTrue);
      expect(sessions.single['focused'], isTrue);
      expect(sessions.single['activeChatId'], 'c1');
    });

    test('handoff moves control and blocks the source', () async {
      // Целевой экран должен уметь показать баннер подтверждения. Старый
      // клиент без `handoff` в манифесте сервер не выберет: иначе запрос
      // ушёл бы в никуда.
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            approvalActions: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetJson = jsonDecode(targetBody) as Map;
      final targetSession = targetJson['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);
      // Карточки подтверждения меняют общий чат: целевому экрану нужна хотя
      // бы политика `safe`, иначе сервер отклонит решение по праву, а не по
      // владению. Сопряжение здесь проверяет именно передачу, не политику.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: targetSession,
        deviceHeaders: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
      );

      // SSE на целевом экране: запрос адресный, остальные окна его не видят.
      final sse = await client.getUrl(Uri.parse('$sessionBase/api/v1/events'));
      sse.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', targetSession);
      final sseResponse = await sse.close();
      final lines = StreamIterator(
        sseResponse
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final requestJson = jsonDecode(requestBody) as Map;
      final handoffId = requestJson['handoffId'] as String;
      expect(requestJson['chatId'], 'c1');
      expect(requestJson['mode'], 'move');
      expect(requestJson['fromDeviceName'], isNotEmpty);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'handoffRequested') break;
        }
      }
      expect(event, 'handoffRequested');
      expect(data?['handoffId'], handoffId);
      expect(data?['chatId'], 'c1');
      expect(data?['toSessionId'], targetFingerprint);

      final (acceptStatus, acceptBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptStatus, HttpStatus.ok);
      final accepted = jsonDecode(acceptBody) as Map;
      expect(accepted['generation'], 1);
      expect(accepted['toSessionId'], targetFingerprint);

      // Подтверждение приходит и целевому экрану: по `byCurrentSession` он
      // отличает своё действие от чужого и не делает чат только для чтения.
      event = null;
      data = null;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'handoffAccepted') break;
        }
      }
      await lines.cancel();
      expect(event, 'handoffAccepted');
      expect(data?['mode'], 'move');
      expect(data?['generation'], 1);
      expect(data?['byCurrentSession'], isTrue);
      // Целевой экран — участник передачи: снять её он может.
      expect(data?['canRelease'], isTrue);

      // Источник больше не владелец: изменения отклоняются, чтение работает.
      final (blockedStatus, blockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the old screen'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      expect(
        (jsonDecode(blockedBody) as Map)['error']['code'],
        'chat_handed_off',
      );

      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the new screen'},
      );
      expect(allowedStatus, HttpStatus.accepted);

      final (sourceSnapshot, sourceBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: sessionId,
      );
      expect(sourceSnapshot, HttpStatus.ok);
      final sourceActive = ((jsonDecode(sourceBody) as Map)['active'] as List)
          .cast<Map>();
      expect(sourceActive.single['chatId'], 'c1');
      expect(sourceActive.single['ownedByCurrent'], isFalse);
      // Источник создал запрос, поэтому может вернуть управление себе.
      expect(sourceActive.single['canRelease'], isTrue);

      final (targetSnapshot, targetSnapshotBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: targetSession,
      );
      expect(targetSnapshot, HttpStatus.ok);
      final targetActive =
          ((jsonDecode(targetSnapshotBody) as Map)['active'] as List)
              .cast<Map>();
      expect(targetActive.single['ownedByCurrent'], isTrue);

      // Решения по карточкам тоже меняют общий чат: источник получает тот же
      // отказ, что и на сообщение, а владелец решает.
      backend
        ..emit(
          const ApprovalRequest(
            id: 'a-handoff',
            chatId: 'c1',
            toolName: 'run_command',
            summary: 'ls',
            reason: 'ask',
          ),
        )
        ..emit(
          const UserQuestion(id: 'q-handoff', chatId: 'c1', text: 'continue?'),
        )
        ..emit(
          const EditFileChangesRequest(
            id: 'e-handoff',
            chatId: 'c1',
            files: [],
            shellMayHaveChangedFiles: false,
          ),
        );

      for (final (path, body) in [
        ('/api/v1/approvals/a-handoff/decision', {'action': 'allowOnce'}),
        ('/api/v1/questions/q-handoff/answer', {'answer': 'yes'}),
        ('/api/v1/edit-file-changes/e-handoff/decision', {'choice': 'cancel'}),
      ]) {
        final (blocked, blockedBody) = await _request(
          client,
          sessionBase,
          'PUT',
          path,
          token: _token,
          session: sessionId,
          body: body,
        );
        expect(blocked, HttpStatus.conflict, reason: path);
        expect(
          (jsonDecode(blockedBody) as Map)['error']['code'],
          'chat_handed_off',
          reason: path,
        );

        final (allowed, _) = await _request(
          client,
          sessionBase,
          'PUT',
          path,
          token: _token,
          session: targetSession,
          body: body,
        );
        expect(allowed, HttpStatus.noContent, reason: path);
      }

      // Отказ — остановка, а не изменение чата: опасное действие можно
      // остановить с любого экрана, даже когда чат у другого представления.
      final (denied, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-handoff/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'deny'},
      );
      expect(denied, HttpStatus.noContent);
      expect(backend.decisions.last, ApprovalAction.deny);
    });

    test('mirror handoff follows read-only and can be stopped', () async {
      // Источник публикует позицию ленты: следящий экран получит её в снимке.
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'lastVisibleSeq': 7,
          'presenceRevision': 1,
        },
      );

      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'follow-tablet',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            follow: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'mirror',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'];

      final (acceptedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptedStatus, HttpStatus.ok);

      final (_, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: targetSession,
      );
      final sessions = ((jsonDecode(listBody) as Map)['sessions'] as List)
          .cast<Map>();
      final target = sessions.firstWhere((item) => item['current'] == true);
      final source = sessions.firstWhere(
        (item) => item['id'] == ApiAccessLog.fingerprint(sessionId),
      );
      expect(target['followSession'], ApiAccessLog.fingerprint(sessionId));
      expect(source['lastVisibleSeq'], 7);
      // Наблюдатель сразу получает позицию и чат источника: цепочка экранов не
      // ждёт отдельного heartbeat, а следующий наблюдатель видит то же место.
      expect(target['lastVisibleSeq'], 7);
      expect(target['activeChatId'], 'c1');

      // Наблюдатель не пишет: сервер отклоняет изменение, даже когда чат
      // никому не передан.
      final (blockedStatus, blockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the follower'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      expect(
        (jsonDecode(blockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Создание чата — тоже запись, хотя у нового чата ещё нет id для
      // проверки владельца. Наблюдатель не должен заводить второй чат.
      final (createBlocked, createBlockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats',
        token: _token,
        session: targetSession,
        body: {'hostId': 'local'},
      );
      expect(createBlocked, HttpStatus.conflict);
      expect(
        (jsonDecode(createBlockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Курсор прочтения общий на чат: наблюдатель не должен гасить
      // непрочитанное у источника.
      final (readBlocked, readBlockedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/chats/c1/read',
        token: _token,
        session: targetSession,
        body: {'seq': 7},
      );
      expect(readBlocked, HttpStatus.conflict);
      expect(
        (jsonDecode(readBlockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Источник по-прежнему владеет чатом и может писать.
      final (sourceStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the source'},
      );
      expect(sourceStatus, HttpStatus.accepted);

      final (stopStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/follow',
        token: _token,
        session: targetSession,
      );
      expect(stopStatus, HttpStatus.noContent);

      final (_, stoppedBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: targetSession,
      );
      final stopped = ((jsonDecode(stoppedBody) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((item) => item['current'] == true);
      expect(stopped['followSession'], isNull);

      // После выключения слежения экран снова может писать.
      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'after follow'},
      );
      expect(allowedStatus, HttpStatus.accepted);
    });

    test('workspace handoff moves every open chat', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'openChatIds': ['c1', 'c2'],
          'activeArea': 'projects',
          'activeProjectId': 'p1',
          'presenceRevision': 1,
        },
      );

      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'workspace-phone',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            workspace: true,
            approvalActions: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetJson = jsonDecode(targetBody) as Map;
      final targetSession = targetJson['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'move',
          'workspace': true,
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final requestJson = jsonDecode(requestBody) as Map;
      final handoffId = requestJson['handoffId'] as String;
      final workspace = requestJson['workspace'] as Map;
      expect(workspace['activeChatId'], 'c1');
      expect(workspace['activeArea'], 'projects');
      expect(workspace['activeProjectId'], 'p1');
      expect(
        (workspace['chats'] as List).cast<Map>().map((item) => item['id']),
        ['c1', 'c2'],
      );

      final (acceptStatus, acceptBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptStatus, HttpStatus.ok);
      expect((jsonDecode(acceptBody) as Map)['workspace'], isNotNull);

      // Целевой экран владеет обоими чатами: область переносится целиком, а не
      // только активный чат.
      final (_, targetSnapshot) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: targetSession,
      );
      final targetActive =
          ((jsonDecode(targetSnapshot) as Map)['active'] as List).cast<Map>();
      expect(targetActive.map((item) => item['chatId']), ['c1', 'c2']);
      expect(
        targetActive.every((item) => item['ownedByCurrent'] == true),
        isTrue,
      );

      final (blockedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c2/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the old screen'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c2/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the restored workspace'},
      );
      expect(allowedStatus, HttpStatus.accepted);

      // Отмена возвращает управление всей областью, а не одному чату.
      final (cancelStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/handoff/$handoffId',
        token: _token,
        session: sessionId,
      );
      expect(cancelStatus, HttpStatus.noContent);
      final (_, sourceSnapshot) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: sessionId,
      );
      expect((jsonDecode(sourceSnapshot) as Map)['active'], isEmpty);
    });

    test('workspace handoff needs the target capability', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'plain-phone',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetFingerprint = ApiAccessLog.fingerprint(
        (jsonDecode(targetBody) as Map)['sessionId'] as String,
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'workspace': true,
        },
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'workspace_not_supported',
      );
    });

    test('handoff rejects a target without the capability', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'old-install'},
        body: {'protocol': 1},
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(targetSession),
          'mode': 'move',
        },
      );

      expect(status, HttpStatus.conflict);
      expect(
        (jsonDecode(body) as Map)['error']['code'],
        'handoff_not_supported',
      );
    });

    test('declining a handoff keeps the source in control', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-install'},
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
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(targetSession),
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'] as String;

      final (declineStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/decline',
        token: _token,
        session: targetSession,
      );
      expect(declineStatus, HttpStatus.noContent);

      final (sendStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'still mine'},
      );
      expect(sendStatus, HttpStatus.accepted);
    });

    test('deleting a handed off chat releases it with a reason', () async {
      final (phoneStatus, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(phoneStatus, HttpStatus.ok);
      final phone = (jsonDecode(phoneBody) as Map)['sessionId'] as String;

      // Источник слушает SSE: событие о снятии владения адресовано всем, но
      // проверить причину нужно на живом потоке.
      final sse = await client.getUrl(Uri.parse('$sessionBase/api/v1/events'));
      sse.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final lines = StreamIterator(
        (await sse.close())
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(phone),
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'] as String;
      final (acceptStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: phone,
      );
      expect(acceptStatus, HttpStatus.ok);

      // Удалить чат может владелец: источник получил бы тот же конфликт, что и
      // на сообщение.
      final (deleteStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/chats/c1',
        token: _token,
        session: phone,
      );
      expect(deleteStatus, HttpStatus.ok);

      final ended = await _waitSseEvent(lines, 'handoffEnded');
      expect(ended['chatId'], 'c1');
      expect(ended['reason'], 'chat_deleted');
      await lines.cancel();
    });

    test('delete closes the session', () async {
      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (after, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(after, HttpStatus.gone);
    });

    test('another screen can be removed by its fingerprint', () async {
      final (secondStatus, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'client-install-2'},
        body: {'protocol': 1},
      );
      expect(secondStatus, HttpStatus.ok);
      final secondSessionId =
          (jsonDecode(secondBody) as Map)['sessionId'] as String;
      final fingerprint = ApiAccessLog.fingerprint(secondSessionId);

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/$fingerprint',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: secondSessionId,
      );
      expect(gone, HttpStatus.gone);

      // Текущий экран не пострадал: закрывается ровно одно подключение.
      final (current, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(current, HttpStatus.ok);

      // Повтор по устаревшему списку и неизвестный fingerprint безопасны.
      final (repeated, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/$fingerprint',
        token: _token,
        session: sessionId,
      );
      expect(repeated, HttpStatus.noContent);

      final (unknown, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/unknown1',
        token: _token,
        session: sessionId,
      );
      expect(unknown, HttpStatus.noContent);
    });

    test('device registry carries name, last seen and live sessions', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      final devices = (json['devices'] as List).cast<Map>();
      expect(devices, hasLength(1));
      final device = devices.single;
      expect(device['id'], 'client-install-1');
      expect(device['name'], 'ProbablyWorks · linux');
      expect(device['online'], isTrue);
      expect(device['sessionCount'], 1);
      expect(device['current'], isTrue);
      expect(device['lastSeenAt'], isA<String>());

      final (_, sessionsBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final sessions = (jsonDecode(sessionsBody) as Map)['sessions'] as List;
      expect((sessions.single as Map)['deviceName'], 'ProbablyWorks · linux');
    });

    test('manual control moves attention to the chosen device', () async {
      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'client-install-2',
          'x-client-platform': 'android',
        },
        body: {'protocol': 1},
      );
      final second = jsonDecode(secondBody) as Map;
      expect(second['supportsControl'], isTrue);

      Future<(int, Map)> sessions() async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.ok);
        return (status, jsonDecode(body) as Map);
      }

      final (takeStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/control',
        token: _token,
        session: sessionId,
      );
      expect(takeStatus, HttpStatus.noContent);

      var (_, snapshot) = await sessions();
      Map sessionOf(String clientId) => (snapshot['sessions'] as List)
          .cast<Map>()
          .singleWhere((item) => item['clientId'] == clientId);
      expect(snapshot['controlDeviceKey'], 'client-install-1');
      expect(sessionOf('client-install-1')['control'], isTrue);
      expect(sessionOf('client-install-1')['attention'], isTrue);
      expect(sessionOf('client-install-2')['control'], isFalse);
      expect(sessionOf('client-install-2')['attention'], isFalse);

      final (switchStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(switchStatus, HttpStatus.noContent);

      (_, snapshot) = await sessions();
      expect(sessionOf('client-install-2')['control'], isTrue);
      expect(sessionOf('client-install-2')['attention'], isTrue);
      expect(sessionOf('client-install-1')['control'], isFalse);

      final (releaseStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(releaseStatus, HttpStatus.noContent);

      (_, snapshot) = await sessions();
      expect(snapshot['controlDeviceKey'], isNull);

      final (_, devicesBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      final devices = (jsonDecode(devicesBody) as Map)['devices'] as List;
      expect(
        devices.cast<Map>().every((device) => device['control'] == false),
        isTrue,
      );
    });

    test('manual control rejects unknown and offline devices', () async {
      final (unknown, unknownBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/missing/control',
        token: _token,
        session: sessionId,
      );
      expect(unknown, HttpStatus.notFound);
      expect(
        ((jsonDecode(unknownBody) as Map)['error'] as Map)['code'],
        'device_not_found',
      );

      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'client-install-2',
          'x-client-platform': 'android',
        },
        body: {'protocol': 1},
      );
      final secondSessionId = (jsonDecode(secondBody) as Map)['sessionId'];
      final (deleteStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/session',
        token: _token,
        session: secondSessionId as String,
      );
      expect(deleteStatus, HttpStatus.noContent);

      final (offline, offlineBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(offline, HttpStatus.conflict);
      expect(
        ((jsonDecode(offlineBody) as Map)['error'] as Map)['code'],
        'device_offline',
      );
    });

    test('rejects empty and overlong device names', () async {
      for (final name in ['   ', 'a' * 65]) {
        final (status, body) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1',
          token: _token,
          session: sessionId,
          body: {'name': name},
        );
        expect(status, HttpStatus.badRequest);
        final error = (jsonDecode(body) as Map)['error'] as Map;
        expect(error['code'], 'bad_device_name');
      }

      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1',
        token: _token,
        session: sessionId,
        body: {'name': ' \tРабочий Mac\n '},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['name'], 'Рабочий Mac');
    });

    test('malformed client name header does not break handshake', () async {
      // Сырой `%` не является percent-кодированием: сервер обязан использовать
      // заголовок как есть, а не отвечать 500 на рукопожатии.
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-name': '100%'},
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], isA<String>());
    });

    test('renaming a device survives later handshakes', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1',
        token: _token,
        session: sessionId,
        body: {'name': 'Рабочий Mac'},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['name'], 'Рабочий Mac');

      final (_, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-name': Uri.encodeComponent('Чужое имя'),
        },
        body: {'protocol': 1},
      );
      final handshake = jsonDecode(handshakeBody) as Map;
      expect(handshake['deviceName'], 'Рабочий Mac');

      final (_, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      final device = ((jsonDecode(listBody) as Map)['devices'] as List)
          .cast<Map>()
          .single;
      expect(device['name'], 'Рабочий Mac');
      expect(device['sessionCount'], 2);
    });

    test(
      'device push registration stores a token and syncs the snapshot',
      () async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {'token': 'fcm-token', 'platform': 'linux'},
        );
        expect(status, HttpStatus.ok);
        final push = (jsonDecode(body) as Map)['push'] as Map;
        expect(push['hasToken'], isTrue);
        expect(push['policy'], 'all');
        expect(push['revision'], 1);

        final (listStatus, listBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/devices',
          token: _token,
          session: sessionId,
        );
        expect(listStatus, HttpStatus.ok);
        final device = ((jsonDecode(listBody) as Map)['devices'] as List)
            .cast<Map>()
            .single;
        expect((device['push'] as Map)['hasToken'], isTrue);
      },
    );

    test('device push policy and quiet hours use the form revision', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {
          'policy': 'decisions',
          'quietHours': {
            'enabled': true,
            'startMinutes': 23 * 60,
            'endMinutes': 7 * 60,
            'utcOffsetMinutes': 180,
          },
          'expectedRevision': 1,
        },
      );
      expect(status, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['policy'], 'decisions');
      expect((push['quietHours'] as Map)['startMinutes'], 23 * 60);

      final (conflict, conflictBody) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'policy': 'off', 'expectedRevision': 1},
      );
      expect(conflict, HttpStatus.conflict);
      expect(
        ((jsonDecode(conflictBody) as Map)['error'] as Map)['code'],
        'device_push_conflict',
      );
    });

    test(
      'device push rejects malformed values without echoing the token',
      () async {
        for (final token in ['   ', 'a' * 5000]) {
          final (status, body) = await _request(
            client,
            sessionBase,
            'PUT',
            '/api/v1/client/devices/client-install-1/push',
            token: _token,
            session: sessionId,
            body: {'token': token},
          );
          expect(status, HttpStatus.badRequest);
          if (token.trim().isNotEmpty) {
            expect(body.contains(token.trim()), isFalse);
          }
        }
        final (policyStatus, policyBody) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {'policy': 'some'},
        );
        expect(policyStatus, HttpStatus.badRequest);
        expect(
          ((jsonDecode(policyBody) as Map)['error'] as Map)['code'],
          'bad_device_push_policy',
        );
        final (quietStatus, quietBody) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {
            'quietHours': {'startMinutes': 1440},
          },
        );
        expect(quietStatus, HttpStatus.badRequest);
        expect(
          ((jsonDecode(quietBody) as Map)['error'] as Map)['code'],
          'quiet_start_out_of_range',
        );
      },
    );

    test('device push test and revoke act on one device', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      final (testStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/devices/client-install-1/push/test',
        token: _token,
        session: sessionId,
      );
      expect(testStatus, HttpStatus.noContent);
      expect(devicePushApi.testedDevices, ['client-install-1']);

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);
      final (again, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
      );
      expect(again, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['hasToken'], isFalse);
      expect(push['revokedAt'], isA<String>());
    });

    test('device push keeps the platform and takes the zone offset', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {
          'token': 'fcm-token',
          'platform': 'android',
          'utcOffsetMinutes': 180,
        },
      );
      // Повтор без платформы: это обычный рефреш токена, и он не должен
      // стирать подпись, пришедшую при первом рукопожатии.
      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token-2'},
      );
      expect(status, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['platform'], 'android');
      expect((push['quietHours'] as Map)['utcOffsetMinutes'], 180);

      final (badStatus, badBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token', 'utcOffsetMinutes': 5000},
      );
      expect(badStatus, HttpStatus.badRequest);
      expect(
        ((jsonDecode(badBody) as Map)['error'] as Map)['code'],
        'quiet_offset_out_of_range',
      );
    });

    test('device push rejects an empty device id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices//push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      expect(status, HttpStatus.badRequest);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'bad_device_id',
      );
      final (testStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/devices//push/test',
        token: _token,
        session: sessionId,
      );
      expect(testStatus, HttpStatus.badRequest);
    });

    test('disconnecting a device leaves the current screen alive', () async {
      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      final secondSessionId =
          (jsonDecode(secondBody) as Map)['sessionId'] as String;

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/sessions',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: secondSessionId,
      );
      expect(gone, HttpStatus.gone);
      final (current, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(current, HttpStatus.ok);
    });

    test('pairing trusts devices and can be required for handshakes', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (trustedStatus, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      expect(trustedStatus, HttpStatus.ok);
      final trusted = jsonDecode(trustedBody) as Map;
      expect(trusted['trusted'], isTrue);
      expect(trusted['trustRequired'], isFalse);
      expect(trusted['devicePaired'], isTrue);
      expect(trusted['canPairCurrentDevice'], isFalse);
      final trustedSession = trusted['sessionId'] as String;

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final phoneToken = await _pairDevice(
        client,
        sessionBase,
        token: _token,
        session: trustedSession,
        deviceHeaders: phoneHeaders,
      );
      final (phoneStatus, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      expect(phoneStatus, HttpStatus.ok);
      expect((jsonDecode(phoneBody) as Map)['trusted'], isTrue);

      final (requiredStatus, requiredBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );
      expect(requiredStatus, HttpStatus.ok, reason: requiredBody);
      expect(jsonDecode(requiredBody), containsPair('required', true));

      final (deniedStatus, deniedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'tablet-install'},
        body: {'protocol': 1},
      );
      expect(deniedStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'device_not_trusted',
      );

      final (_, devicesBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: trustedSession,
      );
      final devices = jsonDecode(devicesBody) as Map;
      expect(devices['trustRequired'], isTrue);
      expect(
        (devices['devices'] as List).cast<Map>().every(
          (device) =>
              device['id'] == 'client-install-1' ||
              device['id'] == 'phone-install',
        ),
        isTrue,
      );
      final phone = (devices['devices'] as List).cast<Map>().firstWhere(
        (device) => device['id'] == 'phone-install',
      );
      expect(phone['trusted'], isTrue);
    });

    test('pairing emits devicePaired with the claimed device', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      final trustedSession =
          (jsonDecode(handshakeBody) as Map)['sessionId'] as String;
      final (_, startBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/pairing/start',
        token: _token,
        session: trustedSession,
      );
      final offer = jsonDecode(startBody) as Map;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', trustedSession);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final (claimStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/pairing/claim',
        token: _token,
        headers: phoneHeaders,
        body: {'code': offer['code']},
      );
      expect(claimStatus, HttpStatus.ok);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'devicePaired') break;
        }
      }
      await lines.cancel();

      expect(event, 'devicePaired');
      expect(data, isNotNull);
      expect(data!['pairingId'], offer['id']);
      expect(data['deviceId'], 'phone-install');
      expect(data['deviceName'], isNotEmpty);
      expect(data['trustedAt'], isA<String>());
    });

    test('revoking a device closes sessions and rejects its key', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final phoneToken = await _pairDevice(
        client,
        sessionBase,
        token: _token,
        session: trustedSession,
        deviceHeaders: phoneHeaders,
      );
      final (_, phoneHandshake) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      final phoneSession =
          (jsonDecode(phoneHandshake) as Map)['sessionId'] as String;

      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );

      final (revokeStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/phone-install/trust',
        token: _token,
        session: trustedSession,
      );
      expect(revokeStatus, HttpStatus.ok);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: phoneSession,
      );
      expect(gone, HttpStatus.gone);

      final (denied, deniedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'device_not_trusted',
      );
    });

    test('the last trusted device cannot be revoked while required', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/trust',
        token: _token,
        session: trustedSession,
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'last_trusted_device',
      );
      expect(deviceStore.devices['client-install-1']?.trusted, isTrue);
    });

    test(
      'enabled trust rejects unpaired handshakes even from loopback',
      () async {
        final token = await _pairSelf(
          client,
          sessionBase,
          token: _token,
          session: sessionId,
          deviceHeaders: clientHeaders,
        );
        final (_, trustedBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: clientHeaders,
          body: {'protocol': 1, 'deviceToken': token},
        );
        final trustedSession =
            (jsonDecode(trustedBody) as Map)['sessionId'] as String;
        final (enableStatus, enableBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/devices/trust',
          token: _token,
          session: trustedSession,
          body: {'required': true},
        );
        expect(enableStatus, HttpStatus.ok);
        expect((jsonDecode(enableBody) as Map)['recoveryKey'], isNotEmpty);

        // Все тестовые запросы идут с loopback — исключения для него больше
        // нет.
        final tabletHeaders = {
          ...clientHeaders,
          'x-client-id': 'tablet-install',
          'x-client-platform': 'linux',
        };
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: tabletHeaders,
          body: {'protocol': 1},
        );
        expect(handshakeStatus, HttpStatus.forbidden);
        expect(
          ((jsonDecode(handshakeBody) as Map)['error'] as Map)['code'],
          'device_not_trusted',
        );

        // При включённом требовании самопарение закрыто даже у текущего
        // доверенного окна: новый ключ ставится только кодом.
        final (selfStatus, selfBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/devices/self/pair',
          token: _token,
          session: trustedSession,
          headers: clientHeaders,
        );
        expect(selfStatus, HttpStatus.forbidden);
        expect(
          ((jsonDecode(selfBody) as Map)['error'] as Map)['code'],
          'pairing_not_allowed',
        );
      },
    );

    test('a one-time recovery key opens the fence and is burned', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      final (_, enableBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );
      final recoveryKey =
          (jsonDecode(enableBody) as Map)['recoveryKey'] as String;
      expect(recoveryKey, isNotEmpty);

      final tabletHeaders = {
        ...clientHeaders,
        'x-client-id': 'tablet-install',
        'x-client-platform': 'linux',
      };
      final (lockedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: tabletHeaders,
        body: {'protocol': 1},
      );
      expect(lockedStatus, HttpStatus.forbidden);

      final (badStatus, badBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': 'not-the-key'},
      );
      expect(badStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(badBody) as Map)['error'] as Map)['code'],
        'recovery_key_invalid',
      );

      final (recoverStatus, recoverBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': recoveryKey},
      );
      expect(recoverStatus, HttpStatus.ok);
      expect(jsonDecode(recoverBody), containsPair('required', false));

      final (openedStatus, openedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: tabletHeaders,
        body: {'protocol': 1},
      );
      expect(openedStatus, HttpStatus.ok);
      expect((jsonDecode(openedBody) as Map)['trusted'], isFalse);

      // Ключ одноразовый: повтор после успеха не открывает забор.
      final (reusedStatus, reusedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': recoveryKey},
      );
      expect(reusedStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(reusedBody) as Map)['error'] as Map)['code'],
        'recovery_key_invalid',
      );
    });

    test('pairing the current device works before trust is enabled', () async {
      final store = _FakeClientDeviceStore();
      final localServer = ApiServer(
        backend,
        _token,
        port: 0,
        clientDevices: store,
        clientSessions: ClientSessionRegistry(
          ttl: const Duration(seconds: 60),
          sweepInterval: const Duration(hours: 1),
          now: () => sessionNow,
        ),
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final localBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['trusted'], isFalse);
      expect(handshake['devicePaired'], isFalse);
      expect(handshake['canPairCurrentDevice'], isTrue);
      final localSession = handshake['sessionId'] as String;
      expect(store.devices['client-install-1']?.trusted, isFalse);

      final (selfStatus, selfBody) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/devices/self/pair',
        token: _token,
        session: localSession,
        headers: clientHeaders,
      );
      expect(selfStatus, HttpStatus.ok);
      expect((jsonDecode(selfBody) as Map)['devicePaired'], isTrue);
      expect(store.devices['client-install-1']?.trusted, isTrue);
    });

    test('a lost device key is repaired by pairing again', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      expect(deviceStore.devices['client-install-1']?.trusted, isTrue);

      // Клиент потерял секрет, но запись в реестре ещё доверенная:
      // представление не должно называть себя сопряжённым.
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['trusted'], isFalse);
      expect(handshake['devicePaired'], isFalse);
      expect(handshake['canPairCurrentDevice'], isTrue);

      final replacement = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: handshake['sessionId'] as String,
        deviceHeaders: clientHeaders,
      );
      expect(replacement, isNot(token));
      final (_, afterBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': replacement},
      );
      expect((jsonDecode(afterBody) as Map)['devicePaired'], isTrue);

      // Новый ключ заменил старый: прежний секрет больше не доверенный.
      final (_, staleBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      expect((jsonDecode(staleBody) as Map)['trusted'], isFalse);
    });

    test('degraded trust explains how to get back in', () async {
      final store = _FakeClientDeviceStore()
        ..config = const DeviceTrustConfig(required: true, revision: 4);
      final localServer = ApiServer(
        backend,
        _token,
        port: 0,
        clientDevices: store,
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final localBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.forbidden);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'device_trust_degraded',
      );
    });

    test('a store failure does not reject the device key', () async {
      final store = _FakeClientDeviceStore()..failVerify = true;
      final localServer = ApiServer(
        backend,
        _token,
        port: 0,
        clientDevices: store,
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final (status, body) = await _request(
        client,
        'http://127.0.0.1:$port',
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': 'device-secret'},
      );
      // Отдельный код: клиент по `device_not_trusted` стирает ключ, а сбой
      // хранилища его не отменяет.
      expect(status, HttpStatus.serviceUnavailable);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'device_store_unavailable',
      );
    });

    test('trust setting rejects a stale revision', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      final (firstStatus, firstBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true, 'expectedRevision': 0},
      );
      expect(firstStatus, HttpStatus.ok);
      expect(jsonDecode(firstBody), containsPair('revision', 1));

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': false, 'expectedRevision': 0},
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'trust_revision_conflict',
      );
    });
  });

  test('undo journal exposes the window and applies the undo route', () async {
    backend.undoActions.add(
      ActionUndo(
        id: 'undo1',
        kind: ActionUndoKind.chatDelete,
        targetId: 'c1',
        title: 'Чат',
        createdAt: DateTime.utc(2026, 11, 30, 12),
        expiresAt: DateTime.utc(2026, 11, 30, 12, 0, 30),
      ),
    );

    final (status, body) = await _request(
      client,
      base,
      'GET',
      '/api/v1/actions',
      token: _token,
    );
    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    expect(json['windowSeconds'], 30);
    expect(((json['actions'] as List).single as Map)['kind'], 'chatDelete');

    final (undoStatus, undoBody) = await _request(
      client,
      base,
      'POST',
      '/api/v1/actions/undo1/undo',
      token: _token,
    );
    expect(undoStatus, HttpStatus.ok);
    expect((jsonDecode(undoBody) as Map)['actions'], isEmpty);
    expect(backend.undoActions, isEmpty);
  });
}

/// Адресные push-настройки в памяти: без SQLite и хранилища секретов.
final class _FakeDevicePushStore implements DevicePushStore {
  final registrations = <String, DevicePushRegistration>{};
  final tokens = <String, String>{};

  @override
  Future<List<DevicePushRegistration>> list() async =>
      registrations.values.toList();

  @override
  Future<DevicePushRegistration?> get(String deviceId) async =>
      registrations[deviceId];

  @override
  Future<DevicePushRegistration> registerToken({
    required String deviceId,
    required String token,
    required String platform,
    int? utcOffsetMinutes,
    required DateTime at,
  }) async {
    final existing = registrations[deviceId];
    final registration = DevicePushRegistration(
      deviceId: deviceId,
      policy: existing?.policy ?? DevicePushPolicy.all,
      quietHours: DeviceQuietHours(
        enabled: existing?.quietHours.enabled ?? false,
        startMinutes: existing?.quietHours.startMinutes ?? 22 * 60,
        endMinutes: existing?.quietHours.endMinutes ?? 8 * 60,
        utcOffsetMinutes:
            utcOffsetMinutes ?? existing?.quietHours.utcOffsetMinutes ?? 0,
      ),
      hasToken: true,
      revision: (existing?.revision ?? 0) + 1,
      platform: platform.isEmpty ? (existing?.platform ?? '') : platform,
      tokenUpdatedAt: at,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    tokens[deviceId] = token;
    return registration;
  }

  @override
  Future<DevicePushRegistration> savePreferences({
    required String deviceId,
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    required DateTime at,
    int? expectedRevision,
  }) async {
    final existing = registrations[deviceId];
    if (expectedRevision != null &&
        expectedRevision != (existing?.revision ?? 0)) {
      throw const AgentApiException(
        409,
        'device_push_conflict',
        'device push settings were changed by another client',
      );
    }
    final registration = DevicePushRegistration(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      hasToken: existing?.hasToken ?? false,
      revision: (existing?.revision ?? 0) + 1,
      platform: existing?.platform ?? '',
      tokenUpdatedAt: existing?.tokenUpdatedAt,
      revokedAt: existing?.revokedAt,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    return registration;
  }

  @override
  Future<DevicePushRegistration?> revokeToken({
    required String deviceId,
    required DateTime at,
  }) async {
    final existing = registrations[deviceId];
    if (existing == null) return null;
    final registration = existing.copyWith(
      hasToken: false,
      revision: existing.revision + 1,
      revokedAt: at,
      updatedAt: at,
    );
    registrations[deviceId] = registration;
    tokens.remove(deviceId);
    return registration;
  }

  @override
  Future<List<DevicePushTarget>> targets() async => [
    for (final entry in registrations.entries)
      if (entry.value.hasToken && tokens[entry.key] != null)
        DevicePushTarget(registration: entry.value, token: tokens[entry.key]!),
  ];

  @override
  Future<String?> tokenFor(String deviceId) async => tokens[deviceId];
}

/// API адресного push в памяти: сервер проверяет маршруты и конфликты.
final class _FakeDevicePushApi implements DevicePushApi {
  _FakeDevicePushApi(this.store);

  final _FakeDevicePushStore store;
  final testedDevices = <String>[];

  @override
  bool get supportsDevicePush => true;

  @override
  Future<DevicePushRegistration?> devicePush(String deviceId) =>
      store.get(deviceId);

  @override
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    await store.registerToken(
      deviceId: deviceId,
      token: token,
      platform: platform,
      utcOffsetMinutes: utcOffsetMinutes,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    await store.savePreferences(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      expectedRevision: expectedRevision,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> revokeDevicePushToken(String deviceId) async {
    await store.revokeToken(
      deviceId: deviceId,
      at: DateTime.utc(2026, 11, 24, 12),
    );
  }

  @override
  Future<void> testDevicePush(String deviceId) async {
    if (await store.tokenFor(deviceId) == null) {
      throw const AgentApiException(
        409,
        'device_push_not_configured',
        'device push token is not registered',
      );
    }
    testedDevices.add(deviceId);
  }
}

/// Реестр устройств в памяти: тесты сервера не поднимают SQLite.
final class _FakeClientDeviceStore implements ClientDeviceStore {
  final devices = <String, ClientDevice>{};
  final credentials = <String, String>{};
  DeviceTrustConfig config = const DeviceTrustConfig();
  var recoveryHash = '';

  /// Имитирует сбой хранилища при проверке ключа.
  var failVerify = false;

  @override
  Future<List<ClientDevice>> list() async => devices.values.toList();

  @override
  Future<ClientDevice> recordSeen({
    required String id,
    required String name,
    required String platform,
    required String app,
    required String appVersion,
    required DateTime lastSeenAt,
    DeviceCapabilities? capabilities,
    int? capabilitiesRevision,
  }) async {
    final existing = devices[id];
    final fallback = ClientDevice.fallbackName(app: app, platform: platform);
    final headerName = ClientDevice.sanitizeName(name);
    final String nextName;
    if (existing != null && existing.nameCustom) {
      nextName = existing.name;
    } else if (headerName.isNotEmpty) {
      nextName = headerName;
    } else if (existing != null && existing.name.isNotEmpty) {
      nextName = existing.name;
    } else {
      nextName = fallback;
    }
    final device = ClientDevice(
      id: id,
      name: nextName,
      nameCustom: existing?.nameCustom ?? false,
      platform: platform,
      app: app,
      appVersion: appVersion,
      firstSeenAt: existing?.firstSeenAt ?? lastSeenAt,
      lastSeenAt: existing != null && existing.lastSeenAt.isAfter(lastSeenAt)
          ? existing.lastSeenAt
          : lastSeenAt,
      capabilities:
          capabilities != null &&
              capabilitiesRevision != null &&
              capabilitiesRevision < (existing?.capabilitiesRevision ?? 0)
          ? existing?.capabilities
          : capabilities ?? existing?.capabilities,
      capabilitiesRevision:
          capabilities != null &&
              capabilitiesRevision != null &&
              capabilitiesRevision > (existing?.capabilitiesRevision ?? 0)
          ? capabilitiesRevision
          : existing?.capabilitiesRevision ?? 0,
      approvalPolicy: existing?.approvalPolicy ?? DeviceApprovalPolicy.none,
      approvalPolicyRevision: existing?.approvalPolicyRevision ?? 0,
      trusted: existing?.trusted ?? false,
      trustedAt: existing?.trustedAt,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> updateCapabilities({
    required String id,
    required DeviceCapabilities capabilities,
    required int revision,
    required DateTime at,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    if (revision <= existing.capabilitiesRevision) return existing;
    final updated = existing.copyWith(
      capabilities: capabilities,
      capabilitiesRevision: revision,
      lastSeenAt: at.isAfter(existing.lastSeenAt) ? at : existing.lastSeenAt,
    );
    devices[id] = updated;
    return updated;
  }

  @override
  Future<ClientDevice?> rename(String id, String name) async {
    final existing = devices[id];
    if (existing == null) return null;
    final renamed = ClientDevice(
      id: existing.id,
      name: ClientDevice.sanitizeName(name),
      nameCustom: true,
      platform: existing.platform,
      app: existing.app,
      appVersion: existing.appVersion,
      firstSeenAt: existing.firstSeenAt,
      lastSeenAt: existing.lastSeenAt,
      capabilities: existing.capabilities,
      capabilitiesRevision: existing.capabilitiesRevision,
      approvalPolicy: existing.approvalPolicy,
      approvalPolicyRevision: existing.approvalPolicyRevision,
      trusted: existing.trusted,
      trustedAt: existing.trustedAt,
    );
    devices[id] = renamed;
    return renamed;
  }

  @override
  Future<void> touch(String id, DateTime lastSeenAt) async {
    final existing = devices[id];
    if (existing == null || existing.lastSeenAt.isAfter(lastSeenAt)) return;
    devices[id] = ClientDevice(
      id: existing.id,
      name: existing.name,
      nameCustom: existing.nameCustom,
      platform: existing.platform,
      app: existing.app,
      appVersion: existing.appVersion,
      firstSeenAt: existing.firstSeenAt,
      lastSeenAt: lastSeenAt,
      capabilities: existing.capabilities,
      capabilitiesRevision: existing.capabilitiesRevision,
      approvalPolicy: existing.approvalPolicy,
      approvalPolicyRevision: existing.approvalPolicyRevision,
      trusted: existing.trusted,
      trustedAt: existing.trustedAt,
    );
  }

  @override
  Future<ClientDevice?> setTrust({
    required String id,
    required String credentialHash,
    required DateTime at,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    credentials[id] = credentialHash;
    final device = existing.copyWith(
      trusted: true,
      trustedAt: at,
      approvalPolicy: DeviceApprovalPolicy.safe,
      approvalPolicyRevision: existing.approvalPolicyRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> setApprovalPolicy({
    required String id,
    required DeviceApprovalPolicy policy,
    required int expectedRevision,
  }) async {
    final existing = devices[id];
    if (existing == null) return null;
    if (existing.approvalPolicyRevision != expectedRevision) {
      throw DeviceApprovalPolicyRevisionConflict(
        existing.approvalPolicyRevision,
      );
    }
    final device = existing.copyWith(
      approvalPolicy: policy,
      approvalPolicyRevision: expectedRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<ClientDevice?> revokeTrust(String id) async {
    final existing = devices[id];
    if (existing == null) return null;
    credentials.remove(id);
    final device = existing.copyWith(
      trusted: false,
      approvalPolicy: DeviceApprovalPolicy.none,
      approvalPolicyRevision: existing.approvalPolicyRevision + 1,
    );
    devices[id] = device;
    return device;
  }

  @override
  Future<bool> verifyTrust(String id, String credentialHash) async {
    if (failVerify) throw StateError('device store is busy');
    return credentials[id] == credentialHash;
  }

  @override
  Future<bool> isTrusted(String id) async => devices[id]?.trusted ?? false;

  @override
  Future<bool> hasTrustedDevices({String? exceptId}) async =>
      devices.values.any((device) => device.trusted && device.id != exceptId);

  @override
  Future<DeviceTrustConfig> trustConfig() async => config;

  @override
  Future<DeviceTrustConfig> setTrustRequired({
    required bool required,
    int? expectedRevision,
    String? recoveryHash,
    bool clearRecovery = false,
  }) async {
    if (expectedRevision != null && expectedRevision != config.revision) {
      throw DeviceTrustRevisionConflict(config.revision);
    }
    if (clearRecovery) {
      this.recoveryHash = '';
    } else if (recoveryHash != null) {
      this.recoveryHash = recoveryHash;
    }
    config = DeviceTrustConfig(
      required: required,
      revision: config.revision + 1,
      recoveryKeySet: this.recoveryHash.isNotEmpty,
    );
    return config;
  }

  @override
  Future<bool> hasRecoveryKey() async => recoveryHash.isNotEmpty;

  @override
  Future<bool> verifyRecoveryKey(String hash) async =>
      recoveryHash.isNotEmpty && recoveryHash == hash;
}

/// Сопрягает устройство с сервером и возвращает выданный секрет.
///
/// Код открывается из уже действующей сессии, а гасится заголовками нового
/// устройства: так же поступает настоящий клиент.
Future<String> _pairDevice(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required Map<String, String> deviceHeaders,
}) async {
  final (startStatus, startBody) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/pairing/start',
    token: token,
    session: session,
  );
  expect(startStatus, HttpStatus.ok);
  final code = (jsonDecode(startBody) as Map)['code'] as String;
  final (claimStatus, claimBody) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/pairing/claim',
    token: token,
    headers: deviceHeaders,
    body: {'code': code},
  );
  expect(claimStatus, HttpStatus.ok);
  return (jsonDecode(claimBody) as Map)['deviceToken'] as String;
}

/// Сопрягает текущее устройство без кода и возвращает выданный секрет.
Future<String> _pairSelf(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required Map<String, String> deviceHeaders,
}) async {
  final (status, body) = await _request(
    client,
    base,
    'POST',
    '/api/v1/client/devices/self/pair',
    token: token,
    session: session,
    headers: deviceHeaders,
  );
  expect(status, HttpStatus.ok);
  return (jsonDecode(body) as Map)['deviceToken'] as String;
}

/// Меняет политику подтверждений устройства через отдельный маршрут.
Future<(int, String)> _setApprovalPolicy(
  HttpClient client,
  String base, {
  required String token,
  required String session,
  required String deviceId,
  required DeviceApprovalPolicy policy,
  required int expectedRevision,
  bool bootstrap = false,
  String? localToken = _localBootstrapToken,
}) => _request(
  client,
  base,
  'PUT',
  '/api/v1/client/devices/$deviceId/approval-policy',
  token: token,
  session: session,
  body: {
    'approvalPolicy': policy.wireName,
    'expectedRevision': expectedRevision,
    if (bootstrap) 'bootstrap': true,
    if (bootstrap && localToken != null) 'localToken': localToken,
  },
);

/// Ждёт в SSE-потоке событие [name] и возвращает его `data`.
///
/// Поток живой: между событиями приходят ping-комментарии и чужие события,
/// поэтому пропускать нужно всё, что не совпало с именем.
Future<Map<String, dynamic>> _waitSseEvent(
  StreamIterator<String> lines,
  String name,
) async {
  String? current;
  while (await lines.moveNext()) {
    final line = lines.current;
    if (line.startsWith('event:')) {
      current = line.replaceFirst('event:', '').trim();
    } else if (line.startsWith('data:') && current != null) {
      final data = Map<String, dynamic>.from(
        jsonDecode(line.replaceFirst('data:', '').trim()) as Map,
      );
      if (current == name) return data;
    }
  }
  fail('SSE закрылся до события $name');
}

Future<(int, String)> _request(
  HttpClient client,
  String base,
  String method,
  String path, {
  String? token,
  String? session,
  Map<String, String>? headers,
  Object? body,
  String? rawBody,
}) async {
  final request = await client.openUrl(method, Uri.parse('$base$path'));
  if (token != null) {
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (session != null) {
    request.headers.set('x-client-session', session);
  }
  for (final entry in headers?.entries ?? const <MapEntry<String, String>>[]) {
    request.headers.set(entry.key, entry.value);
  }
  if (body != null) {
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
  }
  if (rawBody != null) {
    // Нужно для тел, которые jsonEncode не воспроизводит, например 1e400:
    // бесконечность нельзя закодировать, но её понимает разбор на сервере.
    request.headers.contentType = ContentType.json;
    request.write(rawBody);
  }
  final response = await request.close();
  return (response.statusCode, await utf8.decoder.bind(response).join());
}

final class _FakeBackend
    implements
        AgentApi,
        InteractionEventsApi,
        ApprovalLookupApi,
        InteractionLookupApi,
        AttentionApi,
        AttentionDigestApi,
        AttentionSnoozeApi,
        AttentionPauseApi,
        SideChatsApi,
        UndoApi {
  final _events = StreamController<AgentEvent>.broadcast();
  final _approvals = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editChanges = StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _interactionDrafts =
      StreamController<InteractionDraftChange>.broadcast();
  final _attention = StreamController<AttentionSnapshot>.broadcast();
  final _attentionDue = StreamController<String>.broadcast();
  final _pauseDigest = StreamController<AttentionDigest>.broadcast();
  final _undo = StreamController<List<ActionUndo>>.broadcast();
  final undoActions = <ActionUndo>[];
  AttentionSnapshot attentionValue = AttentionSnapshot.empty;
  AttentionDigest digestValue = AttentionDigest.empty;
  final dismissedAttention = <String>[];
  final snoozed = <(String, DateTime)>[];
  final unsnoozed = <String>[];
  final paused = <(DateTime, NotificationPauseReason)>[];
  var resumed = 0;
  final sent = <(String, String, bool)>[];
  final sentKinds = <QueuedPromptKind>[];
  final sentAttachments = <List<AttachmentRef>>[];
  final clientMessageIds = <String?>[];
  final decisions = <ApprovalAction>[];
  final approvalsById = <String, ApprovalRequest>{};
  final questionsById = <String, UserQuestion>{};
  final editChangesById = <String, EditFileChangesRequest>{};
  final answers = <String?>[];
  int pendingTasks = 0;
  bool? copiedPendingTasks;
  String? forkedUntilMessageId;
  String? sideChatMessageId;
  String? sideChatTitle;
  String? updatedTitle;
  String? updatedModel;
  PolicyMode? updatedPolicy;
  String? updatedWorkspace;
  String? savedChatId;
  String? savedChatTitle;
  final choices = <EditFileChangesChoice>[];
  final sentOrigins = <ActionOrigin?>[];
  final stopOrigins = <ActionOrigin?>[];
  final decisionOrigins = <ActionOrigin?>[];
  final answerOrigins = <ActionOrigin?>[];
  final choiceOrigins = <ActionOrigin?>[];
  var opened = 0;
  var stopped = 0;
  List<String> deletedChatIds = const [];
  final searchQueries = <SearchQuery>[];
  var lastReadSeq = 0;
  var readRevision = 0;
  var lastMessageSeq = 3;
  var unreadCount = 2;

  /// Хук для проверки порядка событий: вызывается внутри `updateChat`.
  void Function()? onUpdateChat;
  Completer<void>? chatsGate;
  Completer<void>? chatsStarted;
  Object? chatsError;

  final _chat = Chat(
    id: 'c1',
    hostId: 'local',
    title: 'Test chat',
    createdAt: DateTime(2026, 11, 11),
    updatedAt: DateTime(2026, 11, 11),
  );

  Chat get _chatWithRead => _chat.copyWith(
    lastReadSeq: lastReadSeq,
    readRevision: readRevision,
    lastMessageSeq: lastMessageSeq,
    unreadCount: unreadCount,
  );

  void emit(Object event) {
    switch (event) {
      case AgentEvent value:
        _events.add(value);
      case ApprovalRequest value:
        approvalsById[value.id] = value;
        _approvals.add(value);
      case UserQuestion value:
        questionsById[value.id] = value;
        _questions.add(value);
      case EditFileChangesRequest value:
        editChangesById[value.id] = value;
        _editChanges.add(value);
      case InteractionResolution value:
        _resolutions.add(value);
    }
  }

  Future<void> dispose() async {
    await _events.close();
    await _approvals.close();
    await _questions.close();
    await _editChanges.close();
    await _resolutions.close();
    await _interactionDrafts.close();
    await _attention.close();
    await _attentionDue.close();
    await _pauseDigest.close();
    await _undo.close();
  }

  @override
  Future<AttentionSnapshot> attention() async => attentionValue;

  @override
  Future<AttentionDigest> attentionDigest() async => digestValue;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _attention.stream;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    dismissedAttention.add(chatId);
  }

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) async {
    snoozed.add((chatId, until));
  }

  @override
  Future<void> unsnoozeAttention(String chatId) async {
    unsnoozed.add(chatId);
  }

  @override
  bool get supportsSnooze => true;

  @override
  Stream<String> get attentionDue => _attentionDue.stream;

  void emitDue(String chatId) => _attentionDue.add(chatId);

  @override
  bool get supportsPause => true;

  @override
  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async => paused.add((until, reason));

  @override
  Future<void> resumeNotifications() async => resumed++;

  @override
  Stream<AttentionDigest> get pauseDigestDue => _pauseDigest.stream;

  void emitPauseDigest(AttentionDigest digest) => _pauseDigest.add(digest);

  void emitInteractionDraft(InteractionDraftChange change) =>
      _interactionDrafts.add(change);

  /// Публикует снимок входящих так же, как это делает живой сервис.
  void emitAttention(AttentionSnapshot snapshot) {
    attentionValue = snapshot;
    _attention.add(snapshot);
  }

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream<AgentStatus>.empty();

  @override
  Future<bool> checkConnection() async => true;

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  Stream<List<Chat>> watchChats() => Stream.value([_chat]);

  @override
  Stream<List<Host>> watchHosts() => Stream.value(const []);

  @override
  Future<List<Host>> hosts() async => [
    Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      systemLabel: 'Ubuntu 24.04.1 LTS',
      createdAt: DateTime(2026, 11, 11),
      updatedAt: DateTime(2026, 11, 11),
      lastCheckAt: DateTime(2026, 11, 11, 12, 30),
      lastLatencyMs: 12,
    ),
  ];

  @override
  Future<List<Chat>> chats() async {
    if (chatsStarted != null && !chatsStarted!.isCompleted) {
      chatsStarted!.complete();
    }
    final gate = chatsGate;
    if (gate != null) await gate.future;
    final error = chatsError;
    if (error != null) throw error;
    return [_chatWithRead];
  }

  @override
  Future<List<SearchHit>> search(SearchQuery query) async {
    searchQueries.add(query);
    return const [
      SearchHit(
        kind: SearchHitKind.message,
        title: 'alpha result',
        chatId: 'c1',
        chatTitle: 'Test chat',
        projectId: 'p1',
        messageId: 'm1',
        seq: 3,
        snippet: 'alpha result',
        score: 0.9,
      ),
    ];
  }

  @override
  Future<void> saveChat(Chat chat) async {
    savedChatId = chat.id;
    savedChatTitle = chat.title;
  }

  @override
  Future<void> renameChat(String chatId, String title) => Future<void>.value();

  @override
  Future<void> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    onUpdateChat?.call();
    updatedTitle = title;
    updatedModel = model;
    updatedPolicy = policyMode;
    updatedWorkspace = workspace;
  }

  @override
  Future<Chat?> forkChat(
    String chatId, {
    String? title,
    String? untilMessageId,
    bool copyPendingTasks = false,
  }) async {
    copiedPendingTasks = copyPendingTasks;
    forkedUntilMessageId = untilMessageId;
    return _chat;
  }

  String? countsUntilMessageId;

  @override
  Future<int> pendingScheduledTasks(
    String chatId, {
    String? untilMessageId,
  }) async {
    countsUntilMessageId = untilMessageId;
    return pendingTasks;
  }

  @override
  bool get supportsSideChats => true;

  @override
  Future<Chat?> createSideChat(
    String chatId, {
    required String messageId,
    String? title,
  }) async {
    sideChatMessageId = messageId;
    sideChatTitle = title;
    return _chat.copyWith(
      id: 'side1',
      kind: ChatKind.side,
      parentChatId: chatId,
      rootChatId: chatId,
      depth: 1,
      originMessageId: messageId,
      title: title ?? _chat.title,
    );
  }

  @override
  Future<List<Chat>> sideChats(String chatId) async => [
    _chat.copyWith(
      id: 'side1',
      kind: ChatKind.side,
      parentChatId: chatId,
      rootChatId: chatId,
      depth: 1,
      originMessageId: 'a1',
      title: 'Side',
    ),
  ];

  @override
  bool get supportsUndo => true;

  @override
  Stream<List<ActionUndo>> get undoChanges => _undo.stream;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async =>
      List<ActionUndo>.unmodifiable(undoActions);

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    undoActions.removeWhere((action) => action.id == id);
    _undo.add(List<ActionUndo>.of(undoActions));
  }

  @override
  Future<List<String>> deleteChat(
    String chatId, {
    ActionOrigin? origin,
  }) async => deletedChatIds.isEmpty ? [chatId] : deletedChatIds;

  @override
  Future<Chat> createChat(String hostId) async {
    if (hostId != 'local') {
      throw AgentApiException(404, 'host_not_found', 'host $hostId not found');
    }
    return Chat(
      id: 'c2',
      hostId: hostId,
      title: '',
      createdAt: DateTime(2026, 11, 11),
      updatedAt: DateTime(2026, 11, 11),
    );
  }

  @override
  Future<Chat> markChatRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async {
    if (chatId != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $chatId not found');
    }
    if (expectedRevision != null && expectedRevision != readRevision) {
      throw const AgentApiException(
        409,
        'read_conflict',
        'read cursor revision changed',
      );
    }
    final target = seq > lastMessageSeq ? lastMessageSeq : seq;
    if (target > lastReadSeq) {
      lastReadSeq = target;
      unreadCount = 0;
      readRevision++;
    }
    return _chatWithRead;
  }

  @override
  Future<Chat?> chat(String id) async {
    if (id == 'c1') return _chatWithRead;
    if (id == 'c2') {
      return Chat(
        id: 'c2',
        hostId: 'local',
        title: 'Review the build',
        createdAt: DateTime(2026, 11, 11),
        updatedAt: DateTime(2026, 11, 11),
      );
    }
    return null;
  }

  @override
  Future<List<ChatMessage>> messages(String id) async {
    if (id != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $id not found');
    }
    return [
      ChatMessage(
        id: 'm1',
        chatId: id,
        seq: 1,
        role: MessageRole.user,
        createdAt: DateTime(2026, 11, 11),
        text: 'hello',
      ),
    ];
  }

  @override
  Future<List<ToolRun>> runs(String id) async {
    if (id != 'c1') {
      throw AgentApiException(404, 'chat_not_found', 'chat $id not found');
    }
    return const [];
  }

  @override
  Future<void> openChat(String id) async {
    opened++;
  }

  @override
  Future<void> send(
    String chatId,
    String text, {
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    String? clientMessageId,
    ActionOrigin? origin,
  }) async {
    sent.add((chatId, text, sendNow));
    sentAttachments.add(attachments);
    clientMessageIds.add(clientMessageId);
    sentOrigins.add(origin);
    sentKinds.add(kind);
  }

  @override
  Future<void> stop(
    String chatId, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    stopped++;
    stopOrigins.add(origin);
  }

  @override
  Future<void> pause(String chatId, {ActionOrigin? origin}) =>
      Future<void>.value();

  @override
  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    decisions.add(action);
    decisionOrigins.add(origin);
  }

  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) async {
    answers.add(text);
    answerOrigins.add(origin);
  }

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) async {
    choices.add(choice);
    choiceOrigins.add(origin);
  }

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) async => const [
    ApprovalRequest(
      id: 'a1',
      chatId: 'c1',
      toolName: 'run_command',
      summary: 'ls',
      reason: 'ask',
      diff: '@@ -1 +1 @@\n-old\n+new',
    ),
  ];

  @override
  ApprovalRequest? pendingApproval(String id) => approvalsById[id];

  @override
  UserQuestion? pendingQuestion(String id) => questionsById[id];

  @override
  EditFileChangesRequest? pendingEditFileChangesRequest(String id) =>
      editChangesById[id];

  @override
  Future<List<UserQuestion>> pendingQuestions(String chatId) async => const [
    UserQuestion(id: 'q1', chatId: 'c1', text: 'continue?'),
  ];

  @override
  Future<List<EditFileChangesRequest>> pendingEditFileChanges(
    String chatId,
  ) async => const [];

  @override
  Future<void> resumeAfterRestart() => Future<void>.value();

  @override
  Stream<AgentEvent> get events => _events.stream;

  @override
  Stream<ApprovalRequest> get approvals => _approvals.stream;

  @override
  Stream<UserQuestion> get questions => _questions.stream;

  @override
  Stream<EditFileChangesRequest> get editChanges => _editChanges.stream;

  @override
  Stream<InteractionResolution> get resolutions => _resolutions.stream;

  @override
  Stream<InteractionDraftChange> get interactionDrafts =>
      _interactionDrafts.stream;
}

final class _FakeSecurityAudit implements SecurityAuditApi {
  SecurityRunMode? mode;

  @override
  Future<SecurityReport> run({
    SecurityRunMode mode = SecurityRunMode.gui,
  }) async {
    this.mode = mode;
    return SecurityReport(
      generatedAt: DateTime.utc(2026, 11, 12, 10, 0),
      mode: mode,
      platform: 'test',
      status: SecurityStatus.baseline,
      findings: const [
        SecurityFinding(
          code: SecurityFindingCode.headlessApi,
          severity: SecuritySeverity.info,
        ),
      ],
    );
  }
}

final class _FakePlugins implements PluginApi {
  var busy = false;
  Set<String>? lastIds;
  bool? lastEnabled;
  Map<String, Object?>? savedSettings;

  @override
  Future<PluginSnapshot> pluginSnapshot() async => const PluginSnapshot(
    plugins: [
      PluginDescriptor(id: 'first', dependsOn: {}, defaultEnabled: false),
      PluginDescriptor(
        id: 'second',
        dependsOn: {'first'},
        defaultEnabled: false,
      ),
    ],
    enabled: {'first'},
  );

  @override
  Future<Set<String>> missingDependencies(String id) async =>
      id == 'second' ? {'first'} : {};

  @override
  Future<Set<String>> dependents(String id) async =>
      id == 'first' ? {'second'} : {};

  @override
  Future<void> setEnabled(
    Set<String> ids, {
    required bool enabled,
    int? expectedRevision,
  }) async {
    if (busy) {
      throw const AgentApiException(
        409,
        'agent_busy',
        'cannot change plugins while the agent is running',
      );
    }
    lastIds = ids;
    lastEnabled = enabled;
  }

  @override
  plugins.PluginSettings settingsFor(String id) => _FakePluginSettings(this);

  @override
  Future<void> refresh() => Future<void>.value();
}

final class _FakePluginSettings implements plugins.PluginSettings {
  _FakePluginSettings(this._api);

  final _FakePlugins _api;

  @override
  Future<Map<String, Object?>> read() async => {'version': 1};

  @override
  Future<void> save(Map<String, Object?> value) async {
    _api.savedSettings = value;
  }

  @override
  Future<bool> hasSecret(String name) async => false;

  @override
  Future<void> writeSecret(String name, String? value) => Future<void>.value();
}

final class _FakePush implements PushApi {
  PushSettings? saved;
  String? token;
  var tested = false;
  var busy = false;

  @override
  Future<PushSettings> pushSettings() async => const PushSettings();

  @override
  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    saved = settings;
    this.token = token;
  }

  @override
  Future<void> testPush() async {
    if (busy) {
      throw const AgentApiException(
        409,
        'push_not_configured',
        'configure push relay URL and token first',
      );
    }
    tested = true;
  }
}

/// ChatApi с живым брокером: маршруты черновиков карточек не требуют
/// остальных возможностей чата.
final class _InteractionChatApi implements ChatApi {
  _InteractionChatApi(this.broker);

  @override
  final InteractionsStore broker;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is used only for card draft routes');
}

/// Минимальный адаптер брокера для HTTP-теста.
final class _BrokerInteractions implements InteractionsStore {
  _BrokerInteractions(this.broker);

  final InteractionBroker broker;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _saved(
    broker.saveQuestionDraft(
      questionId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'question_not_found',
  );

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async => _saved(
    broker.saveApprovalDraft(
      requestId,
      text,
      expectedRevision: expectedRevision,
      author: author,
    ),
    missingCode: 'approval_not_found',
  );

  InteractionDraft _saved(
    InteractionDraftSaveResult result, {
    required String missingCode,
  }) => switch (result) {
    InteractionDraftSaved(:final draft) => draft,
    InteractionDraftStale() => throw const AgentApiException(
      409,
      'draft_conflict',
      'draft revision changed',
    ),
    InteractionDraftMissing() => throw AgentApiException(
      404,
      missingCode,
      'card is already closed',
    ),
  };

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('only card draft methods are used');
}

final class _FakeDraftChatApi implements ChatApi {
  _FakeDraftChatApi(this.store);

  final _FakeDraftStore store;

  @override
  ChatStore get chatStore => store;

  @override
  Future<AppLimits> limits() async => AppLimits.defaults;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in draft tests');
}

/// ChatApi только с очередью: HTTP-маршруты очереди не ходят в остальные методы.
final class _FakeQueueChatApi implements ChatApi {
  _FakeQueueChatApi(this.queueSession);

  final _FakeQueueSession queueSession;

  @override
  ChatSessionApi session(String chatId) => queueSession;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is used only for queue routes');
}

/// Очередь с ревизией: проверяет, что маршрут передаёт id и ожидаемую ревизию.
final class _FakeQueueSession implements ChatSessionApi {
  final items = <QueuedPrompt>[
    const QueuedPrompt.user('a', id: 'q1'),
    const QueuedPrompt.user('b', id: 'q2'),
    const QueuedPrompt.user('c', id: 'q3'),
  ];
  var revision = 3;
  var pauseRequests = 0;
  final pauseOrigins = <ActionOrigin?>[];

  /// Идёт ли ход: пауза без хода не принимается.
  var running = false;
  var _pauseRequested = false;

  @override
  bool get isRunning => running;

  @override
  TurnSnapshot get turnSnapshot =>
      TurnSnapshot(pauseRequested: _pauseRequested);

  @override
  List<QueuedPrompt> get queue => List.unmodifiable(items);

  @override
  int get queueRevision => revision;

  @override
  Future<void> pause({ActionOrigin? origin}) async {
    pauseRequests++;
    pauseOrigins.add(origin);
    if (running) _pauseRequested = true;
  }

  @override
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision != revision) return false;
    final index = items.indexWhere((item) => item.id == itemId);
    if (index < 0) return false;
    items.insert(0, items.removeAt(index));
    revision++;
    return true;
  }

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) async {
    if (expectedRevision != revision) return null;
    final index = items.indexWhere((item) => item.id == itemId);
    if (index < 0) return null;
    revision++;
    return items.removeAt(index);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('only queue methods are used in queue tests');
}

final class _FakeDraftStore implements ChatStore, DraftCrdtPersistence {
  var revision = 0;
  var crdtRevision = 0;
  var crdt = DraftCrdtState.empty();
  final drafts = <String, ChatDraft>{};
  Map<String, ChatDraft> edits = {};

  /// Черновик основного чата. Остальные цели deposit проверяются через
  /// [draftFor]: один и тот же store обслуживает несколько чатов.
  ChatDraft? get draft => drafts['c1'];

  set draft(ChatDraft? value) {
    if (value == null) {
      drafts.remove('c1');
    } else {
      drafts['c1'] = value;
    }
  }

  ChatDraft draftFor(String chatId) => drafts[chatId] ?? ChatDraft.empty;

  @override
  Future<Chat?> chat(String id) async => Chat(
    id: id,
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime.utc(2026, 11, 11),
    updatedAt: DateTime.utc(2026, 11, 11),
    draft: draftFor(id),
    messageEdits: edits,
    draftRevision: revision,
    draftCrdtRevision: crdtRevision,
    draftCrdt: crdt,
  );

  @override
  Future<List<ChatMessage>> messages(String id) async => const [];

  @override
  Future<List<ToolRun>> toolRunsForChat(String id) async => const [];

  @override
  Future<void> createChat(Chat chat) => Future<void>.value();

  @override
  Future<void> saveChat(Chat chat) => Future<void>.value();

  @override
  Future<Chat> updateChat(
    String chatId, {
    String? title,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool workspaceSpecified = false,
    int? expectedRevision,
  }) async => throw UnimplementedError();

  @override
  Stream<String> watchDraftChanges() => const Stream.empty();

  @override
  Future<Chat> markRead(
    String chatId, {
    required int seq,
    int? expectedRevision,
  }) async => (await chat(chatId))!.copyWith(lastReadSeq: seq);

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft value, {
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != revision) {
      throw const AgentApiException(409, 'draft_conflict', 'draft changed');
    }
    revision++;
    final document = DraftCrdtDocument(siteId: 'legacy', state: crdt)
      ..applyText(value.text);
    final next = document.state.needsCompaction(1024)
        ? document.state.compacted()
        : document.state;
    if (next != crdt) {
      crdt = next;
      crdtRevision++;
    }
    drafts[chatId] = value;
    return revision;
  }

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: crdtRevision,
        draftRevision: revision,
        state: crdt,
        draft: draftFor(chatId),
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    final before = crdt;
    crdt = _mergeServerCrdt(crdt, state);
    final stateChanged = crdt != before;
    final text = crdt.text;
    final current = drafts[chatId] ?? ChatDraft.empty;
    final textChanged = current.text != text;
    if (stateChanged) crdtRevision++;
    if (textChanged) {
      drafts[chatId] = ChatDraft(
        text: text,
        attachments: current.attachments,
        mentions: current.mentions,
      );
      revision++;
    }
    return DraftCrdtMergeResult(
      revision: crdtRevision,
      draftRevision: revision,
      state: crdt,
      text: text,
      stateChanged: stateChanged,
      textChanged: textChanged,
      accepted: state.epoch >= before.epoch,
    );
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> value, {
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != revision) {
      throw const AgentApiException(409, 'draft_conflict', 'draft changed');
    }
    revision++;
    edits = value;
    return revision;
  }
}

final class _FakeData implements DataApi {
  var clearCalls = 0;
  int? lastDays;

  @override
  Future<DataUsage> usage() async => const DataUsage(
    chats: 1,
    subagentChats: 0,
    messages: 2,
    toolRuns: 3,
    scheduledTasks: 1,
    completedTasks: 4,
    failedTasks: 0,
    cancelledTasks: 0,
    chatFilesBytes: 10,
    databaseBytes: 20,
  );

  @override
  Future<HistoryClearResult> clearHistory({int? olderThanDays}) async {
    clearCalls++;
    lastDays = olderThanDays;
    return const HistoryClearResult(
      deletedChats: 1,
      freedBytes: 10,
      compacted: false,
      deletedChatIds: ['c1'],
    );
  }

  @override
  Future<void> resetSettings() => Future<void>.value();
}

final class _FakeMcp implements McpApi {
  var servers = <McpServerConfig>[
    McpServerConfig(
      id: 'mcp-1',
      name: 'Search',
      transport: McpTransport.http,
      source: McpServerSource.user,
      url: 'https://example.test/mcp',
      createdAt: DateTime.utc(2026, 11, 11),
      updatedAt: DateTime.utc(2026, 11, 11),
    ),
  ];
  var states = <String, McpServerState>{
    'mcp-1': const McpServerState(
      serverId: 'mcp-1',
      status: McpConnectionStatus.connected,
      tools: [McpToolInfo(name: 'search', inputSchema: {})],
    ),
  };
  String? savedId;
  McpServerConfig? saved;
  String? deleted;
  String? restarted;
  String? refreshed;
  String? importedText;
  String? importedFrom;

  @override
  Future<McpSnapshot> mcpSnapshot() async =>
      McpSnapshot(servers: servers, states: states, configError: null);

  @override
  Stream<McpServerState> watchStates() => const Stream.empty();

  @override
  Future<void> ensureReady() => Future<void>.value();

  @override
  Future<void> save(McpServerConfig server, {int? expectedRevision}) async {
    savedId = server.id;
    saved = server;
  }

  @override
  Future<void> delete(McpServerConfig server) async {
    deleted = server.id;
  }

  @override
  Future<void> restart(McpServerConfig server) async {
    restarted = server.id;
  }

  @override
  Future<void> refreshTools(McpServerConfig server) async {
    refreshed = server.id;
  }

  @override
  Future<McpImportResult> importConfig() async =>
      const McpImportResult.imported('/default/mcp.json');

  @override
  Future<McpImportResult> importConfigText(
    String raw, {
    String? sourcePath,
  }) async {
    importedText = raw;
    importedFrom = sourcePath;
    return McpImportResult.imported(sourcePath);
  }

  @override
  Future<String> exportConfig() async => '{"mcpServers":{}}';
}

final class _FakeLocalModels implements LocalModelsSource {
  final installs = <String>[];
  final imports = <String>[];
  final deleted = <String>[];
  var cleared = 0;
  var autoUnload = 0;
  LocalModelSettings? settings;

  @override
  LocalModelsState get state => const LocalModelsState();

  @override
  Stream<LocalModelsState> watch() => Stream.value(state);

  @override
  Future<void> refresh() => Future<void>.value();

  Future<String> install(String source, {String? name, String? sha256}) =>
      startInstall(source, name: name, sha256: sha256);

  @override
  Future<String> startInstall(
    String source, {
    String? name,
    String? sha256,
  }) async {
    installs.add(source);
    return 'model-1';
  }

  @override
  Future<void> cancelInstall(String id) => Future<void>.value();

  @override
  Future<String> importPath(String path, {String? name}) async {
    imports.add(path);
    return 'model-2';
  }

  @override
  Future<void> delete(String id) async => deleted.add(id);

  @override
  Future<void> updateSettings(String id, LocalModelSettings value) async {
    settings = value;
  }

  @override
  Future<void> clearCache() async => cleared++;

  @override
  Future<void> saveAutoUnload(int minutes) async => autoUnload = minutes;
}

final class _FakeSettings implements AgentSettingsApi {
  String? savedKey;
  final written = <String, String?>{};
  var pinned = <String>['openai/gpt-4o'];
  var denylist = <String>[];
  var securityProfile = const SecurityProfile();
  var steps = const StepsDisplay();
  var limits = const AppLimits();
  var refreshed = 0;
  var remembered = <String>[];
  var llamaCppBaseUrl = llamaCppDefaultBaseUrl;
  var llamaCppEnabled = true;
  var llamaCppApiKey = false;
  var llamaCppChecked = 0;

  final runtime = _FakeRuntime();
  final localModelsApi = _FakeLocalModels();

  @override
  ModelRuntimeSource get modelRuntime => runtime;

  @override
  LocalModelsSource get localModels => localModelsApi;

  LlmProviderStatus get _openRouter => LlmProviderStatus(
    id: openRouterProviderId,
    apiKeySet: savedKey != null,
    apiKeyTail: savedKey == null ? '' : 'abc',
    available: savedKey != null,
    keyInfo: savedKey == null
        ? null
        : const LlmKeyInfo(
            label: 'sk-or-v1-...abc',
            usage: 1,
            limit: 10,
            limitRemaining: 9,
          ),
  );

  LlmProviderStatus get _llamaCpp => LlmProviderStatus(
    id: llamaCppProviderId,
    enabled: llamaCppEnabled,
    baseUrl: llamaCppBaseUrl,
    apiKeySet: llamaCppApiKey,
    apiKeyTail: llamaCppApiKey ? 'key' : '',
    available: true,
    modelCount: 1,
  );

  AgentSettingsSnapshot get _snapshot => AgentSettingsSnapshot(
    defaultModel: 'openai/gpt-4o',
    titleModel: '',
    memoryModel: '',
    dictationModel: 'openai/gpt-4o-mini',
    subagentModel: '',
    fallbackModel: '',
    defaultReasoning: ReasoningPreference.high,
    memoryReasoning: ReasoningPreference.auto,
    dictationReasoning: ReasoningPreference.high,
    subagentReasoning: ReasoningPreference.auto,
    fallbackReasoning: ReasoningPreference.auto,
    defaultPolicy: 'ask',
    denylist: denylist,
    securityProfile: const SecurityProfile(),
    limits: limits,
    pinnedModels: pinned,
    stepsDisplay: steps,
    catalog: ModelCatalogState(
      models: const [
        LlmModelInfo(id: 'openai/gpt-4o', name: 'GPT-4o', supportsTools: true),
      ],
      providers: const [openRouterDescriptor, llamaCppDescriptor],
      providerStatuses: {
        openRouterProviderId: _openRouter,
        llamaCppProviderId: _llamaCpp,
      },
    ),
  );

  @override
  Future<AgentSettingsSnapshot> load() async => _snapshot;

  @override
  Stream<ModelCatalogState> watchCatalog() => Stream.value(_snapshot.catalog);

  @override
  Stream<List<String>> watchPinnedModels() => Stream.value(pinned);

  @override
  Future<void> writeSetting(
    String key,
    String? value, {
    ActionOrigin? origin,
  }) async {
    written[key] = value;
  }

  @override
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  }) async {
    written.addAll(values);
  }

  @override
  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    ActionOrigin? origin,
  }) async {
    steps = value;
  }

  @override
  Future<void> savePinnedModels(
    List<String> ids, {
    ActionOrigin? origin,
  }) async {
    pinned = ids;
  }

  @override
  Future<void> saveDenylist(
    List<String> patterns, {
    ActionOrigin? origin,
  }) async {
    denylist = patterns;
  }

  @override
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  }) async {
    securityProfile = profile;
  }

  @override
  Future<void> saveLimits(AppLimits value, {ActionOrigin? origin}) async {
    limits = value;
  }

  @override
  Future<void> refreshModels() async {
    refreshed++;
  }

  @override
  Future<void> rememberModels(List<String> ids) async {
    remembered = ids;
  }

  @override
  Future<List<LlmProviderStatus>> providerStatuses() async => [
    _openRouter,
    _llamaCpp,
  ];

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async {
    if (providerId == llamaCppProviderId) llamaCppChecked++;
    return providerId == openRouterProviderId ? _openRouter : _llamaCpp;
  }

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    if (providerId == llamaCppProviderId) {
      llamaCppBaseUrl = baseUrl ?? llamaCppDefaultBaseUrl;
    }
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    if (providerId == openRouterProviderId) {
      savedKey = key;
      return _openRouter;
    }
    llamaCppApiKey = true;
    return _llamaCpp;
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    if (providerId == openRouterProviderId) {
      savedKey = null;
    } else {
      llamaCppApiKey = false;
    }
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    if (providerId == llamaCppProviderId) llamaCppEnabled = enabled;
  }
}

final class _FakeRuntime implements ModelRuntimeSource {
  final loads = <String>[];
  final unloads = <String>[];

  @override
  ModelRuntimeState get runtime => const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() =>
      Stream.value(const ModelRuntimeState());

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) async => loads.add(modelId);

  @override
  Future<void> unloadModel(String modelId) async => unloads.add(modelId);
}

final class _FakeProjects implements ProjectsApi {
  ProjectMemory? memory;
  String? instruction;
  Project? found;
  List<WorkspaceEntry> entries = const [];

  @override
  Future<Project?> find({
    required String hostId,
    required String workspace,
  }) async => found;

  @override
  Future<List<WorkspaceEntry>> searchMentions(
    String projectId,
    String query,
  ) async => entries;

  @override
  Stream<ProjectMemory?> watchMemory(String projectId) => Stream.value(memory);

  @override
  Future<void> reviseMemory(String projectId, String instruction) async {
    this.instruction = instruction;
    memory = ProjectMemory(
      projectId: projectId,
      summary: '## Build\n- pnpm',
      updatedAt: DateTime.utc(2026, 11, 13),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsApi is not used in this test');
}

/// Бэкенд без необязательного реестра карточек: сервер не должен пропускать
/// решение, если не может узнать риск действия.
final class _NoLookupBackend implements AgentApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}

DraftCrdtState _mergeServerCrdt(
  DraftCrdtState current,
  DraftCrdtState incoming,
) {
  final DraftCrdtState merged;
  if (incoming.epoch < current.epoch) {
    merged = current;
  } else if (incoming.epoch > current.epoch) {
    merged = incoming;
  } else {
    merged = current.merge(incoming);
  }
  return merged.needsCompaction(1024) ? merged.compacted() : merged;
}
