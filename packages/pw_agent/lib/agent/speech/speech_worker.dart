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
import 'package:pw_agent/agent/speech/speech_recognizer_cache.dart';
import 'package:pw_agent/agent/speech/speech_runtime.dart';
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

  void _segment(String text) {
    if (!_closed && !_events.isClosed) {
      _events.add(SpeechStreamEvent.segmentFinal(text));
    }
  }

  void _error(String message) {
    if (!_closed && !_events.isClosed) {
      _events.add(SpeechStreamEvent.error(message));
    }
  }
}

/// Клиент worker-изолята.
final class SpeechWorker implements SpeechRuntime {
  SpeechWorker._(
    this._isolate,
    this._port,
    this._errors,
    this._sendPort,
    this._pending,
    this._streams,
    this._exited,
  );

  static const _requestTimeout = Duration(minutes: 2);

  final Isolate _isolate;
  final ReceivePort _port;
  final ReceivePort _errors;
  final SendPort _sendPort;
  final Map<int, Completer<Map<Object?, Object?>>> _pending;
  final Map<int, WorkerSpeechStream> _streams;
  final Completer<void> _exited;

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
    final exited = Completer<void>();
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
          case 'segment':
            stream._segment(message['text'] as String? ?? '');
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
      if (!exited.isCompleted) exited.complete();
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
      onExit: errors.sendPort,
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
      return SpeechWorker._(
        isolate,
        port,
        errors,
        sendPort,
        pending,
        streams,
        exited,
      );
    } on Object {
      isolate.kill(priority: Isolate.immediate);
      port.close();
      errors.close();
      rethrow;
    }
  }

  /// Расшифровывает готовый звук офлайн-моделью.
  @override
  Future<String> transcribeOffline(
    SpeechRuntimeModel model, {
    required Uint8List pcm16,
    required int sampleRate,
  }) async {
    final response = await _request({
      'command': 'transcribe.offline',
      ..._modelMessage(model),
      'pcm': TransferableTypedData.fromList([pcm16]),
      'sampleRate': sampleRate,
    });
    return response['text'] as String? ?? '';
  }

  /// Открывает поток для потоковой модели.
  @override
  Future<WorkerSpeechStream> openStream(
    SpeechRuntimeModel model, {
    required int sampleRate,
  }) async {
    final id = _nextId++;
    final stream = WorkerSpeechStream._(this, id);
    try {
      await _request({
        'id': id,
        'command': 'stream.open',
        ..._modelMessage(model),
        'sampleRate': sampleRate,
      });
      return stream;
    } on Object {
      // Даже при таймауте команда открытия могла уже попасть в очередь.
      await stream.cancel();
      rethrow;
    }
  }

  /// Проверяет, что конфигурация создаётся и декодирует сигнал.
  ///
  /// Это не проверка качества и не распознавание языка: короткий
  /// синтетический сигнал лишь прогоняет граф и joiner/decoder. Пустой текст
  /// считается успехом.
  @override
  Future<String> validate(SpeechRuntimeModel model) async {
    final response = await _request({
      'command': 'validate',
      ..._modelMessage(model),
    });
    return response['log'] as String? ?? '';
  }

  @override
  void retire(String id) => _send({'command': 'model.retire', 'modelId': id});

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      if (_exited.isCompleted) return;
      final id = _nextId++;
      final completer = Completer<Map<Object?, Object?>>();
      _pending[id] = completer;
      _sendPort.send({'id': id, 'command': 'dispose'});
      // dispose в общей очереди: даём уже запущенному нативному декодеру
      // тот же срок, что и обычному запросу, чтобы он освободил свои ресурсы.
      await completer.future.timeout(_requestTimeout);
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
      for (final stream in _streams.values.toList()) {
        unawaited(stream.cancel());
      }
    }
  }

  Future<Map<Object?, Object?>> _request(Map<String, Object?> message) async {
    if (_closed || _exited.isCompleted) {
      throw StateError('Speech worker is closed');
    }
    final id = message['id'] as int? ?? _nextId++;
    final completer = Completer<Map<Object?, Object?>>();
    _pending[id] = completer;
    _sendPort.send({...message, 'id': id});
    final response = await completer.future.timeout(
      _requestTimeout,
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
    if (_closed || _exited.isCompleted) return;
    _sendPort.send(message);
  }
}

