/// Скачивание и хранение моделей диктовки на хосте агента.
///
/// Хранилище не загружает модель в память и не знает про sherpa-onnx: оно
/// отвечает только за файлы, прогресс и выбранную модель.
library;

import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Прогресс одной установки.
final class _Install {
  int receivedBytes = 0;
  bool cancelled = false;
}

/// Файлы моделей под каталогом `AppPaths.speech`.
final class SpeechModelStore {
  SpeechModelStore(
    this._root,
    this._settings, {
    List<SpeechModelDescriptor> models = speechModelCatalog,
    http.Client Function()? clientFactory,
  }) : _models = List.unmodifiable(models),
       _clientFactory = clientFactory ?? http.Client.new;

  final Directory _root;
  final SettingsRepository _settings;
  final List<SpeechModelDescriptor> _models;
  final http.Client Function() _clientFactory;

  final _installs = <String, _Install>{};
  final _installFutures = <String, Future<void>>{};
  final _errors = <String, String>{};
  http.Client? _client;
  DateTime? _lastProgressAt;

  /// Модели каталога.
  List<SpeechModelDescriptor> get models => _models;

  /// Снимок каталога для API и интерфейса.
  Future<SpeechCatalog> catalog() async {
    final models = <SpeechModelInfo>[];
    for (final descriptor in _models) {
      models.add(await _scan(descriptor));
    }
    final selected = _knownId(await _storedModelId());
    return SpeechCatalog(selectedId: selected, models: models);
  }

  Future<SpeechModelInfo> _scan(SpeechModelDescriptor descriptor) async {
    final install = _installs[descriptor.id];
    var received = 0;
    var installed = true;
    for (final asset in descriptor.files) {
      final length = await _lengthOf(File(_pathOf(descriptor.id, asset)));
      if (length != asset.sizeBytes) installed = false;
      received += (length ?? 0).clamp(0, asset.sizeBytes).toInt();
    }
    return descriptor.info(
      installed: installed,
      installing: install != null,
      receivedBytes: install?.receivedBytes ?? received,
      error: _errors[descriptor.id],
    );
  }

  /// Начинает скачивание. Возвращается сразу, прогресс виден в [catalog].
  Future<void> startInstall(String id) async {
    await _ensureRoot();
    final descriptor = descriptorOf(id);
    if (_installFutures.containsKey(descriptor.id)) return;
    final install = _Install();
    _installs[descriptor.id] = install;
    _errors.remove(descriptor.id);
    late final Future<void> tracked;
    tracked = _install(descriptor, install).whenComplete(() async {
      _installs.remove(descriptor.id);
      _installFutures.remove(descriptor.id);
    });
    _installFutures[descriptor.id] = tracked;
  }

  Future<void> _install(
    SpeechModelDescriptor descriptor,
    _Install install,
  ) async {
    final directory = Directory(directoryOf(descriptor.id));
    try {
      await directory.create(recursive: true);
      var completed = 0;
      for (final asset in descriptor.files) {
        if (install.cancelled) throw const _Cancelled();
        final target = File(_pathOf(descriptor.id, asset));
        final part = File('${target.path}.part');
        if (await _lengthOf(target) == asset.sizeBytes) {
          completed += asset.sizeBytes;
          install.receivedBytes = completed;
          _emitProgress();
          continue;
        }
        await _deleteIfExists(part);
        final base = completed;
        await _download(asset, part, install, (received) {
          install.receivedBytes = base + received;
          _emitProgress();
        });
        if (install.cancelled) throw const _Cancelled();
        if (await _lengthOf(part) != asset.sizeBytes) {
          throw HttpException('Unexpected size of ${asset.name}');
        }
        await _deleteIfExists(target);
        await part.rename(target.path);
        completed += asset.sizeBytes;
        install.receivedBytes = completed;
        _emitProgress();
      }
      await select(descriptor.id);
    } on _Cancelled {
      AppLog.root.info('speech model install cancelled: ${descriptor.id}');
      await _cleanupParts(descriptor);
    } on Object catch (error, stack) {
      AppLog.root.warning(
        'speech model install failed: ${descriptor.id}',
        error,
        stack,
      );
      _errors[descriptor.id] = '$error';
      await _cleanupParts(descriptor);
    }
  }

