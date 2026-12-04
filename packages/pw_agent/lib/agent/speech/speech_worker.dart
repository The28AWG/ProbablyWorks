/// Распознавание речи sherpa-onnx в отдельном изоляте.
///
/// Изолят держит загруженные модели и потоки. HTTP-сервер и агент не
/// блокируются загрузкой модели и декодированием, а нативные вызовы остаются
/// в одном месте. Каждый поток диктовки живёт до остановки записи.
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

/// Один поток распознавания в worker-изоляте.
final class WorkerSpeechStream implements SpeechStreamHandle {
  WorkerSpeechStream._(this._worker, this._id) {
    _worker._streams[_id] = this;
  }

  final SpeechWorker _worker;
  final int _id;
  final _events = StreamController<SpeechStreamEvent>.broadcast();
  var _closed = false;

  /// Промежуточные гипотезы и ошибки. Итоговый текст возвращает [finish].
  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  /// Добавляет PCM16LE mono. Метод не ждёт ответа worker-а.
  @override
  void addPcm16(Uint8List bytes) {
    if (_closed) return;
    _worker._send({
      'command': 'stream.audio',
      'streamId': _id,
      'pcm': TransferableTypedData.fromList([bytes]),
    });
  }

  /// Завершает поток и возвращает итоговый текст.
  @override
  Future<String> finish() async {
    if (_closed) return '';
    _closed = true;
    try {
      final response = await _worker._request({
        'command': 'stream.finish',
        'streamId': _id,
      });
      return response['text'] as String? ?? '';
    } finally {
      _worker._streams.remove(_id);
      await _events.close();
    }
  }

  /// Отменяет поток без ожидания результата.
  @override
  Future<void> cancel() async {
    if (_closed) return;
    _closed = true;
    _worker._send({'command': 'stream.close', 'streamId': _id});
    _worker._streams.remove(_id);
    await _events.close();
  }

  void _partial(String text) {
    if (!_closed && !_events.isClosed) {
      _events.add(SpeechStreamEvent.partial(text));
    }
  }

  void _error(String message) {
    if (!_closed && !_events.isClosed) {
      _events.add(SpeechStreamEvent.error(message));
    }
  }
}

/// Клиент worker-изолята.
final class SpeechWorker {
  SpeechWorker._(
    this._isolate,
    this._port,
    this._errors,
    this._sendPort,
    this._pending,
    this._streams,
  );

  final Isolate _isolate;
  final ReceivePort _port;
  final ReceivePort _errors;
  final SendPort _sendPort;
  final Map<int, Completer<Map<Object?, Object?>>> _pending;
  final Map<int, WorkerSpeechStream> _streams;

  var _nextId = 0;
  var _closed = false;

  /// Загружает нативную библиотеку и запускает worker.
  ///
  /// [nativePath] — каталог с `libsherpa-onnx-c-api.so` для headless-сборки.
  /// null — путь определяется пакетом (разработка и Flutter bundle).
  static Future<SpeechWorker> start({String? nativePath}) async {
    final port = ReceivePort();
    final ready = Completer<Map<Object?, Object?>>();
    final errors = ReceivePort();
    final pending = <int, Completer<Map<Object?, Object?>>>{};
    final streams = <int, WorkerSpeechStream>{};

    port.listen((message) {
      if (message is Map && message['type'] == 'worker.ready') {
        if (!ready.isCompleted) ready.complete(message);
        return;
      }
      if (message is! Map) return;
      final streamId = message['streamId'];
      if (streamId is int) {
        final stream = streams[streamId];
        if (stream == null) return;
        switch (message['type']) {
          case 'partial':
            stream._partial(message['text'] as String? ?? '');
          case 'error':
            stream._error(
              message['message'] as String? ?? 'recognition failed',
            );
        }
        return;
      }
      final id = message['id'];
      if (id is int) {
        pending.remove(id)?.complete(message);
      }
    });
    errors.listen((message) {
      final error = StateError('Speech worker exited: $message');
      if (!ready.isCompleted) ready.completeError(error);
      for (final completer in pending.values) {
        if (!completer.isCompleted) completer.completeError(error);
      }
      pending.clear();
    });

    final isolate = await Isolate.spawn(
      _entry,
      <Object?>[port.sendPort, nativePath],
      debugName: 'pw-speech',
      onError: errors.sendPort,
      errorsAreFatal: true,
    );
    try {
      final info = await ready.future.timeout(const Duration(seconds: 15));
      final initError = info['error'];
      if (initError is String && initError.isNotEmpty) {
        throw StateError('sherpa-onnx is unavailable: $initError');
      }
      final sendPort = info['port'];
      if (sendPort is! SendPort) {
        throw StateError('Speech worker did not report its port');
      }
      return SpeechWorker._(isolate, port, errors, sendPort, pending, streams);
    } on Object {
      isolate.kill(priority: Isolate.immediate);
      port.close();
      errors.close();
      rethrow;
    }
  }

