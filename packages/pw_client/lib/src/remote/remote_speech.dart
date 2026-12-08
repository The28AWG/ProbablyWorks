part of '../remote_agent_api.dart';

/// Речь: каталог моделей и поток диктовки.
///
/// Примесь не импортирует другие домены и ходит только в ядро транспорта.
mixin RemoteSpeechMethods on RemoteAgentCore {
  Future<SpeechCatalog> speechCatalog() async {
    final json = await _send('GET', '/speech');
    final map = _asMap(json);
    final models = [
      for (final raw in map['models'] as List? ?? const [])
        if (raw is Map) _speechModel(Map<String, dynamic>.from(raw)),
    ];
    final supportsManifests = map['supportsModelManifests'];
    return SpeechCatalog(
      supported: map['supported'] != false,
      // Первый формат с манифестами не имел отдельного флага. Пустой ответ
      // без флага ничего не обещает: не предлагаем неизвестный серверу API.
      supportsModelManifests: supportsManifests is bool
          ? supportsManifests
          : models.any((model) => model.hasManifest),
      supportsDictationEditing: map['supportsDictationEditing'] == true,
      selectedId: map['selectedId'] is String
          ? map['selectedId'] as String
          : null,
      error: map['error'] is String ? map['error'] as String : null,
      models: models,
    );
  }

  Future<SpeechRepository> inspectSpeechRepository(String repo) async {
    final json = await _send(
      'POST',
      '/speech/hugging-face',
      body: {'repo': repo},
    );
    return SpeechRepository.fromJson(_asMap(json));
  }

  Future<void> saveSpeechModel(SpeechModelManifest manifest) async {
    await _send('POST', '/speech/models', body: manifest.toJson());
  }

  Future<void> installSpeechModel(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/install');
  }

  Future<void> validateSpeechModel(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/validate');
  }

  Future<void> cancelSpeechModelInstall(String id) async {
    await _send('POST', '/speech/models/${Uri.encodeComponent(id)}/cancel');
  }

  Future<void> removeSpeechModel(String id) async {
    await _send('DELETE', '/speech/models/${Uri.encodeComponent(id)}');
  }

  Future<void> selectSpeechModel(String id) async {
    await _send('PUT', '/speech/model', body: {'id': id});
  }

  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async {
    await _ensureSession();
    final request =
        http.Request(
            'POST',
            _url('/speech/transcribe').replace(
              queryParameters: {'model': modelId, 'sampleRate': '$sampleRate'},
            ),
          )
          ..headers.addAll({
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/octet-stream',
            for (final entry in clientHeaders.entries) entry.key: entry.value,
            RemoteAgentCore._clientSessionHeader: ?_sessionId,
          })
          ..bodyBytes = pcm16;
    final streamed = await _client.send(request).timeout(timeout);
    final response = await http.Response.fromStream(streamed).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _error(response);
    }
    final decoded = jsonDecode(response.body);
    return decoded is Map ? '${decoded['text'] ?? ''}' : '';
  }

  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async {
    final json = await _send('POST', '/speech/edit', body: request.toJson());
    return DictationEditResult.fromJson(_asMap(json));
  }

  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    await _ensureSession();
    final firstSession = _sessionId;
    if (firstSession == null || firstSession.isEmpty) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    try {
      return await _connectSpeechStream(modelId, sampleRate: sampleRate);
    } on SpeechException catch (error) {
      // Сервер проверяет сессию до открытия модели, поэтому
      // `session_expired` и `session_unknown` означают устаревший локальный
      // id. Это случается после долгой фоновой вкладки или перезапуска
      // агента: остальные запросы лечатся в `_send`, и поток обязан так же
      // один раз пройти рукопожатие заново, иначе диктовка падает до
      // следующего heartbeat.
      if (error.code != 'session_expired' && error.code != 'session_unknown') {
        rethrow;
      }
      // Параллельный запрос мог уже получить новую сессию: чужой свежий id
      // не сбрасываем.
      if (_sessionId == firstSession) _sessionId = null;
      await _ensureSession();
      final next = _sessionId;
      if (next == null || next.isEmpty) rethrow;
      return _connectSpeechStream(modelId, sampleRate: sampleRate);
    }
  }

  /// Открывает WebSocket и ждёт прикладной `ready` от сервера.
  ///
  /// Одна попытка и один сокет: повтор после отказа по сессии делает
  /// [openSpeechStream], чтобы не держать два соединения на один вызов.
  Future<SpeechStreamHandle> _connectSpeechStream(
    String modelId, {
    required int sampleRate,
  }) async {
    final sessionId = _sessionId;
    if (sessionId == null || sessionId.isEmpty) {
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    final basePath = baseUri.path.replaceAll(RegExp(r'/+$'), '');
    final uri = baseUri.replace(
      scheme: baseUri.scheme == 'https' ? 'wss' : 'ws',
      path: '$basePath/api/v1/speech/stream',
      queryParameters: {'model': modelId, 'sampleRate': '$sampleRate'},
    );
    final channel = WebSocketChannel.connect(
      uri,
      protocols: ['pw-speech-v1', 'bearer.$token'],
    );
    await channel.ready.timeout(timeout);
    // Пока шло соединение, могло пройти рукопожатие: используем самый
    // свежий id, а не прочитанный до `ready`.
    final currentSessionId = _sessionId;
    if (currentSessionId == null || currentSessionId.isEmpty) {
      await channel.sink.close();
      throw const AgentApiException(
        503,
        'session_unavailable',
        'client session is not available',
      );
    }
    final stream = _RemoteSpeechStream(
      channel,
      sessionId: currentSessionId,
      sessionChanges: _sessionIdChanges.stream,
    );
    try {
      await stream.ready.timeout(timeout);
    } on Object {
      await stream.cancel();
      rethrow;
    }
    return stream;
  }

  SpeechModelInfo _speechModel(Map<String, dynamic> map) {
    final manifestJson = map['manifest'];
    final manifest = manifestJson is Map
        ? SpeechModelManifest.fromJson(Map<String, dynamic>.from(manifestJson))
        : SpeechModelManifest(
            id: '${map['id'] ?? ''}',
            title: '${map['title'] ?? ''}',
            family: map['kind'] == 'offline'
                ? SpeechModelFamily.offlineWhisper
                : SpeechModelFamily.onlineTransducer,
            modelType: '${map['modelType'] ?? ''}',
            languages: [
              for (final language in map['languages'] as List? ?? const [])
                if (language is String) language,
            ],
            sourceRepo: '',
            revision: '',
            assets: const [],
          );
    return SpeechModelInfo(
      manifest: manifest,
      legacySizeBytes: manifestJson is Map ? null : _int(map, 'sizeBytes'),
      status:
          SpeechModelStatus.values.asNameMap()['${map['status']}'] ??
          (map['installed'] == true
              ? SpeechModelStatus.ready
              : map['installing'] == true
              ? SpeechModelStatus.downloading
              : SpeechModelStatus.missing),
      receivedBytes: _int(map, 'receivedBytes'),
      filesComplete: map['filesComplete'] == true || map['installed'] == true,
      error: map['error'] is String ? map['error'] as String : null,
      validationError: map['validationError'] is String
          ? map['validationError'] as String
          : null,
      validationLog: map['validationLog'] is String
          ? map['validationLog'] as String
          : null,
    );
  }
}

