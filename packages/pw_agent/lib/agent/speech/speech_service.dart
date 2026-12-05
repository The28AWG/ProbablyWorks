/// Сервис локальной диктовки агента.
///
/// Соединяет три части: манифесты и файлы, worker sherpa-onnx и API, которым
/// пользуются встроенный агент, демон и удалённые клиенты. Звук приходит
/// кусками PCM16LE и не сохраняется на диск.
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:injectable/injectable.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/hugging_face_client.dart';
import 'package:pw_agent/agent/speech/speech_model_store.dart';
import 'package:pw_agent/agent/speech/speech_runtime.dart';
import 'package:pw_agent/agent/speech/speech_worker.dart';
import 'package:pw_agent/core/config/app_paths.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/security/secret_store.dart';

/// Управляет моделями и распознаванием на хосте агента.
@lazySingleton
class SpeechService {
  SpeechService(
    AppPaths paths,
    SettingsRepository settings,
    SecretStore secrets,
  ) : this.withRuntime(
        SpeechModelStore(paths.speech, settings, secrets: secrets),
        HuggingFaceClient(secrets),
        () => SpeechWorker.start(nativePath: _nativeLibraryDirectory()),
      );

  /// Собирает сервис с заменяемым рантаймом для проверки жизненного цикла
  /// без нативной библиотеки и многомегабайтных весов.
  SpeechService.withRuntime(this._store, this._huggingFace, this._loadRuntime);

  final SpeechModelStore _store;
  final HuggingFaceClient _huggingFace;

  final Future<SpeechRuntime> Function() _loadRuntime;
  final _operations = <String, Future<void>>{};
  final _fileUses = <String, Future<void>>{};
  final _generations = <String, int>{};
  final _validations = <String, int>{};
  final _writeErrors = <String, String>{};
  var _nextGeneration = 0;
  var _retryResume = false;
  var _closed = false;
  SpeechRuntime? _worker;
  Future<SpeechRuntime>? _starting;
  Future<void>? _stopping;
  String? _runtimeError;

  /// Возобновляет незавершённые загрузки при запуске, не загружая sherpa-onnx.
  Future<void> start() async {
    try {
      await _store.resumeDownloads();
      _retryResume = false;
    } on FileSystemException catch (error, stack) {
      // Недоступный диск моделей не должен блокировать запуск чатов и хостов.
      // Если диск снова станет доступен, каталог повторит запуск очереди.
      _retryResume = true;
      AppLog.root.warning('cannot resume speech downloads', error, stack);
    }
  }

  /// Каталог моделей и выбранная модель.
  Future<SpeechCatalog> catalog() async {
    if (_retryResume) await start();
    final catalog = await _store.catalog();
    return SpeechCatalog(
      supported: _runtimeError == null,
      selectedId: catalog.selectedId,
      models: [
        for (final model in catalog.models)
          if (_writeErrors[model.id] case final error? when model.validating)
            model.copyWith(
              status: SpeechModelStatus.error,
              validationError: error,
              validationLog: error,
            )
          else
            model,
      ],
      error: _runtimeError ?? catalog.error,
    );
  }

  /// Список файлов репозитория Hugging Face.
  Future<SpeechRepository> inspectRepository(String repo) =>
      _huggingFace.inspect(repo);

  /// Сохраняет манифест новой или изменяемой модели.
  Future<void> saveManifest(SpeechModelManifest manifest) =>
      _replaceFiles(manifest.id, () => _store.saveManifest(manifest));

  /// Начинает скачивание файлов.
  Future<void> startDownload(String id) =>
      _replaceFiles(id, () => _store.startDownload(id));

  /// Отменяет скачивание.
  Future<void> cancelDownload(String id) =>
      _queue(_fileUses, id, () => _store.cancelDownload(id));

  /// Удаляет модель.
  Future<void> remove(String id) => _replaceFiles(id, () => _store.remove(id));

