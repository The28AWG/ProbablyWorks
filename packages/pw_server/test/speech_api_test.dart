import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

const _speechManifest = SpeechModelManifest(
  id: 'test',
  title: 'Test streaming',
  family: SpeechModelFamily.onlineTransducer,
  modelType: 'zipformer2',
  languages: ['ru'],
  sourceRepo: 'owner/repo',
  revision: 'main',
  assets: [
    SpeechAsset(
      role: SpeechAssetRole.encoder,
      path: 'encoder.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.decoder,
      path: 'decoder.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.joiner,
      path: 'joiner.onnx',
      sizeBytes: 42,
    ),
    SpeechAsset(
      role: SpeechAssetRole.tokens,
      path: 'tokens.txt',
      sizeBytes: 42,
    ),
  ],
);

const _token = 'speech-token';

void main() {
  late _Backend backend;
  late _Speech speech;
  late ApiServer server;
  late HttpClient client;
  late String base;

  setUp(() async {
    backend = _Backend();
    speech = _Speech();
    server = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      speechApi: speech,
    );
    final port = await server.start();
    base = 'http://127.0.0.1:$port/api/v1';
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await backend.dispose();
  });

  Future<Map<String, dynamic>> jsonRequest(
    String method,
    String path, {
    Map<String, Object?>? body,
  }) async {
    final request = await client.openUrl(method, Uri.parse('$base$path'));
    request.headers.set('Authorization', 'Bearer $_token');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    expect(response.statusCode, lessThan(300));
    if (response.statusCode == HttpStatus.noContent) return const {};
    return jsonDecode(await utf8.decoder.bind(response).join())
        as Map<String, dynamic>;
  }

  Future<String> openSession() async {
    final json = await jsonRequest('POST', '/client/handshake', body: const {});
    return json['sessionId'] as String;
  }

  test('returns the speech catalog and changes models', () async {
    final catalog = await jsonRequest('GET', '/speech');
    expect(catalog['selectedId'], 'test');
    expect(catalog['supportsModelManifests'], isTrue);
    expect(catalog['supportsDictationEditing'], isTrue);
    final model = (catalog['models'] as List).single as Map;
    expect(model['kind'], 'streaming');
    expect(model['installed'], true);

    await jsonRequest('POST', '/speech/models/test/install');
    expect(speech.installed, contains('test'));

    await jsonRequest('PUT', '/speech/model', body: {'id': 'test'});
    expect(speech.selected, 'test');

    await jsonRequest('DELETE', '/speech/models/test');
    expect(speech.removed, contains('test'));
  });

  test('inspects Hugging Face and saves a manifest', () async {
    final repo = await jsonRequest(
      'POST',
      '/speech/hugging-face',
      body: {'repo': 'owner/repo'},
    );
    expect(repo['repoId'], 'owner/repo');
    expect(repo['revision'], 'main');
    expect((repo['files'] as List).single['path'], 'encoder.onnx');

    await jsonRequest('POST', '/speech/models', body: _speechManifest.toJson());
    expect(speech.saved?.id, 'test');
  });

  test('acknowledges validation without claiming it has succeeded', () async {
    final request = await client.postUrl(
      Uri.parse('$base/speech/models/test/validate'),
    );
    request.headers.set('Authorization', 'Bearer $_token');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.accepted);
    expect(jsonDecode(await utf8.decoder.bind(response).join()), {
      'started': true,
      'id': 'test',
    });
    expect(speech.validated, contains('test'));
  });

  test('rejects malformed manifests before changing the catalog', () async {
    final json = _speechManifest.toJson();
    for (final fields in [
      {'languages': 'en'},
      {'family': 'unknown'},
      {'assets': {}},
      {
        'assets': [
          for (final asset in _speechManifest.assets)
            {...asset.toJson(), 'sizeBytes': -1},
        ],
      },
    ]) {
      final request = await client.postUrl(Uri.parse('$base/speech/models'));
      request.headers
        ..set('Authorization', 'Bearer $_token')
        ..contentType = ContentType.json;
      request.write(jsonEncode({...json, ...fields}));
      final response = await request.close();
      expect(response.statusCode, HttpStatus.badRequest);
      await response.drain<void>();
      expect(speech.saved, isNull);
    }
  });

  test('transcribes PCM16 bytes', () async {
    final request = await client.postUrl(
      Uri.parse('$base/speech/transcribe?model=test&sampleRate=16000'),
    );
    request.headers
      ..set('Authorization', 'Bearer $_token')
      ..contentType = ContentType.binary;
    request.add(Uint8List.fromList([1, 2, 3, 4]));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.ok);
    final json = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    expect(json['text'], 'hello');
    expect(speech.lastPcm, [1, 2, 3, 4]);
  });

  test('applies a voice edit to the caller draft', () async {
    final json = await jsonRequest(
      'POST',
      '/speech/edit',
      body: {
        'text': 'Однажды в зимнюю пору',
        'transcript': 'эээ нет это была летняя пора',
        'previousText': 'Однажды в пору',
        'decisions': [
          {
            'id': 'd0',
            'rawText': 'однажды в эээ пору',
            'kind': 'dictate',
            'status': 'applied',
            'createdAt': '2026-12-06T10:00:00.000Z',
            'summary': 'Дополнено',
          },
        ],
      },
    );

    expect(json['text'], 'Однажды в зимнюю пору edited');
    expect(json['changed'], true);
    expect((json['decision'] as Map)['kind'], 'edit');
    expect(speech.lastEdit?.transcript, 'эээ нет это была летняя пора');
    expect(speech.lastEdit?.decisions.single.id, 'd0');
    expect(speech.lastEdit?.previousText, 'Однажды в пору');
  });

  test('rejects a malformed voice edit before calling the editor', () async {
    final request = await client.postUrl(Uri.parse('$base/speech/edit'));
    request.headers
      ..set('Authorization', 'Bearer $_token')
      ..contentType = ContentType.json;
    request.write(jsonEncode({'text': 'draft'}));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.badRequest);
    final json = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    expect((json['error'] as Map)['code'], 'bad_dictation_edit');
    expect(speech.lastEdit, isNull);
  });

  test('maps a speech domain error to an HTTP response', () async {
    speech.transcribeError = const SpeechException(
      'model_missing',
      'speech model is not installed',
    );
    final request = await client.postUrl(
      Uri.parse('$base/speech/transcribe?model=test&sampleRate=16000'),
    );
    request.headers
      ..set('Authorization', 'Bearer $_token')
      ..contentType = ContentType.binary;
    request.add(Uint8List.fromList([1, 2]));
    final response = await request.close();
    expect(response.statusCode, HttpStatus.notFound);
    final json = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    expect((json['error'] as Map)['code'], 'model_missing');
  });

  test('rejects an invalid sample rate', () async {
    final request = await client.postUrl(
      Uri.parse('$base/speech/transcribe?model=test&sampleRate=-1'),
    );
    request.headers
      ..set('Authorization', 'Bearer $_token')
      ..contentType = ContentType.binary;
    final response = await request.close();
    expect(response.statusCode, HttpStatus.badRequest);
    final json = jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    expect((json['error'] as Map)['code'], 'bad_sample_rate');
  });

  test('streams audio over WebSocket and returns the final text', () async {
    final sessionId = await openSession();
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${Uri.parse(base).port}/api/v1/speech/stream'
      '?model=test&sampleRate=16000',
      protocols: ['pw-speech-v1', 'bearer.$_token'],
    );
    addTearDown(socket.close);
    final messages = StreamIterator<dynamic>(socket);
    addTearDown(messages.cancel);

    socket.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': sessionId}),
    );
    expect(await messages.moveNext(), isTrue);
    final ready = jsonDecode('${messages.current}') as Map;
    expect(ready['type'], 'ready');
    expect(ready['wsSessionId'], isA<String>());

    socket.add(Uint8List.fromList([1, 2]));
    if (!await messages.moveNext()) fail('partial event is missing');
    final partial = messages.current;
    expect(jsonDecode('$partial')['type'], 'partial');

    socket.add(jsonEncode({'type': 'stop'}));
    if (!await messages.moveNext()) fail('final event is missing');
    final finalMessage = messages.current;
    expect(jsonDecode('$finalMessage')['type'], 'final');
    expect(jsonDecode('$finalMessage')['text'], 'hello');
  });

  test('forwards a completed hands-free segment', () async {
    final sessionId = await openSession();
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${Uri.parse(base).port}/api/v1/speech/stream'
      '?model=test&sampleRate=16000',
      protocols: ['pw-speech-v1', 'bearer.$_token'],
    );
    addTearDown(socket.close);
    final messages = StreamIterator<dynamic>(socket);
    addTearDown(messages.cancel);

    socket.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': sessionId}),
    );
    expect(await messages.moveNext(), isTrue);
    expect(jsonDecode('${messages.current}')['type'], 'ready');

    speech.lastHandle!.emitSegment('готовая фраза');
    if (!await messages.moveNext()) fail('segment event is missing');
    final segment = jsonDecode('${messages.current}') as Map;
    expect(segment['type'], 'segment');
    expect(segment['text'], 'готовая фраза');

    socket.add(jsonEncode({'type': 'stop'}));
    if (!await messages.moveNext()) fail('final event is missing');
    expect(jsonDecode('${messages.current}')['type'], 'final');
  });

  test('rejects an unknown session before opening the model', () async {
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${Uri.parse(base).port}/api/v1/speech/stream'
      '?model=test&sampleRate=16000',
      protocols: ['pw-speech-v1', 'bearer.$_token'],
    );
    addTearDown(socket.close);
    final messages = StreamIterator<dynamic>(socket);
    addTearDown(messages.cancel);

    socket.add(
      jsonEncode({
        'type': 'hello',
        'protocol': 1,
        'sessionId': 'unknown-session',
      }),
    );
    expect(await messages.moveNext(), isTrue);
    final error = jsonDecode('${messages.current}') as Map;
    expect(error['type'], 'error');
    expect(error['code'], 'session_unknown');
    expect(await messages.moveNext(), isFalse);
    // Сессия проверяется до `openSpeechStream`: отказ не должен будить
    // модель и worker.
    expect(speech.opened, 0);
  });

  test('accepts a new session id without closing the stream', () async {
    final first = await openSession();
    final second = await openSession();
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:${Uri.parse(base).port}/api/v1/speech/stream'
      '?model=test&sampleRate=16000',
      protocols: ['pw-speech-v1', 'bearer.$_token'],
    );
    addTearDown(socket.close);
    final messages = StreamIterator<dynamic>(socket);
    addTearDown(messages.cancel);

    socket.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': first}),
    );
    expect(await messages.moveNext(), isTrue);
    expect(jsonDecode('${messages.current}')['type'], 'ready');

    socket.add(jsonEncode({'type': 'session', 'sessionId': second}));
    if (!await messages.moveNext()) fail('session acknowledgement is missing');
    final updated = jsonDecode('${messages.current}') as Map;
    expect(updated['type'], 'session-ok');
    expect(updated['sessionId'], second);

    socket.add(jsonEncode({'type': 'stop'}));
    if (!await messages.moveNext()) fail('final event is missing');
    expect(jsonDecode('${messages.current}')['type'], 'final');
  });

  test('closes an idle speech stream', () async {
    await server.stop();
    server = ApiServer(
      backend,
      _token,
      port: 0,
      requireSession: false,
      speechApi: speech,
      speechIdleTimeout: const Duration(milliseconds: 100),
    );
    final port = await server.start();
    base = 'http://127.0.0.1:$port/api/v1';
    final sessionId = await openSession();
    final socket = await WebSocket.connect(
      'ws://127.0.0.1:$port/api/v1/speech/stream'
      '?model=test&sampleRate=16000',
      protocols: ['pw-speech-v1', 'bearer.$_token'],
    );
    addTearDown(socket.close);
    final messages = StreamIterator<dynamic>(socket);
    addTearDown(messages.cancel);

    socket.add(
      jsonEncode({'type': 'hello', 'protocol': 1, 'sessionId': sessionId}),
    );
    expect(await messages.moveNext(), isTrue);
    expect(jsonDecode('${messages.current}')['type'], 'ready');

    if (!await messages.moveNext()) fail('idle error is missing');
    final error = jsonDecode('${messages.current}') as Map;
    expect(error['type'], 'error');
    expect(error['code'], 'idle_timeout');
    expect(await messages.moveNext(), isFalse);
  });
}