Map<String, Object?> _modelMessage(SpeechRuntimeModel model) => {
  'installation': model.installation,
  'modelType': model.manifest.modelType,
  'family': model.manifest.family.name,
  'paths': model.paths.map((key, value) => MapEntry(key.name, value)),
};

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

  final online = SpeechRecognizerCache<sherpa.OnlineRecognizer>(
    (recognizer) => recognizer.free(),
  );
  final offline = SpeechRecognizerCache<sherpa.OfflineRecognizer>(
    (recognizer) => recognizer.free(),
  );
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
            message['installation'] as SpeechInstallation,
            _paths(message),
            _pcm(message['pcm']),
            (message['sampleRate'] as num?)?.toInt() ?? 16000,
            message['modelType'] as String? ?? '',
            _family(message),
          );
          main.send(<Object?, Object?>{'id': id, 'text': text});
        case 'validate':
          final log = _validate(
            _paths(message),
            message['modelType'] as String? ?? '',
            _family(message),
          );
          main.send(<Object?, Object?>{'id': id, 'log': log});
        case 'stream.open':
          final sampleRate = (message['sampleRate'] as num?)?.toInt() ?? 16000;
          final lease = online.acquire(
            message['installation'] as SpeechInstallation,
            () => _onlineRecognizer(
              _paths(message),
              message['modelType'] as String? ?? '',
              _family(message),
            ),
          );
          try {
            sessions[id as int] = _OnlineSession(
              lease: lease,
              stream: lease.recognizer.createStream(),
              sampleRate: sampleRate,
            );
          } on Object {
            lease.release();
            rethrow;
          }
          main.send(<Object?, Object?>{'id': id});
        case 'stream.audio':
          final session = sessions[message['streamId'] as int];
          if (session == null) return;
          final result = session.accept(_pcm(message['pcm']));
          if (result.text != null) {
            main.send(<Object?, Object?>{
              'type': 'partial',
              'streamId': message['streamId'],
              'text': result.text,
            });
          }
          if (result.segment != null) {
            main.send(<Object?, Object?>{
              'type': 'segment',
              'streamId': message['streamId'],
              'text': result.segment,
            });
          }
        case 'stream.finish':
          final streamId = message['streamId'] as int;
          final session = sessions.remove(streamId);
          try {
            main.send(<Object?, Object?>{
              'id': id,
              'text': session?.finish() ?? '',
            });
          } finally {
            session?.free();
          }
        case 'stream.close':
          final session = sessions.remove(message['streamId'] as int);
          session?.free();
        case 'model.retire':
          final modelId = message['modelId'] as String;
          online.retire(modelId);
          offline.retire(modelId);
        case 'dispose':
          for (final session in sessions.values) {
            session.free();
          }
          online.clear();
          offline.clear();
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

SpeechModelFamily _family(Map message) =>
    SpeechModelFamily.values.asNameMap()['${message['family']}'] ??
    SpeechModelFamily.onlineTransducer;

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
  Map<SpeechAssetRole, String> paths,
  String modelType,
  SpeechModelFamily family,
) => sherpa.OnlineRecognizer(
  sherpa.OnlineRecognizerConfig(
    model: _onlineModelConfig(family, paths, modelType),
    enableEndpoint: true,
    rule1MinTrailingSilence: 2.4,
    rule2MinTrailingSilence: 1.2,
    rule3MinUtteranceLength: 30,
  ),
);

sherpa.OnlineModelConfig _onlineCtcConfig(
  String model,
  String tokens,
  String modelType,
  int numThreads,
) {
  final type = modelType.toLowerCase();
  if (type.contains('nemo')) {
    return sherpa.OnlineModelConfig(
      nemoCtc: sherpa.OnlineNemoCtcModelConfig(model: model),
      tokens: tokens,
      numThreads: numThreads,
      provider: 'cpu',
      debug: false,
      modelType: modelType,
    );
  }
  return sherpa.OnlineModelConfig(
    zipformer2Ctc: sherpa.OnlineZipformer2CtcModelConfig(model: model),
    tokens: tokens,
    numThreads: numThreads,
    provider: 'cpu',
    debug: false,
    modelType: modelType,
  );
}

sherpa.OnlineModelConfig _onlineModelConfig(
  SpeechModelFamily family,
  Map<SpeechAssetRole, String> paths,
  String modelType,
) {
  final numThreads = Platform.numberOfProcessors.clamp(1, 4);
  final tokens = paths[SpeechAssetRole.tokens] ?? '';
  return switch (family) {
    SpeechModelFamily.onlineTransducer => sherpa.OnlineModelConfig(
      transducer: sherpa.OnlineTransducerModelConfig(
        encoder: paths[SpeechAssetRole.encoder] ?? '',
        decoder: paths[SpeechAssetRole.decoder] ?? '',
        joiner: paths[SpeechAssetRole.joiner] ?? '',
      ),
      tokens: tokens,
      numThreads: numThreads,
      provider: 'cpu',
      debug: false,
      modelType: modelType,
    ),
    SpeechModelFamily.onlineCtc => _onlineCtcConfig(
      paths[SpeechAssetRole.model] ?? '',
      tokens,
      modelType,
      numThreads,
    ),
    SpeechModelFamily.onlineParaformer => sherpa.OnlineModelConfig(
      paraformer: sherpa.OnlineParaformerModelConfig(
        encoder: paths[SpeechAssetRole.encoder] ?? '',
        decoder: paths[SpeechAssetRole.decoder] ?? '',
      ),
      tokens: tokens,
      numThreads: numThreads,
      provider: 'cpu',
      debug: false,
      modelType: modelType,
    ),
    _ => throw StateError('family ${family.name} is not a streaming model'),
  };
}

