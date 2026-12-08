part of '../remote_agent_api.dart';

final class _RemoteExec implements ExecStore {
  _RemoteExec(this._api);

  final RemoteAgentApi _api;

  /// По одному терминалу на запуск: `CommandOutput` сравнивает объекты по
  /// идентичности и при новом экземпляре переподключался бы на каждой
  /// перерисовке.
  final _terminals = <String, _RemoteRunTerminal>{};

  @override
  bool get supportsRunControl => _api.supportsRunControl;

  @override
  ActiveExec? find(String runId) => null;

  @override
  Future<void> stop(ActiveExec exec, {required bool force}) =>
      Future<void>.value();

  @override
  HostTerminal? terminal(
    String chatId,
    String runId, {
    RunControlState? control,
  }) {
    if (!supportsRunControl || control == null || !control.terminal) {
      return null;
    }
    return _terminals.putIfAbsent(
        runId,
        () => _RemoteRunTerminal(_api, chatId: chatId, runId: runId),
      )
      ..chatId = chatId
      ..generation = control.generation;
  }

  @override
  Future<RunControlState> claimControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool request = false,
  }) => _api.claimRunControl(
    chatId,
    runId,
    expectedGeneration: expectedGeneration,
    request: request,
  );

  @override
  Future<RunControlState> releaseControl(
    String chatId,
    String runId, {
    int? expectedGeneration,
    bool handoffToRequester = false,
  }) => _api.releaseRunControl(
    chatId,
    runId,
    expectedGeneration: expectedGeneration,
    handoffToRequester: handoffToRequester,
  );

  /// Забывает терминал завершившегося запуска: поток уже закрыт сервером,
  /// а карта не должна расти вместе с историей чата.
  void forget(String runId) => _terminals.remove(runId);
}

/// Терминал запуска поверх HTTP-потока сервера.
///
/// Вывод приходит отдельным SSE-потоком, ввод и размер уходят обычными
/// запросами. Lease проверяет сервер: если этот экран не владелец, ввод
/// отклоняется с `409`, поэтому интерфейс заранее делает терминал read-only.
final class _RemoteRunTerminal implements HostTerminal {
  _RemoteRunTerminal(this._api, {required this.chatId, required this.runId});

  final RemoteAgentApi _api;
  String chatId;
  final String runId;

  /// Поколение lease из последнего снимка. `null` — управление ещё не
  /// загружено; сервер тогда принимает ввод без проверки поколения.
  int? generation;

  final _exit = Completer<int?>();

  /// Хвост очереди запросов в PTY: следующий встаёт за предыдущим.
  ///
  /// xterm отдаёт по чанку на каждое нажатие, а каждый запрос — отдельный
  /// HTTP-вызов, который `http` отправляет по своему соединению. Без очереди
  /// сервер применял бы их к PTY в произвольном порядке, и на сети с задержкой
  /// символы перемешивались бы.
  Future<void> _tail = Future<void>.value();

  /// Ввод, который ещё не ушёл в PTY. Соседние нажатия сливаются в один
  /// запрос: иначе каждая буква ждала бы полный round-trip предыдущей.
  final _input = BytesBuilder();

  /// Ввод уже стоит в очереди на отправку; новые байты ждут её.
  var _inputQueued = false;

  @override
  Stream<Uint8List> attach() => _open();

  @override
  Future<int?> get pid => Future<int?>.value();

  @override
  Future<int?> get exitCode => _exit.future;

  @override
  void write(Uint8List data) {
    if (data.isEmpty) return;
    _input.add(data);
    if (_inputQueued) return;
    _inputQueued = true;
    _enqueue(_flushInput);
  }

  @override
  void resize(int columns, int rows) {
    _enqueue(
      () => _send('resize', {
        'columns': columns,
        'rows': rows,
        if (generation != null) 'expectedGeneration': generation,
      }),
    );
  }

  /// Отправляет накопленный ввод одним запросом.
  ///
  /// Флаг снимается в начале, а не в конце: то, что пришло во время отправки,
  /// должно попасть в следующий запрос, а не потеряться.
  Future<void> _flushInput() async {
    _inputQueued = false;
    final bytes = _input.takeBytes();
    if (bytes.isEmpty) return;
    await _send('input', {
      'data': base64Encode(bytes),
      if (generation != null) 'expectedGeneration': generation,
    });
  }

  /// Ставит запрос в очередь за предыдущим. [_send] не бросает исключений,
  /// поэтому цепочка не обрывается на отказе владельца.
  void _enqueue(Future<void> Function() task) {
    _tail = _runAfter(_tail, task);
  }

  /// Ждёт [previous] и выполняет [task]: запросы уходят строго по очереди.
  static Future<void> _runAfter(
    Future<void> previous,
    Future<void> Function() task,
  ) async {
    await previous;
    await task();
  }

  Future<void> _send(String action, Map<String, Object?> body) async {
    try {
      await _api.sendJson(
        'POST',
        '/chats/$chatId/runs/$runId/terminal/$action',
        body: body,
      );
    } on Object catch (error) {
      // Гонка с передачей управления не должна ронять поток UI. Следующий
      // снимок lease покажет, почему ввод больше не принимается.
      AppLog.root.fine('terminal $action rejected for $runId', error);
    }
  }

  Stream<Uint8List> _open() async* {
    http.StreamedResponse response;
    try {
      response = await _api.openTerminalStream(chatId, runId);
    } on Object catch (error) {
      if (!_exit.isCompleted) _exit.complete(null);
      AppLog.root.fine('cannot open terminal stream for $runId', error);
      return;
    }
    String? event;
    final data = StringBuffer();
    try {
      final lines = response.stream
          .transform(utf8.decoder)
          .transform(const LineSplitter());
      await for (final line in lines) {
        if (line.isEmpty) {
          if (event == 'terminalOutput') {
            final bytes = _decodeOutput(data.toString());
            if (bytes != null) yield bytes;
          } else if (event == 'terminalClosed') {
            final json = _decodeJson(data.toString());
            final code = json?['exitCode'];
            if (!_exit.isCompleted) {
              _exit.complete(
                code is num && code.isFinite ? code.toInt() : null,
              );
            }
            return;
          }
          event = null;
          data.clear();
          continue;
        }
        if (line.startsWith(':')) continue;
        if (line.startsWith('event:')) {
          event = line.replaceFirst('event:', '').trim();
        } else if (line.startsWith('data:')) {
          data.writeln(line.replaceFirst('data:', '').trimLeft());
        }
      }
    } finally {
      if (!_exit.isCompleted) _exit.complete(null);
    }
  }

  Uint8List? _decodeOutput(String raw) {
    final json = _decodeJson(raw);
    final encoded = json?['data'];
    if (encoded is! String) return null;
    try {
      return base64Decode(encoded);
    } on FormatException {
      return null;
    }
  }

  Map<String, dynamic>? _decodeJson(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }
}