/// WebSocket-поток диктовки для удалённого агента.
final class _RemoteSpeechStream implements SpeechStreamHandle {
  _RemoteSpeechStream(
    this._channel, {
    required String sessionId,
    Stream<String>? sessionChanges,
  }) {
    _subscription = _channel.stream.listen(
      _onMessage,
      onError: _onError,
      onDone: _onDone,
    );
    _sessionSub = sessionChanges?.listen(_onSessionChanged);
    _channel.sink.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': sessionId}),
    );
  }

  final WebSocketChannel _channel;
  final _events = StreamController<SpeechStreamEvent>.broadcast();
  final _ready = Completer<void>();
  late final StreamSubscription<Object?> _subscription;
  StreamSubscription<String>? _sessionSub;
  Completer<String>? _result;
  String? _wsSessionId;
  var _closed = false;

  /// Завершается после `ready` от сервера или ошибкой при отказе.
  Future<void> get ready => _ready.future;

  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  @override
  void addPcm16(Uint8List bytes) {
    if (!_closed && _ready.isCompleted) _channel.sink.add(bytes);
  }

  @override
  Future<String> finish() async {
    if (_closed) return '';
    final result = _result ??= Completer<String>();
    _channel.sink.add(jsonEncode({'type': 'stop'}));
    return result.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () => throw StateError('speech stream timed out'),
    );
  }

  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('speech stream cancelled'));
    }
    // finish() мог уже ждать результат: без завершения будущего он провисит
    // до двухминутного таймаута, хотя запись уже отменена.
    final result = _result;
    if (result != null && !result.isCompleted) {
      result.completeError(StateError('speech stream cancelled'));
    }
    await _sessionSub?.cancel();
    _sessionSub = null;
    await _subscription.cancel();
    await _channel.sink.close();
    await _events.close();
  }

  /// Сообщает серверу новый id сессии, не разрывая текущий поток.
  void _onSessionChanged(String sessionId) {
    if (_closed || sessionId.isEmpty) return;
    _channel.sink.add(jsonEncode({'type': 'session', 'sessionId': sessionId}));
  }

  void _onMessage(Object? message) {
    if (message is! String) return;
    final Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(message);
      if (raw is! Map) return;
      decoded = Map<String, dynamic>.from(raw);
    } on FormatException {
      return;
    }
    switch (decoded['type']) {
      case 'ready':
        final wsSessionId = decoded['wsSessionId'];
        if (wsSessionId is String) _wsSessionId = wsSessionId;
        if (!_ready.isCompleted) _ready.complete();
      case 'session-ok':
        final wsSessionId = decoded['wsSessionId'];
        if (wsSessionId is String) _wsSessionId = wsSessionId;
      case 'partial':
        if (!_events.isClosed) {
          _events.add(SpeechStreamEvent.partial('${decoded['text'] ?? ''}'));
        }
      case 'segment':
        if (!_events.isClosed) {
          _events.add(
            SpeechStreamEvent.segmentFinal('${decoded['text'] ?? ''}'),
          );
        }
      case 'final':
        final text = '${decoded['text'] ?? ''}';
        final result = _result;
        if (result != null && !result.isCompleted) result.complete(text);
        _close();
      case 'error':
        final code = '${decoded['code'] ?? 'recognition_failed'}';
        final message = '${decoded['message'] ?? 'recognition failed'}';
        final error = SpeechException(code, message);
        if (!_ready.isCompleted) _ready.completeError(error);
        final result = _result;
        if (result != null && !result.isCompleted) {
          result.completeError(error);
        }
        if (!_events.isClosed) {
          _events.add(SpeechStreamEvent.error(message));
        }
        _close();
    }
  }

  void _onError(Object error, StackTrace stack) {
    if (!_ready.isCompleted) _ready.completeError(error);
    final result = _result;
    if (result != null && !result.isCompleted) result.completeError(error);
    if (!_events.isClosed) {
      _events.add(SpeechStreamEvent.error('$error'));
    }
    _close();
  }

  void _onDone() {
    if (_closed) return;
    final code = _channel.closeCode;
    final reason = _channel.closeReason;
    final message = reason == null || reason.isEmpty
        ? 'speech stream closed'
        : reason;
    final streamId = _wsSessionId;
    final error = SpeechException(
      'stream_closed',
      [if (code == null) message else '$message ($code)', ?streamId].join(', '),
    );
    if (!_ready.isCompleted) _ready.completeError(error);
    final result = _result;
    if (result != null && !result.isCompleted) result.completeError(error);
    if (!_events.isClosed) {
      _events.add(SpeechStreamEvent.error(error.message));
    }
    _close();
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    unawaited(_sessionSub?.cancel());
    _sessionSub = null;
    unawaited(_events.close());
  }
}