  /// Расшифровывает готовый звук офлайн-моделью.
  Future<String> transcribeOffline({
    required SpeechModelDescriptor model,
    required Map<SpeechAssetRole, String> paths,
    required Uint8List pcm16,
    required int sampleRate,
  }) async {
    final response = await _request({
      'command': 'transcribe.offline',
      'modelId': model.id,
      'modelType': model.modelType,
      'paths': paths.map((key, value) => MapEntry(key.name, value)),
      'pcm': TransferableTypedData.fromList([pcm16]),
      'sampleRate': sampleRate,
    });
    return response['text'] as String? ?? '';
  }

  /// Открывает поток для потоковой модели.
  Future<WorkerSpeechStream> openStream({
    required SpeechModelDescriptor model,
    required Map<SpeechAssetRole, String> paths,
    required int sampleRate,
  }) async {
    final id = _nextId++;
    final stream = WorkerSpeechStream._(this, id);
    _streams[id] = stream;
    try {
      await _request({
        'id': id,
        'command': 'stream.open',
        'modelId': model.id,
        'modelType': model.modelType,
        'paths': paths.map((key, value) => MapEntry(key.name, value)),
        'sampleRate': sampleRate,
      });
      return stream;
    } on Object {
      _streams.remove(id);
      rethrow;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      final id = _nextId++;
      final completer = Completer<Map<Object?, Object?>>();
      _pending[id] = completer;
      _sendPort.send({'id': id, 'command': 'dispose'});
      await completer.future.timeout(const Duration(seconds: 2));
    } on Object {
      // Изолят мог уже завершиться.
    } finally {
      for (final completer in _pending.values) {
        if (!completer.isCompleted) {
          completer.completeError(StateError('closed'));
        }
      }
      _pending.clear();
      _isolate.kill(priority: Isolate.immediate);
      _port.close();
      _errors.close();
    }
  }

  Future<Map<Object?, Object?>> _request(Map<String, Object?> message) async {
    if (_closed) throw StateError('Speech worker is closed');
    final id = message['id'] as int? ?? _nextId++;
    final completer = Completer<Map<Object?, Object?>>();
    _pending[id] = completer;
    _sendPort.send({...message, 'id': id});
    final response = await completer.future.timeout(
      const Duration(minutes: 2),
      onTimeout: () {
        _pending.remove(id);
        throw StateError('Speech worker request timed out');
      },
    );
    if (response['error'] case final error?) {
      throw SpeechException('transcription_failed', '$error');
    }
    return response;
  }

  void _send(Map<String, Object?> message) {
    if (_closed) return;
    _sendPort.send(message);
  }
}

/// Точка входа worker-изолята.
void _entry(List<Object?> args) {
  final main = args.first as SendPort;
  final nativePath = args[1] as String?;
  final receive = ReceivePort();
  String? initError;
  try {
    sherpa.initBindings(nativePath);
  } on Object catch (error, stack) {
    initError = '$error';
    AppLog.root.warning('cannot load sherpa-onnx', error, stack);
  }
  // Ошибку инициализации отдаём родителю сразу: иначе он считает рантайм
  // доступным и узнаёт о проблеме только при первой диктовке.
  main.send(<Object?, Object?>{
    'type': 'worker.ready',
    'port': receive.sendPort,
    'error': initError,
  });

  final online = <String, sherpa.OnlineRecognizer>{};
  final offline = <String, sherpa.OfflineRecognizer>{};
  final sessions = <int, _OnlineSession>{};

  receive.listen((message) {
    if (message is! Map) return;
    final id = message['id'];
    try {
      if (initError != null) {
        throw StateError('sherpa-onnx is unavailable: $initError');
      }
      switch (message['command']) {
        case 'transcribe.offline':
          final text = _transcribeOffline(
            offline,
            message['modelId'] as String,
            _paths(message),
            _pcm(message['pcm']),
            (message['sampleRate'] as num?)?.toInt() ?? 16000,
            message['modelType'] as String? ?? '',
          );
          main.send(<Object?, Object?>{'id': id, 'text': text});
        case 'stream.open':
          final sampleRate = (message['sampleRate'] as num?)?.toInt() ?? 16000;
          final recognizer = _onlineRecognizer(
            online,
            message['modelId'] as String,
            _paths(message),
            message['modelType'] as String? ?? '',
          );
          sessions[id as int] = _OnlineSession(
            recognizer: recognizer,
            stream: recognizer.createStream(),
            sampleRate: sampleRate,
          );
          main.send(<Object?, Object?>{'id': id});
        case 'stream.audio':
          final session = sessions[message['streamId'] as int];
          if (session == null) return;
          final text = session.accept(_pcm(message['pcm']));
          if (text != null) {
            main.send(<Object?, Object?>{
              'type': 'partial',
              'streamId': message['streamId'],
              'text': text,
            });
          }
        case 'stream.finish':
          final streamId = message['streamId'] as int;
          final session = sessions.remove(streamId);
          final text = session?.finish() ?? '';
          session?.free();
          main.send(<Object?, Object?>{'id': id, 'text': text});
        case 'stream.close':
          final session = sessions.remove(message['streamId'] as int);
          session?.free();
        case 'dispose':
          for (final session in sessions.values) {
            session.free();
          }
          for (final recognizer in online.values) {
            recognizer.free();
          }
          for (final recognizer in offline.values) {
            recognizer.free();
          }
          main.send(<Object?, Object?>{'id': id});
          receive.close();
      }
    } on Object catch (error, stack) {
      AppLog.root.warning('speech worker command failed', error, stack);
      if (message['command'] == 'stream.audio') {
        main.send(<Object?, Object?>{
          'type': 'error',
          'streamId': message['streamId'],
          'message': '$error',
        });
      } else {
        main.send(<Object?, Object?>{'id': id, 'error': '$error'});
      }
    }
  });
}