String _transcribeOffline(
  SpeechRecognizerCache<sherpa.OfflineRecognizer> cache,
  SpeechInstallation installation,
  Map<SpeechAssetRole, String> paths,
  Uint8List pcm16,
  int sampleRate,
  String modelType,
  SpeechModelFamily family,
) {
  final lease = cache.acquire(
    installation,
    () => sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        feat: const sherpa.FeatureConfig(sampleRate: 16000, featureDim: 80),
        model: _offlineModelConfig(family, paths, modelType),
      ),
    ),
  );
  try {
    return _decodeOffline(lease.recognizer, _floatSamples(pcm16), sampleRate);
  } finally {
    lease.release();
  }
}

String _decodeOffline(
  sherpa.OfflineRecognizer recognizer,
  Float32List samples,
  int sampleRate,
) {
  final stream = recognizer.createStream();
  try {
    stream.acceptWaveform(samples: samples, sampleRate: sampleRate);
    recognizer.decode(stream);
    return recognizer.getResult(stream).text.trim();
  } finally {
    stream.free();
  }
}

sherpa.OfflineModelConfig _offlineModelConfig(
  SpeechModelFamily family,
  Map<SpeechAssetRole, String> paths,
  String modelType,
) {
  final tokens = paths[SpeechAssetRole.tokens] ?? '';
  final threads = Platform.numberOfProcessors.clamp(1, 4);
  final common = (tokens: tokens, threads: threads, modelType: modelType);
  return switch (family) {
    SpeechModelFamily.offlineWhisper => sherpa.OfflineModelConfig(
      whisper: sherpa.OfflineWhisperModelConfig(
        encoder: paths[SpeechAssetRole.encoder] ?? '',
        decoder: paths[SpeechAssetRole.decoder] ?? '',
        language: '',
        task: 'transcribe',
      ),
      tokens: common.tokens,
      numThreads: common.threads,
      debug: false,
      modelType: common.modelType,
    ),
    SpeechModelFamily.offlineTransducer => sherpa.OfflineModelConfig(
      transducer: sherpa.OfflineTransducerModelConfig(
        encoder: paths[SpeechAssetRole.encoder] ?? '',
        decoder: paths[SpeechAssetRole.decoder] ?? '',
        joiner: paths[SpeechAssetRole.joiner] ?? '',
      ),
      tokens: common.tokens,
      numThreads: common.threads,
      debug: false,
      modelType: common.modelType,
    ),
    SpeechModelFamily.offlineParaformer => sherpa.OfflineModelConfig(
      paraformer: sherpa.OfflineParaformerModelConfig(
        model: paths[SpeechAssetRole.model] ?? '',
      ),
      tokens: common.tokens,
      numThreads: common.threads,
      debug: false,
      modelType: common.modelType,
    ),
    SpeechModelFamily.offlineSenseVoice => sherpa.OfflineModelConfig(
      senseVoice: sherpa.OfflineSenseVoiceModelConfig(
        model: paths[SpeechAssetRole.model] ?? '',
        language: '',
      ),
      tokens: common.tokens,
      numThreads: common.threads,
      debug: false,
      modelType: modelType.isEmpty ? 'sense_voice' : common.modelType,
    ),
    SpeechModelFamily.offlineCtc => _offlineCtcConfig(
      paths[SpeechAssetRole.model] ?? '',
      common.tokens,
      common.modelType,
      common.threads,
    ),
    _ => throw StateError('family ${family.name} is not an offline model'),
  };
}