final class _Backend implements AgentApi {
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

  Future<void> dispose() => Future<void>.value();
}

final class _Speech implements SpeechApi {
  final installed = <String>[];
  final validated = <String>[];
  SpeechModelManifest? saved;
  final removed = <String>[];
  String? selected;
  List<int>? lastPcm;
  DictationEditRequest? lastEdit;
  Object? transcribeError;
  _Handle? lastHandle;
  var opened = 0;

  @override
  Future<SpeechCatalog> speechCatalog() async => const SpeechCatalog(
    selectedId: 'test',
    supportsDictationEditing: true,
    models: [
      SpeechModelInfo(
        manifest: _speechManifest,
        status: SpeechModelStatus.ready,
        filesComplete: true,
      ),
    ],
  );

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) async =>
      SpeechRepository(
        repoId: repo,
        revision: 'main',
        files: const [
          SpeechRepositoryFile(path: 'encoder.onnx', sizeBytes: 42),
        ],
      );

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) async {
    saved = manifest;
  }

  @override
  Future<void> validateSpeechModel(String id) async {
    validated.add(id);
  }

  @override
  Future<void> installSpeechModel(String id) async => installed.add(id);

  @override
  Future<void> cancelSpeechModelInstall(String id) => Future<void>.value();

  @override
  Future<void> removeSpeechModel(String id) async => removed.add(id);

  @override
  Future<void> selectSpeechModel(String id) async => selected = id;

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async {
    if (transcribeError case final error?) throw error;
    lastPcm = pcm16.toList();
    return 'hello';
  }

  @override
  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async {
    lastEdit = request;
    return DictationEditResult(
      text: '${request.text} edited',
      changed: true,
      decision: DictationDecision(
        id: 'd1',
        rawText: request.transcript,
        kind: DictationEditKind.edit,
        status: DictationEditStatus.applied,
        createdAt: DateTime.utc(2026, 12, 6),
        summary: 'edited',
      ),
    );
  }

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    opened++;
    final handle = _Handle();
    lastHandle = handle;
    return handle;
  }
}

final class _Handle implements SpeechStreamHandle {
  final _events = StreamController<SpeechStreamEvent>.broadcast();

  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  void emitSegment(String text) =>
      _events.add(SpeechStreamEvent.segmentFinal(text));

  @override
  void addPcm16(Uint8List bytes) {
    _events.add(SpeechStreamEvent.partial('hel'));
  }

  @override
  Future<String> finish() async {
    await _events.close();
    return 'hello';
  }

  @override
  Future<void> cancel() async {
    await _events.close();
  }
}