  /// Старые пути нужны до создания потока (офлайн — до возврата decode).
  /// Запись статуса проверки файлов не меняет и этого ожидания не требует.
  Future<void> _replaceFiles(String id, Future<void> Function() replace) =>
      _queue(
        _fileUses,
        id,
        () => _withModel(id, () async {
          await replace();
          _retire(id);
        }),
      );

  /// Выбирает модель по умолчанию.
  Future<void> select(String id) => _withModel(id, () => _store.select(id));

  /// Сохраняет `validating` и запускает проверку на синтетическом сигнале.
  ///
  /// Проверка не зависит от языка и не требует непустого текста. Ошибка
  /// сохраняется в каталоге; повторный запрос присоединяется к той же проверке.
  Future<void> validate(String id) => _withModel(id, () async {
    if (_validations.containsKey(id)) return;
    final info = await _store.infoOf(id);
    if (info == null) {
      throw SpeechException('unknown_model', 'model $id is unknown');
    }
    if (info.installing || _store.isDownloading(id)) {
      throw SpeechException(
        'model_not_ready',
        'model $id is still downloading',
      );
    }
    if (!info.filesComplete || !info.manifest.isComplete) {
      throw SpeechException(
        'model_missing',
        'model $id does not have all required files',
      );
    }
    await _store.markValidating(id);
    _checkOpen();
    // Даже повторная проверка ready-модели читает веса заново: новый запрос
    // распознавания не должен получить экземпляр, созданный до проверки.
    _retire(id);
    final model = _snapshot(info.manifest);
    _validations[id] = model.generation;
    unawaited(_validateInBackground(model));
  });

  Future<void> _validateInBackground(SpeechRuntimeModel model) async {
    final id = model.manifest.id;
    String? errorMessage;
    String log;
    try {
      final worker = await _ensureWorker();
      if (_validations[id] != model.generation) return;
      log = await worker.validate(model);
    } on Object catch (error, stack) {
      if (_validations[id] != model.generation) return;
      AppLog.root.warning('speech model validation failed: $id', error, stack);
      log = errorMessage = '$error';
    }
    if (_closed) return;
    try {
      await _withModel(id, () async {
        if (_validations[id] != model.generation) return;
        try {
          final info = await _store.infoOf(id);
          if (_closed ||
              info == null ||
              !info.validating ||
              info.manifest != model.manifest) {
            return;
          }
          if (!info.filesComplete) errorMessage = 'model files are missing';
          await _store.markValidated(
            id,
            ok: errorMessage == null,
            error: errorMessage,
            log: log,
          );
        } finally {
          _validations.remove(id);
        }
      });
    } on Object catch (error, stack) {
      if (!_closed && _generations[id] == model.generation) {
        // Если диск недоступен, model.json остаётся в validating. Для живых
        // клиентов проверка всё равно завершена; после перезапуска хранилище
        // само вернёт незавершённую запись в состояние для повтора.
        _writeErrors[id] = '$error';
        AppLog.root.warning(
          'cannot record speech validation: $id',
          error,
          stack,
        );
      }
    }
  }

  void _retire(String id) {
    _validations.remove(id);
    _generations.remove(id);
    _writeErrors.remove(id);
    _worker?.retire(id);
  }

  SpeechRuntimeModel _snapshot(SpeechModelManifest manifest) =>
      SpeechRuntimeModel(
        manifest,
        _store.pathsOf(manifest.id),
        _generations[manifest.id] ??= ++_nextGeneration,
      );

