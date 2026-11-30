import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/run_terminal_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _token = 'run-control-token';

/// Запуск в PTY без настоящего процесса: тест проверяет маршруты и lease,
/// а не платформенный терминал.
final class _FakeTerminal implements HostTerminal {
  final output = StreamController<Uint8List>.broadcast();
  final written = <Uint8List>[];
  final sizes = <(int, int)>[];
  final _exit = Completer<int?>();

  void close([int? code = 0]) {
    if (!_exit.isCompleted) _exit.complete(code);
    output.close();
  }

  /// Обрыв потока вывода без завершения процесса: так ведёт себя канал, если
  /// Host потерял соединение.
  void fail(Object error) => output.addError(error);

  @override
  Stream<Uint8List> attach() => output.stream;

  @override
  Future<int?> get pid async => 42;

  @override
  Future<int?> get exitCode => _exit.future;

  @override
  void write(Uint8List data) => written.add(data);

  @override
  void resize(int columns, int rows) => sizes.add((columns, rows));
}

final class _RunBackend implements AgentApi, RunTerminalApi {
  _RunBackend({required this.terminal});

  final _FakeTerminal terminal;

  /// Поток домена: нужен тесту события `runChanged` без сессии.
  final eventBus = StreamController<AgentEvent>.broadcast();

  @override
  Stream<AgentEvent> get events => eventBus.stream;

  // Поток SSE собирает карточки вместе с событиями: без пустых потоков
  // подписка на `/events` падала бы с `UnsupportedError`.
  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  HostTerminal? terminalForRun(String chatId, String runId) =>
      chatId == 'c1' && runId == 'r1' ? terminal : null;

  @override
  Set<String> get runningChatIds => {'c1'};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  Future<List<ToolRun>> runs(String chatId) async => [_runningRun(chatId)];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}

/// Запуск, который тест видит в снимке чата и в событии.
ToolRun _runningRun(String chatId) => ToolRun(
  id: 'r1',
  chatId: chatId,
  messageId: 'm1',
  toolName: 'run_command',
  argsJson: '{}',
  command: 'sleep 10',
  status: ToolRunStatus.running,
  startedAt: DateTime.utc(2026, 11, 30),
);

