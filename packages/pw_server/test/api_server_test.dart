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
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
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

part 'api_server_test_fakes.dart';
part 'api_server_test_settings.dart';
part 'api_server_test_access_log.dart';
part 'api_server_test_draft.dart';
part 'api_server_test_companion.dart';
part 'api_server_test_guest_handoff.dart';
part 'api_server_test_client_sessions.dart';

const _token = 'test-token';

/// Токен локального bootstrap политики подтверждений.
const _localBootstrapToken = 'test-local-bootstrap-token';

late _FakeBackend _backend;
late _FakeMcp _mcp;
late _FakePlugins _pluginApi;
late _FakeSecurityAudit _securityAudit;
late _FakePush _push;
late _FakeProjects _projectsApi;
late _FakeData _dataApi;
// ignore: avoid-global-state, avoid-top-level-members-in-tests, общий стенд для частей теста
late DomainChangeBus domainChanges;
// ignore: avoid-global-state, avoid-top-level-members-in-tests, общий стенд для частей теста
late ApiServer server;
// ignore: avoid-global-state, avoid-top-level-members-in-tests, общий стенд для частей теста
late HttpClient client;
// ignore: avoid-global-state, avoid-top-level-members-in-tests, общий стенд для частей теста
late String base;

void main() {
  setUp(() async {
    _backend = _FakeBackend();
    _mcp = _FakeMcp();
    _pluginApi = _FakePlugins();
    _securityAudit = _FakeSecurityAudit();
    _push = _FakePush();
    _projectsApi = _FakeProjects();
    _dataApi = _FakeData();
    domainChanges = DomainChangeBus();
    server = ApiServer(
      _backend,
      _token,
      port: 0,
      requireSession: false,
      projects: _projectsApi,
      dataApi: _dataApi,
      mcpApi: _mcp,
      pluginApi: _pluginApi,
      securityAuditApi: _securityAudit,
      pushApi: _push,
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
    await _backend.dispose();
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
      _backend,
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
    expect(_dataApi.clearCalls, 0);

    final (okStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/data/history/clear',
      token: _token,
      body: {'olderThanDays': 30},
    );
    expect(okStatus, HttpStatus.ok);
    expect(_dataApi.lastDays, 30);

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
      _backend,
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
    _backend
      ..chatsStarted = Completer<void>()
      ..chatsGate = Completer<void>();
    final limited = ApiServer(
      _backend,
      _token,
      port: 0,
      requireSession: false,
      maxConcurrentRequests: 1,
      requestTimeout: const Duration(seconds: 10),
    );
    final port = await limited.start();
    final limitedClient = HttpClient();
    addTearDown(() async {
      if (!_backend.chatsGate!.isCompleted) _backend.chatsGate!.complete();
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
    await _backend.chatsStarted!.future;

    final (busyStatus, busyBody) = await _request(
      limitedClient,
      limitedBase,
      'GET',
      '/api/v1/chats',
      token: _token,
    );
    expect(busyStatus, HttpStatus.serviceUnavailable);
    expect(busyBody, contains('server_busy'));

    _backend.chatsGate!.complete();
    expect((await first).$1, HttpStatus.ok);
  });

  test('returns 504 when the backend does not finish in time', () async {
    _backend
      ..chatsStarted = Completer<void>()
      ..chatsGate = Completer<void>();
    final limited = ApiServer(
      _backend,
      _token,
      port: 0,
      requireSession: false,
      requestTimeout: const Duration(milliseconds: 50),
    );
    final port = await limited.start();
    final limitedClient = HttpClient();
    addTearDown(() async {
      if (!_backend.chatsGate!.isCompleted) _backend.chatsGate!.complete();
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
    _backend.chatsError = StateError('secret /home/user/.ssh/config');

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
    expect(_projectsApi.instruction, 'add the build command');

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
      _projectsApi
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
    expect(_backend.searchQueries.single.text, 'alpha');
    expect(_backend.searchQueries.single.scope, SearchScope.project);
    expect(_backend.searchQueries.single.projectId, 'p1');
    expect(_backend.searchQueries.single.limit, 5);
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
    _backend.attentionValue = AttentionSnapshot(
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
    expect(_backend.dismissedAttention, ['c1']);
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
    expect(_backend.snoozed, [('c1', until)]);

    final (deleteStatus, _) = await _request(
      client,
      base,
      'DELETE',
      '/api/v1/attention/c1/snooze',
      token: _token,
    );
    expect(deleteStatus, HttpStatus.noContent);
    expect(_backend.unsnoozed, ['c1']);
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
    expect(_backend.snoozed, isEmpty);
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
    expect(_backend.snoozed, [('c1', DateTime.utc(2026, 11, 28, 9))]);
  });

  test('the attention snapshot includes snoozed chats', () async {
    _backend.attentionValue = AttentionSnapshot(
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
      expect(_backend.paused, [(until, NotificationPauseReason.meeting)]);

      final (deleteStatus, _) = await _request(
        client,
        base,
        'DELETE',
        '/api/v1/attention/pause',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(_backend.resumed, 1);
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
    expect(_backend.paused, isEmpty);
  });

  test('the attention snapshot includes the shared pause', () async {
    _backend.attentionValue = AttentionSnapshot(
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

    _backend.emitInteractionDraft(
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

    _backend.emitPauseDigest(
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

    _backend.emitPauseDigest(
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
    _backend.digestValue = const AttentionDigest(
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

    _backend.emitAttention(const AttentionSnapshot(revision: 4, items: []));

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

    _backend.emitDue('c1');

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
    expect(_backend.lastReadSeq, 2);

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
    final source = (await _backend.hosts()).single;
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
    expect(_mcp.saved?.name, 'Docs');
    expect(_mcp.restarted, 'mcp-1');
    expect(_mcp.refreshed, 'mcp-1');
    expect(_mcp.deleted, 'mcp-1');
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
    expect(_mcp.importedText, raw);
    expect(_mcp.importedFrom, '/tmp/mcp.json');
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
    expect(_pluginApi.lastIds, {'first', 'second'});
    expect(_pluginApi.lastEnabled, isFalse);
  });

  test('rejects plugin changes while the agent is running', () async {
    _pluginApi.busy = true;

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
    expect(_pluginApi.lastIds, isNull);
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
    expect(_pluginApi.savedSettings, {'commands': []});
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
    expect(_securityAudit.mode, SecurityRunMode.headless);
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
    expect(_push.saved?.enabled, isTrue);
    expect(_push.saved?.relayUrl, 'https://relay.test');
    expect(_push.token, 'relay-token');
    expect(testStatus, HttpStatus.noContent);
    expect(_push.tested, isTrue);
  });

  test('rejects a push test without configuration', () async {
    _push.busy = true;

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
    expect(_backend.savedChatId, 'new-chat');
    expect(_backend.savedChatTitle, 'New chat');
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
    expect(_backend.updatedTitle, 'Renamed');
    expect(_backend.updatedModel, 'model/x');
    expect(_backend.updatedPolicy, PolicyMode.yolo);
    expect(_backend.updatedWorkspace, '/work');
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
      expect(_backend.sent, [('c1', 'do it', true), ('c1', 'later', false)]);
      expect(_backend.clientMessageIds, ['client-1', null]);
      expect(_backend.sentKinds, [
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
    expect(_backend.decisions, [ApprovalAction.allowTurn]);
  });

  test('a destructive approval without a session has no policy', () async {
    _backend.emit(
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
    expect(_backend.decisions, isEmpty);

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
    expect(_backend.decisions, [ApprovalAction.deny]);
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
    _backend.pendingTasks = 2;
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
    expect(_backend.countsUntilMessageId, 'a1');

    final (forkStatus, _) = await _request(
      client,
      base,
      'POST',
      '/api/v1/chats/c1/forks',
      token: _token,
      body: {'title': 'copy', 'untilMessageId': 'a1', 'copyPendingTasks': true},
    );
    expect(forkStatus, HttpStatus.created);
    expect(_backend.copiedPendingTasks, isTrue);
    expect(_backend.forkedUntilMessageId, 'a1');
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
    expect(_backend.sideChatMessageId, 'a1');
    expect(_backend.sideChatTitle, 'Why this file?');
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
    expect(_backend.opened, 1);
    expect(_backend.stopped, 1);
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
    expect(_backend.answers, ['yes']);
    expect(_backend.choices, [EditFileChangesChoice.cancel]);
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

    _backend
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
      _backend,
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
      _backend,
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
        _backend,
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
      _backend,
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

    _backend.emit(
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
    _backend.onUpdateChat = () => domainChanges.publish(SharedResource.chats);
    addTearDown(() => _backend.onUpdateChat = null);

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
    _backend.deletedChatIds = ['c1', 's1'];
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

    _backend.emit(const ApprovalResolved(chatId: 'c1', requestId: 'a1'));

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
    _backend.emit(const AgentTurnStarted('c1'));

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

    _backend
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

    _backend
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
    _backend.emit(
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

  _registerSettingsApiTests();

  _registerAccessLogTests();

  _registerDraftApiTests();

  _registerCompanionUploadTests();

  _registerGuestHandoffTests();

  _registerClientSessionTests();

  test('undo journal exposes the window and applies the undo route', () async {
    _backend.undoActions.add(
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
    expect(_backend.undoActions, isEmpty);
  });
}

/// Адресные push-настройки в памяти: без SQLite и хранилища секретов.
