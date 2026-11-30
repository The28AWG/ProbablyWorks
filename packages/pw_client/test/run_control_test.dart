import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/run_terminal_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_client/pw_client.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _token = 'run-control-client-token';

final class _FakeTerminal implements HostTerminal {
  final output = StreamController<Uint8List>.broadcast();

  /// Ввод, дошедший до PTY. Поток, а не список: тест ждёт следующий чанк, не
  /// опрашивая состояние по таймеру.
  final written = StreamController<Uint8List>.broadcast();

  final resizes = <(int, int)>[];

  @override
  Stream<Uint8List> attach() => output.stream;

  @override
  Future<int?> get pid async => 1;

  @override
  Future<int?> get exitCode async => 0;

  @override
  void write(Uint8List data) => written.add(data);

  @override
  void resize(int columns, int rows) => resizes.add((columns, rows));
}

final class _Backend implements AgentApi, RunTerminalApi {
  final eventStream = StreamController<AgentEvent>.broadcast();
  final terminal = _FakeTerminal();

  @override
  Stream<AgentEvent> get events => eventStream.stream;

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => {'c1'};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  HostTerminal? terminalForRun(String chatId, String runId) =>
      chatId == 'c1' && runId == 'r1' ? terminal : null;

  @override
  Future<List<ToolRun>> runs(String chatId) async => [
    ToolRun(
      id: 'r1',
      chatId: chatId,
      messageId: 'm1',
      toolName: 'run_command',
      argsJson: '{}',
      status: ToolRunStatus.running,
      startedAt: DateTime.utc(2026, 11, 30),
    ),
  ];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}

void main() {
  late _Backend backend;
  late ApiServer server;
  late RemoteAgentApi remote;

  setUp(() async {
    backend = _Backend();
    server = ApiServer(backend, _token, port: 0);
    final port = await server.start();
    remote = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:$port'),
      token: _token,
    )..startEvents();
  });

  tearDown(() async {
    await remote.dispose();
    await server.stop();
    await backend.terminal.output.close();
    await backend.terminal.written.close();
    await backend.eventStream.close();
  });

  test('reads, claims and releases a terminal lease over HTTP', () async {
    final runs = await remote.runs('c1');
    final initial = runs.single.control!;
    expect(initial.isFree, isTrue);
    expect(initial.generation, 0);

    final changed = Completer<AgentRunClaimChanged>();
    final subscription = remote.events.listen((event) {
      if (event is AgentRunClaimChanged && !changed.isCompleted) {
        changed.complete(event);
      }
    });
    addTearDown(subscription.cancel);
    final claimed = await remote.registry.claimControl(
      'c1',
      'r1',
      expectedGeneration: initial.generation,
    );
    expect(claimed.ownedByCurrent, isTrue);
    expect(claimed.owner, isNotNull);
    expect(claimed.generation, 1);

    final event = await changed.future.timeout(const Duration(seconds: 5));
    expect(event.runId, 'r1');
    expect(event.claim.ownedByCurrent, isTrue);
    expect(event.reason, 'claimed');

    final released = await remote.registry.releaseControl(
      'c1',
      'r1',
      expectedGeneration: claimed.generation,
    );
    expect(released.isFree, isTrue);
  });

  test('the terminal streams output and sends input in order', () async {
    // Без lease терминала нет: экран не должен видеть PTY раньше, чем узнает,
    // кому он принадлежит.
    expect(remote.registry.terminal('c1', 'r1'), isNull);

    final runs = await remote.runs('c1');
    final claimed = await remote.registry.claimControl(
      'c1',
      'r1',
      expectedGeneration: runs.single.control!.generation,
    );
    final terminal = remote.registry.terminal('c1', 'r1', control: claimed)!;

    // Вывод приходит отдельным SSE-потоком, а не общим журналом чата.
    final output = terminal.attach().first;
    // У фейка поток вывода широковещательный: чанк, добавленный до подписки
    // сервера, потерялся бы. Настоящий PTY отдаёт историю новому подписчику.
    await _until(() => backend.terminal.output.hasListener);
    backend.terminal.output.add(Uint8List.fromList(utf8.encode('hello\r\n')));
    expect(
      await output.timeout(const Duration(seconds: 5)),
      utf8.encode('hello\r\n'),
    );

    // Нажатия подряд уходят не параллельно: сервер применяет к PTY то, что
    // пришло, поэтому порядок символов должен сохраниться.
    final received = <int>[];
    final typed = Completer<void>();
    final subscription = backend.terminal.written.stream.listen((bytes) {
      received.addAll(bytes);
      if (received.length >= 7 && !typed.isCompleted) typed.complete();
    });
    addTearDown(subscription.cancel);
    terminal
      ..write(Uint8List.fromList(utf8.encode('ls')))
      ..write(Uint8List.fromList(utf8.encode(' -la\n')));
    await typed.future.timeout(const Duration(seconds: 5));
    expect(utf8.decode(received), 'ls -la\n');

    terminal.resize(100, 30);
    await _until(() => backend.terminal.resizes.contains((100, 30)));
  });
}

/// Ждёт, пока [check] станет истинным.
///
/// Размер PTY уходит отдельным запросом после ввода, поэтому одного ожидания
/// потока ввода недостаточно.
Future<void> _until(
  bool Function() check, {
  Duration limit = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(limit);
  while (!check()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition is not met within $limit');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