void main() {
  late HttpClient client;
  late _RunBackend backend;
  late _FakeTerminal terminal;
  late ApiServer server;
  late String base;

  setUp(() async {
    client = HttpClient();
    terminal = _FakeTerminal();
    backend = _RunBackend(terminal: terminal);
    server = ApiServer(backend, _token, port: 0);
    final port = await server.start();
    base = 'http://127.0.0.1:$port/api/v1';
  });

  tearDown(() async {
    terminal.close();
    client.close(force: true);
    await backend.eventBus.close();
    await server.stop();
  });

  Future<(int, Map<String, dynamic>)> request(
    String method,
    String path, {
    String? session,
    Map<String, Object?>? body,
  }) async {
    final req = await client.openUrl(method, Uri.parse('$base$path'));
    req.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('Accept', 'application/json');
    if (session != null) req.headers.set('x-client-session', session);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final response = await req.close();
    final text = await utf8.decoder.bind(response).join();
    return (
      response.statusCode,
      text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>,
    );
  }

  Future<String> handshake({
    required String clientId,
    required String name,
  }) async {
    final req = await client.openUrl(
      'POST',
      Uri.parse('$base/client/handshake'),
    );
    req.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('x-client-id', clientId)
      ..set('x-client-name', name)
      ..contentType = ContentType.json;
    req.write(
      jsonEncode({
        'protocol': 1,
        'capabilities': DeviceCapabilities.desktop.toJson(),
      }),
    );
    final response = await req.close();
    final text = await utf8.decoder.bind(response).join();
    expect(response.statusCode, HttpStatus.ok);
    return (jsonDecode(text) as Map)['sessionId'] as String;
  }

  Map<String, dynamic> claimOf(Map<String, dynamic> json) =>
      json['claim'] as Map<String, dynamic>;

  test(
    'claim, request and handoff move terminal input between screens',
    () async {
      final a = await handshake(clientId: 'client-a', name: 'Mac A');
      final b = await handshake(clientId: 'client-b', name: 'Mac B');

      final (runsStatus, runsBody) = await request(
        'GET',
        '/chats/c1/runs',
        session: a,
      );
      expect(runsStatus, HttpStatus.ok);
      final initial = claimOf(
        (runsBody['runs'] as List).single as Map<String, dynamic>,
      );
      expect(initial['generation'], 0);
      expect(initial['owner'], isNull);
      expect(initial['ownedByCurrent'], isFalse);

      final (claimStatus, claimBody) = await request(
        'POST',
        '/chats/c1/runs/r1/claim',
        session: a,
        body: {'kind': 'terminal', 'expectedGeneration': 0},
      );
      expect(claimStatus, HttpStatus.ok);
      final claimed = claimOf(claimBody);
      expect(claimed['generation'], 1);
      expect(claimed['ownedByCurrent'], isTrue);
      expect((claimed['owner'] as Map)['deviceName'], 'Mac A');

      // Второй экран не забирает занятый терминал молча.
      final (conflictStatus, conflictBody) = await request(
        'POST',
        '/chats/c1/runs/r1/claim',
        session: b,
        body: {'kind': 'terminal', 'expectedGeneration': 1},
      );
      expect(conflictStatus, HttpStatus.conflict);
      expect((conflictBody['error'] as Map)['code'], 'run_claimed');

      final (requestStatus, requestBody) = await request(
        'POST',
        '/chats/c1/runs/r1/claim',
        session: b,
        body: {'kind': 'terminal', 'expectedGeneration': 1, 'request': true},
      );
      expect(requestStatus, HttpStatus.ok);
      final requested = claimOf(requestBody);
      expect(requested['requestedByCurrent'], isTrue);
      expect((requested['requests'] as List).single['deviceName'], 'Mac B');

      // Владелец передаёт управление ожидающему экрану.
      final (handoffStatus, handoffBody) = await request(
        'DELETE',
        '/chats/c1/runs/r1/claim',
        session: a,
        body: {'expectedGeneration': 1, 'handoffToRequester': true},
      );
      expect(handoffStatus, HttpStatus.ok);
      final handedOff = claimOf(handoffBody);
      expect(handedOff['generation'], 2);
      expect(handedOff['ownedByCurrent'], isFalse);
      expect((handedOff['owner'] as Map)['deviceName'], 'Mac B');

      // Ввод принимает только новый владелец.
      final (oldStatus, oldBody) = await request(
        'POST',
        '/chats/c1/runs/r1/terminal/input',
        session: a,
        body: {'data': base64Encode(utf8.encode('x')), 'expectedGeneration': 2},
      );
      expect(oldStatus, HttpStatus.conflict);
      expect((oldBody['error'] as Map)['code'], 'run_not_owned');

      final (inputStatus, _) = await request(
        'POST',
        '/chats/c1/runs/r1/terminal/input',
        session: b,
        body: {
          'data': base64Encode(utf8.encode('ls\n')),
          'expectedGeneration': 2,
        },
      );
      expect(inputStatus, HttpStatus.noContent);
      expect(utf8.decode(terminal.written.single), 'ls\n');

      final (resizeStatus, _) = await request(
        'POST',
        '/chats/c1/runs/r1/terminal/resize',
        session: b,
        body: {'columns': 100, 'rows': 30, 'expectedGeneration': 2},
      );
      expect(resizeStatus, HttpStatus.noContent);
      expect(terminal.sizes.single, (100, 30));

      // Освобождение делает терминал свободным для любого экрана.
      final (releaseStatus, releaseBody) = await request(
        'DELETE',
        '/chats/c1/runs/r1/claim',
        session: b,
        body: {'expectedGeneration': 2},
      );
      expect(releaseStatus, HttpStatus.ok);
      final released = claimOf(releaseBody);
      expect(released['owner'], isNull);
      expect(released['generation'], 2);
    },
  );

  test('a stale generation cannot reclaim the terminal', () async {
    final a = await handshake(clientId: 'client-a', name: 'Mac A');
    final b = await handshake(clientId: 'client-b', name: 'Mac B');

    await request(
      'POST',
      '/chats/c1/runs/r1/claim',
      session: a,
      body: {'expectedGeneration': 0},
    );
    await request(
      'DELETE',
      '/chats/c1/runs/r1/claim',
      session: a,
      body: {'expectedGeneration': 1},
    );
    // B видел поколение 0, но терминал уже прошёл через владельца и
    // освобождение. Устаревшее окно не должно забрать его «поверх» истории.
    final (status, body) = await request(
      'POST',
      '/chats/c1/runs/r1/claim',
      session: b,
      body: {'expectedGeneration': 0},
    );
    expect(status, HttpStatus.conflict);
    expect((body['error'] as Map)['code'], 'run_claim_conflict');
  });

  test('the terminal lease is released when the session closes', () async {
    final a = await handshake(clientId: 'client-a', name: 'Mac A');
    final b = await handshake(clientId: 'client-b', name: 'Mac B');

    await request(
      'POST',
      '/chats/c1/runs/r1/claim',
      session: a,
      body: {'expectedGeneration': 0},
    );
    final (closeStatus, _) = await request(
      'DELETE',
      '/client/session',
      session: a,
    );
    expect(closeStatus, HttpStatus.noContent);

    final (status, body) = await request(
      'GET',
      '/chats/c1/runs/r1/claim',
      session: b,
    );
    expect(status, HttpStatus.ok);
    final claim = claimOf(body);
    expect(claim['owner'], isNull);
  });

  test('another screen can watch the terminal output read-only', () async {
    final a = await handshake(clientId: 'client-a', name: 'Mac A');
    final b = await handshake(clientId: 'client-b', name: 'Mac B');
    await request(
      'POST',
      '/chats/c1/runs/r1/claim',
      session: a,
      body: {'expectedGeneration': 0},
    );

    final req = await client.openUrl(
      'GET',
      Uri.parse('$base/chats/c1/runs/r1/terminal'),
    );
    req.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('x-client-session', b)
      ..set('Accept', 'text/event-stream');
    final response = await req.close();
    expect(response.statusCode, HttpStatus.ok);

    final lines = response
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    final iterator = StreamIterator(lines);
    addTearDown(iterator.cancel);

    expect(
      await iterator.moveNext().timeout(const Duration(seconds: 5)),
      isTrue,
    );
    expect(iterator.current, ': connected');

    terminal.output.add(Uint8List.fromList(utf8.encode('hello\r\n')));
    final event = await _nextEvent(iterator, 'terminalOutput');
    expect(utf8.decode(base64Decode(event['data'] as String)), 'hello\r\n');

    terminal.close(7);
    final closed = await _nextEvent(iterator, 'terminalClosed');
    expect(closed['exitCode'], 7);
  });

  test('a screen without a session never owns a free terminal', () async {
    // Без обязательной сессии сервер тоже работает (встроенный режим), и тогда
    // у соединения нет fingerprint. Проверяем именно этот случай.
    final openServer = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
    );
    final port = await openServer.start();
    addTearDown(openServer.stop);
    final req = await client.openUrl(
      'GET',
      Uri.parse('http://127.0.0.1:$port/api/v1/events'),
    );
    req.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('Accept', 'text/event-stream');
    final response = await req.close();
    expect(response.statusCode, HttpStatus.ok);
    final iterator = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    addTearDown(iterator.cancel);
    expect(
      await iterator.moveNext().timeout(const Duration(seconds: 5)),
      isTrue,
    );
    expect(iterator.current, ': connected');

    backend.eventBus.add(AgentRunChanged('c1', _runningRun('c1')));
    final event = await _nextEvent(iterator, 'runChanged');
    final claim =
        (event['run'] as Map<String, dynamic>)['claim'] as Map<String, dynamic>;
    // Сравнение двух null не должно выдавать свободный терминал за
    // управляемый этим экраном: ввод всё равно отклонят с `session_required`.
    expect(claim['owner'], isNull);
    expect(claim['ownedByCurrent'], isFalse);
    expect(claim['terminal'], isTrue);
  });

  test('a broken PTY stream closes with one terminalClosed', () async {
    final a = await handshake(clientId: 'client-a', name: 'Mac A');
    final req = await client.openUrl(
      'GET',
      Uri.parse('$base/chats/c1/runs/r1/terminal'),
    );
    req.headers
      ..set('Authorization', 'Bearer $_token')
      ..set('x-client-session', a)
      ..set('Accept', 'text/event-stream');
    final response = await req.close();
    expect(response.statusCode, HttpStatus.ok);
    final iterator = StreamIterator(
      response.transform(utf8.decoder).transform(const LineSplitter()),
    );
    addTearDown(iterator.cancel);
    expect(
      await iterator.moveNext().timeout(const Duration(seconds: 5)),
      isTrue,
    );
    expect(iterator.current, ': connected');

    terminal.fail(StateError('connection lost'));
    final closed = await _nextEvent(iterator, 'terminalClosed');
    expect(closed['error'], isTrue);
    // Поток закрывается сразу: второго `terminalClosed` с кодом выхода не
    // приходит, и клиенту не нужно ждать ping на пустом соединении.
    final tail = <String>[];
    while (await iterator.moveNext().timeout(const Duration(seconds: 5))) {
      tail.add(iterator.current);
    }
    expect(tail.where((line) => line.startsWith('event:')), isEmpty);
  });
}

/// Читает SSE-поток до события [name] и возвращает его JSON-данные.
Future<Map<String, dynamic>> _nextEvent(
  StreamIterator<String> iterator,
  String name,
) async {
  String? event;
  while (await iterator.moveNext().timeout(const Duration(seconds: 5))) {
    final line = iterator.current;
    if (line.startsWith('event:')) {
      event = line.replaceFirst('event:', '').trim();
    } else if (line.startsWith('data:') && event == name) {
      return jsonDecode(line.replaceFirst('data:', '').trimLeft())
          as Map<String, dynamic>;
    }
  }
  fail('terminal stream closed before event $name');
}