  /// Расшифровывает готовый PCM16LE mono.
  Future<String> transcribe({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) => _useReadyModel(modelId, (worker, model) async {
    if (model.manifest.kind == SpeechModelKind.streaming) {
      final stream = await worker.openStream(model, sampleRate: sampleRate);
      try {
        stream.addPcm16(pcm16);
        return await stream.finish();
      } finally {
        await stream.cancel();
      }
    }
    return worker.transcribeOffline(
      model,
      pcm16: pcm16,
      sampleRate: sampleRate,
    );
  });

  /// Открывает потоковое распознавание.
  Future<SpeechStreamHandle> openStream(
    String modelId, {
    int sampleRate = 16000,
  }) => _useReadyModel(modelId, (worker, model) {
    if (model.manifest.kind != SpeechModelKind.streaming) {
      throw const SpeechException(
        'streaming_model_required',
        'the selected model does not support streaming recognition',
      );
    }
    return worker.openStream(model, sampleRate: sampleRate);
  });

  /// Освобождает worker, HF-клиент и сетевой клиент.
  Future<void> shutdown() => _stopping ??= _stop();

  Future<void> _stop() async {
    _closed = true;
    _validations.clear();
    try {
      // Worker может появиться уже после начала shutdown.
      await _starting;
    } on SpeechException {
      // Неудачный старт не оставляет нативных ресурсов.
    }
    try {
      await _worker?.close();
    } finally {
      await Future.wait([..._operations.values, ..._fileUses.values]);
      _worker = null;
      _huggingFace.close();
      await _store.close();
    }
  }

  Future<T> _useReadyModel<T>(
    String modelId,
    Future<T> Function(SpeechRuntime, SpeechRuntimeModel) use,
  ) => _queue(_fileUses, modelId, () async {
    final generation = _generations[modelId];
    final info = await _store.infoOf(modelId);
    if (info == null || !info.filesComplete) {
      throw SpeechException(
        'model_missing',
        'speech model $modelId is not installed',
      );
    }
    if (info.status != SpeechModelStatus.ready) {
      throw SpeechException(
        'model_not_ready',
        'speech model $modelId has not passed validation',
      );
    }
    final worker = await _ensureWorker();
    _checkOpen();
    if (_generations[modelId] != generation) {
      throw SpeechException(
        'model_not_ready',
        'speech model $modelId changed during startup',
      );
    }
    return use(worker, _snapshot(info.manifest));
  });

  /// Упорядочивает изменения одной записи. Сама проверка выполняется вне
  /// очереди: удалению и новой установке не нужно ждать старый декодер.
  Future<T> _withModel<T>(String id, Future<T> Function() action) =>
      _queue(_operations, id, action);

  Future<T> _queue<T>(
    Map<String, Future<void>> pending,
    String id,
    Future<T> Function() action,
  ) async {
    _checkOpen();
    final done = Completer<void>();
    final previous = pending[id];
    pending[id] = done.future;
    try {
      if (previous != null) await previous;
      _checkOpen();
      return await action();
    } finally {
      if (pending[id] == done.future) pending.remove(id);
      done.complete();
    }
  }

  void _checkOpen() {
    if (_closed) throw StateError('Speech service is closed');
  }

  Future<SpeechRuntime> _ensureWorker() async {
    _checkOpen();
    if (_runtimeError != null) {
      throw SpeechException('unsupported', _runtimeError!);
    }
    final existing = _worker;
    if (existing != null) return existing;
    return _starting ??= _startWorker();
  }

  Future<SpeechRuntime> _startWorker() async {
    try {
      final worker = await _loadRuntime();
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
  static String? _nativeLibraryDirectory() {
    final env = Platform.environment['PROBABLY_WORKS_SHERPA_PATH'];
    if (env != null && env.trim().isNotEmpty) return env.trim();
    final executable = File(Platform.resolvedExecutable).parent;
    final candidates = <Directory>[
      Directory(p.join(executable.path, 'lib')),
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

  static String _nativeLibraryName() {
    if (Platform.isWindows) return 'sherpa-onnx-c-api.dll';
    if (Platform.isMacOS) return 'libsherpa-onnx-c-api.dylib';
    return 'libsherpa-onnx-c-api.so';
  }

  static File _macLibrary(String directory) => File(
    p.join(
      directory,
      'sherpa_onnx_macos',
      'sherpa-onnx.xcframework',
      'macos-arm64_x86_64',
      'libsherpa-onnx-c-api.dylib',
    ),
  );
}