Map<SpeechAssetRole, String> _paths(Map message) {
  final raw = message['paths'];
  if (raw is! Map) return const {};
  return {
    for (final role in SpeechAssetRole.values)
      if (raw[role.name] case final String path) role: path,
  };
}

Uint8List _pcm(Object? raw) => switch (raw) {
  TransferableTypedData data => data.materialize().asUint8List(),
  Uint8List data => data,
  _ => Uint8List(0),
};

Float32List _floatSamples(Uint8List pcm16) {
  final data = ByteData.sublistView(pcm16);
  final count = pcm16.length ~/ 2;
  final samples = Float32List(count);
  for (var i = 0; i < count; i++) {
    samples[i] = data.getInt16(i * 2, Endian.little) / 32768.0;
  }
  return samples;
}

sherpa.OnlineRecognizer _onlineRecognizer(
  Map<String, sherpa.OnlineRecognizer> cache,
  String modelId,
  Map<SpeechAssetRole, String> paths,
  String modelType,
) {
  final existing = cache[modelId];
  if (existing != null) return existing;
  final recognizer = sherpa.OnlineRecognizer(
    sherpa.OnlineRecognizerConfig(
      model: sherpa.OnlineModelConfig(
        transducer: sherpa.OnlineTransducerModelConfig(
          encoder: paths[SpeechAssetRole.encoder] ?? '',
          decoder: paths[SpeechAssetRole.decoder] ?? '',
          joiner: paths[SpeechAssetRole.joiner] ?? '',
        ),
        tokens: paths[SpeechAssetRole.tokens] ?? '',
        numThreads: Platform.numberOfProcessors.clamp(1, 4),
        provider: 'cpu',
        debug: false,
        modelType: modelType,
      ),
      enableEndpoint: true,
      rule1MinTrailingSilence: 2.4,
      rule2MinTrailingSilence: 1.2,
      rule3MinUtteranceLength: 30,
    ),
  );
  cache[modelId] = recognizer;
  return recognizer;
}

String _transcribeOffline(
  Map<String, sherpa.OfflineRecognizer> cache,
  String modelId,
  Map<SpeechAssetRole, String> paths,
  Uint8List pcm16,
  int sampleRate,
  String modelType,
) {
  final recognizer = cache[modelId] ??= sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(
      feat: const sherpa.FeatureConfig(sampleRate: 16000, featureDim: 80),
      model: sherpa.OfflineModelConfig(
        whisper: sherpa.OfflineWhisperModelConfig(
          encoder: paths[SpeechAssetRole.encoder] ?? '',
          decoder: paths[SpeechAssetRole.decoder] ?? '',
          language: '',
          task: 'transcribe',
        ),
        tokens: paths[SpeechAssetRole.tokens] ?? '',
        numThreads: Platform.numberOfProcessors.clamp(1, 4),
        debug: false,
        modelType: modelType,
      ),
    ),
  );
  final stream = recognizer.createStream();
  try {
    stream.acceptWaveform(
      samples: _floatSamples(pcm16),
      sampleRate: sampleRate,
    );
    recognizer.decode(stream);
    return recognizer.getResult(stream).text.trim();
  } finally {
    stream.free();
  }
}

final class _OnlineSession {
  _OnlineSession({
    required this.recognizer,
    required this.stream,
    required this.sampleRate,
  });

  final sherpa.OnlineRecognizer recognizer;
  final sherpa.OnlineStream stream;
  final int sampleRate;
  String _committed = '';
  String _last = '';

  String? accept(Uint8List pcm16) {
    stream.acceptWaveform(
      samples: _floatSamples(pcm16),
      sampleRate: sampleRate,
    );
    while (recognizer.isReady(stream)) {
      recognizer.decode(stream);
    }
    final current = recognizer.getResult(stream).text.trim();
    final text = _join([_committed, current]);
    if (recognizer.isEndpoint(stream)) {
      _committed = text;
      recognizer.reset(stream);
    }
    if (text == _last) return null;
    _last = text;
    return text;
  }

  String finish() {
    // Полсекунды тишины закрывают последнее слово: без этого хвост фразы
    // иногда не попадает в результат потоковой модели.
    stream.acceptWaveform(
      samples: Float32List(sampleRate ~/ 2),
      sampleRate: sampleRate,
    );
    stream.inputFinished();
    while (recognizer.isReady(stream)) {
      recognizer.decode(stream);
    }
    return _join([_committed, recognizer.getResult(stream).text.trim()]);
  }

  void free() => stream.free();

  static String _join(List<String> parts) => parts
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .join(' ');
}
