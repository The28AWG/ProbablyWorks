import 'dart:convert';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _token = 'host-handoff-token';

final class _HandoffBackend implements AgentApi, HostHandoffApi {
  final running = <String>{};
  final requests = <(String, String?)>[];

  @override
  bool get supportsHostHandoff => true;

  @override
  Set<String> get runningChatIds => running;

  @override
  Set<String> get waitingChatIds => const {};

  @override
  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  }) async {
    requests.add(('preview', targetWorkspace));
    return HostHandoffPreview(
      chatId: chatId,
      sourceHostId: 'local',
      targetHostId: targetHostId,
      sourceWorkspace: '/work/repo',
      targetWorkspace: targetWorkspace ?? '/work/repo',
      sourceExists: true,
      targetExists: false,
      targetEmpty: null,
      workspaceTransfer: true,
      maxBytes: 1024,
    );
  }

  @override
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    requests.add(('handoff', targetWorkspace));
    return HostHandoffResult(
      chat: Chat(
        id: chatId,
        hostId: targetHostId,
        workspace: targetWorkspace ?? '/work/repo',
        projectId: 'p1',
        revision: (expectedRevision ?? 0) + 1,
        title: 'Test chat',
        createdAt: DateTime.utc(2026, 11, 30),
        updatedAt: DateTime.utc(2026, 11, 30),
      ),
      workspaceCopied: true,
      workspace: targetWorkspace ?? '/work/repo',
      bytes: 42,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}

void main() {
  late HttpClient client;
  late ApiServer server;
  late _HandoffBackend backend;
  late String base;

  setUp(() async {
    backend = _HandoffBackend();
    client = HttpClient();
    server = ApiServer(backend, _token, port: 0, requireSession: false);
    final port = await server.start();
    base = 'http://127.0.0.1:$port/api/v1';
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
  });

  Future<(int, String)> request(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final uri = Uri.parse('$base$path');
    final request = await client.openUrl(method, uri);
    request.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
      ..contentType = ContentType.json;
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close();
    final text = await utf8.decoder.bind(response).join();
    return (response.statusCode, text);
  }

  test('previews a cross-host workspace transfer', () async {
    final (status, body) = await request(
      'GET',
      '/chats/c1/host-handoff?targetHostId=ssh1&targetWorkspace=%2Fwork%2Frepo',
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    expect(json['sourceHostId'], 'local');
    expect(json['targetHostId'], 'ssh1');
    expect(json['workspaceTransfer'], isTrue);
    expect(json['issue'], isNull);
    expect(backend.requests.single.$2, '/work/repo');
  });

  test('moves the chat and returns the updated record', () async {
    final (status, body) = await request(
      'POST',
      '/chats/c1/host-handoff',
      body: {
        'targetHostId': 'ssh1',
        'targetWorkspace': '/work/repo',
        'expectedRevision': 3,
      },
    );

    expect(status, HttpStatus.ok);
    final json = jsonDecode(body) as Map;
    final chat = json['chat'] as Map;
    expect(chat['hostId'], 'ssh1');
    expect(chat['workspace'], '/work/repo');
    expect(json['workspaceCopied'], isTrue);
    expect(json['bytes'], 42);
  });

  test('refuses to move a running chat before touching files', () async {
    backend.running.add('c1');

    final (status, body) = await request(
      'POST',
      '/chats/c1/host-handoff',
      body: {'targetHostId': 'ssh1'},
    );

    expect(status, HttpStatus.conflict);
    expect(((jsonDecode(body) as Map)['error'] as Map)['code'], 'chat_running');
    expect(backend.requests, isEmpty);
  });

  test('requires a target host', () async {
    final (status, body) = await request('GET', '/chats/c1/host-handoff');

    expect(status, HttpStatus.badRequest);
    expect(
      ((jsonDecode(body) as Map)['error'] as Map)['code'],
      'missing_field',
    );
  });
}