sherpa.OfflineModelConfig _offlineCtcConfig(
  String model,
  String tokens,
  String modelType,
  int numThreads,
) {
  final type = modelType.toLowerCase();
  // Заполняем ровно одну ветку: несколько непустых model-конфигов в одном
  // OfflineModelConfig выбираются не по `modelType`, а по порядку проверки.
  final nemo = type.contains('nemo');
  final wenet = type.contains('wenet');
  final fire = type.contains('fire');
  final omnilingual = type.contains('omnilingual');
  final medasr = type.contains('medasr');
  final zipformer = !nemo && !wenet && !fire && !omnilingual && !medasr;
  return sherpa.OfflineModelConfig(
    nemoCtc: nemo
        ? sherpa.OfflineNemoEncDecCtcModelConfig(model: model)
        : const sherpa.OfflineNemoEncDecCtcModelConfig(),
    zipformerCtc: zipformer
        ? sherpa.OfflineZipformerCtcModelConfig(model: model)
        : const sherpa.OfflineZipformerCtcModelConfig(),
    wenetCtc: wenet
        ? sherpa.OfflineWenetCtcModelConfig(model: model)
        : const sherpa.OfflineWenetCtcModelConfig(),
    fireRedAsrCtc: fire
        ? sherpa.OfflineFireRedAsrCtcModelConfig(model: model)
        : const sherpa.OfflineFireRedAsrCtcModelConfig(),
    omnilingual: omnilingual
        ? sherpa.OfflineOmnilingualAsrCtcModelConfig(model: model)
        : const sherpa.OfflineOmnilingualAsrCtcModelConfig(),
    medasr: medasr
        ? sherpa.OfflineMedAsrCtcModelConfig(model: model)
        : const sherpa.OfflineMedAsrCtcModelConfig(),
    tokens: tokens,
    numThreads: numThreads,
    debug: false,
    modelType: modelType,
  );
}

String _validate(
  Map<SpeechAssetRole, String> paths,
  String modelType,
  SpeechModelFamily family,
) {
  final samples = _validationSamples();
  if (family.isStreaming) {
    final recognizer = sherpa.OnlineRecognizer(
      sherpa.OnlineRecognizerConfig(
        model: _onlineModelConfig(family, paths, modelType),
      ),
    );
    sherpa.OnlineStream? stream;
    try {
      stream = recognizer.createStream();
      const chunk = 3200;
      for (var offset = 0; offset < samples.length; offset += chunk) {
        final end = (offset + chunk).clamp(0, samples.length);
        stream.acceptWaveform(
          samples: Float32List.sublistView(samples, offset, end),
          sampleRate: 16000,
        );
        while (recognizer.isReady(stream)) {
          recognizer.decode(stream);
        }
      }
      stream.inputFinished();
      while (recognizer.isReady(stream)) {
        recognizer.decode(stream);
      }
    } finally {
      stream?.free();
      recognizer.free();
    }
    return 'streaming decoder ran on synthetic audio';
  }
  final recognizer = sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(
      feat: const sherpa.FeatureConfig(sampleRate: 16000, featureDim: 80),
      model: _offlineModelConfig(family, paths, modelType),
    ),
  );
  try {
    _decodeOffline(recognizer, samples, 16000);
  } finally {
    recognizer.free();
  }
  return 'offline decoder ran on synthetic audio';
}

/// Детерминированный тихий сигнал: проверяет граф, но не требует речи.
Float32List _validationSamples() {
  final samples = Float32List(16000);
  for (var i = 0; i < samples.length; i++) {
    samples[i] = ((i * 37 % 101) - 50) / 50 * 0.001;
  }
  return samples;
}

final class _OnlineSession {
  _OnlineSession({
    required this.lease,
    required this.stream,
    required this.sampleRate,
  });

  final SpeechRecognizerLease<sherpa.OnlineRecognizer> lease;
  sherpa.OnlineRecognizer get recognizer => lease.recognizer;
  final sherpa.OnlineStream stream;
  final int sampleRate;
  String _committed = '';
  String _last = '';

  /// Принимает кусок звука и возвращает изменения гипотезы.
  ///
  /// `text` — накопленный текст потока, `segment` — только что завершённый
  /// endpoint-ом сегмент. Клиент показывает `text` и отправляет `segment` в
  /// редактор, поэтому накопленный и сегментный тексты разделены.
  ({String? text, String? segment}) accept(Uint8List pcm16) {
    stream.acceptWaveform(
      samples: _floatSamples(pcm16),
      sampleRate: sampleRate,
    );
    while (recognizer.isReady(stream)) {
      recognizer.decode(stream);
    }
    final current = recognizer.getResult(stream).text.trim();
    final text = _join([_committed, current]);
    String? segment;
    if (recognizer.isEndpoint(stream)) {
      if (current.isNotEmpty) segment = current;
      _committed = text;
      recognizer.reset(stream);
    }
    if (text == _last) return (text: null, segment: segment);
    _last = text;
    return (text: text, segment: segment);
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

  void free() {
    try {
      stream.free();
    } finally {
      lease.release();
    }
  }

  static String _join(List<String> parts) => parts
      .map((part) => part.trim())
      .where((part) => part.isNotEmpty)
      .join(' ');
}
