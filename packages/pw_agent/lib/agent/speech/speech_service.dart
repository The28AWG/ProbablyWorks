/// Сервис локальной диктовки агента.
///
/// Соединяет три части: файлы моделей, worker sherpa-onnx и API, которым
/// пользуются встроенный агент, демон и удалённые клиенты. Звук приходит
/// кусками PCM16LE и не сохраняется на диск.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:injectable/injectable.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/agent/speech/speech_model_store.dart';
import 'package:pw_agent/agent/speech/speech_worker.dart';
import 'package:pw_agent/core/config/app_paths.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Управляет моделями и распознаванием на хосте агента.
@lazySingleton
class SpeechService {
  SpeechService(AppPaths paths, SettingsRepository settings)
    : _store = SpeechModelStore(paths.speech, settings);

  final SpeechModelStore _store;

  SpeechWorker? _worker;
  Future<SpeechWorker>? _starting;
  String? _runtimeError;

  /// Каталог моделей и выбранная модель.
  Future<SpeechCatalog> catalog() async {
    final catalog = await _store.catalog();
    return SpeechCatalog(
      supported: _runtimeError == null,
      selectedId: catalog.selectedId,
      models: catalog.models,
      error: _runtimeError ?? catalog.error,
    );
  }

  /// Начинает скачивание модели. Завершение видно по [catalog].
  Future<void> startInstall(String id) => _store.startInstall(id);

  /// Отменяет установку.
  Future<void> cancelInstall(String id) => _store.cancelInstall(id);

  /// Удаляет файлы модели.
  Future<void> remove(String id) => _store.remove(id);

  /// Выбирает модель по умолчанию.
  Future<void> select(String id) => _store.select(id);

  /// Расшифровывает готовый PCM16LE mono.
  Future<String> transcribe({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async {
    final descriptor = await _installedDescriptor(modelId);
    final worker = await _ensureWorker();
    if (descriptor.kind == SpeechModelKind.streaming) {
      final stream = await worker.openStream(
        model: descriptor,
        paths: _store.pathsOf(descriptor.id),
        sampleRate: sampleRate,
      );
      try {
        stream.addPcm16(pcm16);
        return await stream.finish();
      } finally {
        await stream.cancel();
      }
    }
    return worker.transcribeOffline(
      model: descriptor,
      paths: _store.pathsOf(descriptor.id),
      pcm16: pcm16,
      sampleRate: sampleRate,
    );
  }

  /// Открывает потоковое распознавание.
  Future<WorkerSpeechStream> openStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    final descriptor = await _installedDescriptor(modelId);
    if (descriptor.kind != SpeechModelKind.streaming) {
      throw const SpeechException(
        'streaming_model_required',
        'the selected model does not support streaming recognition',
      );
    }
    final worker = await _ensureWorker();
    return worker.openStream(
      model: descriptor,
      paths: _store.pathsOf(descriptor.id),
      sampleRate: sampleRate,
    );
  }

  /// Освобождает worker и сетевой клиент.
  Future<void> shutdown() async {
    await _worker?.close();
    _worker = null;
    _starting = null;
    await _store.close();
  }

  Future<SpeechModelDescriptor> _installedDescriptor(String modelId) async {
    final descriptor = _store.descriptorOf(modelId);
    if (!await _store.isInstalled(descriptor.id)) {
      throw SpeechException(
        'model_missing',
        'speech model ${descriptor.id} is not installed',
      );
    }
    return descriptor;
  }

  Future<SpeechWorker> _ensureWorker() async {
    if (_runtimeError != null) {
      throw SpeechException('unsupported', _runtimeError!);
    }
    final existing = _worker;
    if (existing != null) return existing;
    return _starting ??= _startWorker();
  }

  Future<SpeechWorker> _startWorker() async {
    try {
      final worker = await SpeechWorker.start(
        nativePath: _nativeLibraryDirectory(),
      );
      return _worker = worker;
    } on Object catch (error, stack) {
      _runtimeError = 'sherpa-onnx is unavailable: $error';
      AppLog.root.warning('cannot start speech worker', error, stack);
      Error.throwWithStackTrace(
        SpeechException('unsupported', _runtimeError!),
        stack,
      );
    } finally {
      _starting = null;
    }
  }

  /// Каталог нативных библиотек sherpa-onnx рядом с исполняемым файлом.
  ///
  /// В headless-сборке демона библиотеки лежат в `daemon/lib`, во Flutter —
  /// в `bundle/lib`. В разработке `dart run` возвращает null, и пакет сам
  /// находит их в pub cache.
  String? _nativeLibraryDirectory() {
    final env = Platform.environment['PROBABLY_WORKS_SHERPA_PATH'];
    if (env != null && env.trim().isNotEmpty) return env.trim();
    final executable = File(Platform.resolvedExecutable).parent;
    final candidates = <Directory>[
      Directory(p.join(executable.path, 'lib')),
      // Headless-сборка демона: bin/pw_server и lib/ рядом.
      Directory(p.normalize(p.join(executable.path, '..', 'lib'))),
      executable,
    ];
    for (final directory in candidates) {
      if (File(p.join(directory.path, _nativeLibraryName())).existsSync()) {
        return directory.path;
      }
      if (Platform.isMacOS && _macLibrary(directory.path).existsSync()) {
        return directory.path;
      }
    }
    return null;
  }

  String _nativeLibraryName() {
    if (Platform.isWindows) return 'sherpa-onnx-c-api.dll';
    if (Platform.isMacOS) return 'libsherpa-onnx-c-api.dylib';
    return 'libsherpa-onnx-c-api.so';
  }

  /// Путь, который ожидает загрузчик sherpa-onnx на macOS.
  File _macLibrary(String directory) => File(
    p.join(
      directory,
      'sherpa_onnx_macos',
      'sherpa-onnx.xcframework',
      'macos-arm64_x86_64',
      'libsherpa-onnx-c-api.dylib',
    ),
  );
}