  Future<void> _download(
    SpeechAsset asset,
    File target,
    _Install install,
    void Function(int received) onProgress,
  ) async {
    final response = await _clientOrCreate()
        .send(http.Request('GET', Uri.parse(asset.url)))
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException(
        'Cannot download ${asset.name}: ${response.statusCode}',
      );
    }
    final sink = target.openWrite();
    var received = 0;
    try {
      await for (final chunk in response.stream.timeout(
        const Duration(seconds: 30),
      )) {
        if (install.cancelled) throw const _Cancelled();
        sink.add(chunk);
        received += chunk.length;
        onProgress(received);
      }
    } finally {
      await sink.close();
    }
  }

  /// Отменяет установку и ждёт очистки частичных файлов.
  Future<void> cancelInstall(String id) async {
    final install = _installs[id];
    if (install == null) return;
    install.cancelled = true;
    await _installFutures[id];
  }

  /// Удаляет файлы модели.
  Future<void> remove(String id) async {
    if (_installs.containsKey(id)) return;
    final directory = Directory(directoryOf(id));
    try {
      if (directory.existsSync()) await directory.delete(recursive: true);
    } on FileSystemException {
      // Каталог мог остаться занятым: повторная очистка доступна из настроек.
    }
    _errors.remove(id);
  }

  /// Запоминает выбранную модель.
  Future<void> select(String id) async {
    final descriptor = descriptorOf(id);
    await _settings.write(SettingsRepository.keySpeechModel, descriptor.id);
  }

  /// Описание модели; неизвестный id заменяется моделью по умолчанию.
  SpeechModelDescriptor descriptorOf(String id) {
    for (final descriptor in _models) {
      if (descriptor.id == id) return descriptor;
    }
    return _models.first;
  }

  /// Каталог файлов модели.
  String directoryOf(String id) => p.join(_root.path, descriptorOf(id).id);

  /// Пути файлов по ролям для конфигурации sherpa-onnx.
  Map<SpeechAssetRole, String> pathsOf(String id) => {
    for (final asset in descriptorOf(id).files) asset.role: _pathOf(id, asset),
  };

  /// Скачана ли модель полностью.
  Future<bool> isInstalled(String id) async {
    final descriptor = descriptorOf(id);
    for (final asset in descriptor.files) {
      if (await _lengthOf(File(_pathOf(id, asset))) != asset.sizeBytes) {
        return false;
      }
    }
    return true;
  }

  Future<void> close() {
    for (final install in _installs.values) {
      install.cancelled = true;
    }
    _client?.close();
    return Future<void>.value();
  }

  String _pathOf(String id, SpeechAsset asset) =>
      p.join(directoryOf(id), asset.name);

  Future<int?> _lengthOf(File file) async {
    try {
      return await file.length();
    } on FileSystemException {
      return null;
    }
  }

  Future<void> _ensureRoot() => _root.create(recursive: true);

  Future<String?> _storedModelId() async {
    try {
      return await _settings.read(SettingsRepository.keySpeechModel);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot read speech model setting', error, stack);
      return null;
    }
  }

  String _knownId(String? id) {
    for (final descriptor in _models) {
      if (descriptor.id == id) return descriptor.id;
    }
    return _models.isEmpty ? '' : _models.first.id;
  }

  Future<void> _cleanupParts(SpeechModelDescriptor descriptor) async {
    for (final asset in descriptor.files) {
      await _deleteIfExists(File('${_pathOf(descriptor.id, asset)}.part'));
    }
  }

  Future<void> _deleteIfExists(File file) async {
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException {
      // Ошибка очистки не должна скрывать исходную причину.
    }
  }

  http.Client _clientOrCreate() => _client ??= _clientFactory();

  void _emitProgress() {
    // Прогресс читается опросом каталога, отдельный поток пока не нужен.
    final now = DateTime.now();
    final last = _lastProgressAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 100)) {
      return;
    }
    _lastProgressAt = now;
  }
}

/// Внутренняя отмена скачивания.
final class _Cancelled implements Exception {
  const _Cancelled();
}
