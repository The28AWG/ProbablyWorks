import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _token = 'overview-token';

void main() {
  late _OverviewBackend backend;
  late ApiServer server;
  late HttpClient client;
  late String base;

  setUp(() async {
    backend = _OverviewBackend();
    server = ApiServer(backend, _token, port: 0, requireSession: false);
    final port = await server.start();
    base = 'http://127.0.0.1:$port/api/v1';
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await backend.dispose();
  });

  Future<Map<String, dynamic>> getOverview() async {
    final request = await client.getUrl(Uri.parse('$base/agent/overview'));
    request.headers.set('Authorization', 'Bearer $_token');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    final text = await utf8.decoder.bind(response).join();
    return jsonDecode(text) as Map<String, dynamic>;
  }

  test('returns running work, queue and pending decisions', () async {
    final json = await getOverview();

    expect(json['revision'], 7);
    final item = (json['items'] as List).single as Map<String, dynamic>;
    expect(item['chatId'], 'c1');
    expect(item['title'], 'Fix the build');
    expect(item['running'], true);
    expect(item['paused'], false);
    expect(item['pendingApprovals'], 1);
    expect(item['pendingQuestions'], 0);
    expect(item['pendingEditFileChanges'], 0);
    expect(item['promptTokens'], 1200);
    expect(item['contextLength'], 128000);
    expect(item['dailyCostUsd'], 0.42);
    expect(item['dailyBudgetUsd'], 5.0);
    final queue = (item['queue'] as List).single as Map<String, dynamic>;
    expect(queue['id'], 'q1');
    expect(queue['text'], 'run the tests');
    expect(queue['kind'], 'queue');
    final tool = item['activeTool'] as Map<String, dynamic>;
    expect(tool['name'], 'run_command');
    expect(tool['status'], 'running');
    expect(tool['command'], 'flutter test');
  });

  test('streams agentOverviewChanged over SSE', () async {
    final request = await client.getUrl(Uri.parse('$base/events'));
    request.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('Accept', 'text/event-stream');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);

    final lines = response
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final event = Completer<Map<String, dynamic>>();
    late StreamSubscription<String> sub;
    sub = lines.listen((line) {
      if (!line.startsWith('data: ')) return;
      final data =
          jsonDecode(line.replaceFirst('data: ', '')) as Map<String, dynamic>;
      if (data['eventId'] == null) return;
      // Снимок приходит без chatId: это глобальное событие пульта.
      if (data.containsKey('items') && !event.isCompleted) {
        event.complete(data);
      }
    });
    addTearDown(sub.cancel);

    backend.emit(_snapshot(revision: 8));
    final data = await event.future.timeout(const Duration(seconds: 3));

    expect(data['revision'], 8);
    expect((data['items'] as List).single['chatId'], 'c1');
  });
}

AgentOverview _snapshot({int revision = 7}) => AgentOverview(
  revision: revision,
  items: [
    AgentOverviewItem(
      chatId: 'c1',
      hostId: 'local',
      title: 'Fix the build',
      model: 'openai/gpt-5',
      running: true,
      paused: false,
      pauseRequested: false,
      queue: const [
        AgentOverviewQueueItem(
          id: 'q1',
          text: 'run the tests',
          kind: QueuedPromptKind.queue,
          isEvent: false,
        ),
      ],
      pendingApprovals: 1,
      pendingQuestions: 0,
      pendingEditFileChanges: 0,
      activeTool: AgentOverviewTool(
        runId: 'r1',
        name: 'run_command',
        status: ToolRunStatus.running,
        startedAt: DateTime.utc(2026, 11, 30, 12),
        command: 'flutter test',
      ),
      promptTokens: 1200,
      completionTokens: 300,
      contextLength: 128000,
      dailyCostUsd: 0.42,
      dailyBudgetUsd: 5,
      updatedAt: DateTime.utc(2026, 11, 30, 12),
    ),
  ],
);

final class _OverviewBackend implements AgentApi, AgentOverviewApi {
  final _overviewChanges = StreamController<AgentOverview>.broadcast();
  AgentOverview snapshot = _snapshot();

  void emit(AgentOverview value) {
    snapshot = value;
    _overviewChanges.add(value);
  }

  Future<void> dispose() => _overviewChanges.close();

  @override
  Future<AgentOverview> agentOverview() async => snapshot;

  @override
  Stream<AgentOverview> get agentOverviewChanges => _overviewChanges.stream;

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
