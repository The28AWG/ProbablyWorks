/// Файлы и манифесты моделей диктовки. model.json — точка фиксации: каталог
/// видит новый состав или статус только после атомарной замены этого файла.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/security/secret_store.dart';

part 'speech_store_download.dart';
part 'speech_store_manifest.dart';

/// Сохранённое состояние. Размеры берутся с диска либо из текущей передачи.
final class _Record {
  const _Record(
    this.manifest, {
    this.status = SpeechModelStatus.missing,
    this.versioned = const {},
    this.error,
    this.validationError,
    this.validationLog,
  });

  final SpeechModelManifest manifest;
  final SpeechModelStatus status;
  final Set<String> versioned;
  final String? error;
  final String? validationError;
  final String? validationLog;

  _Record at(
    SpeechModelStatus status, {
    String? error,
    String? validationError,
    String? validationLog,
  }) => _Record(
    manifest,
    status: status,
    versioned: versioned,
    error: error,
    validationError: validationError,
    validationLog: validationLog,
  );
}

/// Хранилище моделей под каталогом `AppPaths.speech`.
final class SpeechModelStore {
  SpeechModelStore(
    this._root,
    this._settings, {
    List<SpeechModelManifest> builtIns = speechModelCatalog,
    this._secrets,
    http.Client Function()? clientFactory,
  }) : _builtIns = {for (final m in builtIns) m.id: _validated(m)},
       _clientFactory = clientFactory ?? http.Client.new;

  final Directory _root;
  final SettingsRepository _settings;
  final Map<String, SpeechModelManifest> _builtIns;
  final SecretStore? _secrets;
  final http.Client Function() _clientFactory;
  final _records = <String, _Record>{};
  final _pending = <String, Future<void>>{};
  final _requested = <String, _DownloadRun>{};
  final _active = <String, _DownloadRun>{};
  Future<void>? _loading;
  Future<void>? _closing;
  var _loaded = false;

  /// Снимок каталога для API и интерфейса.
  Future<SpeechCatalog> catalog() async {
    await ensureLoaded();
    final models = [for (final record in _records.values) _scan(record)];
    final stored = await _settings.read(SettingsRepository.keySpeechModel);
    final ready = [
      for (final model in models)
        if (model.installed) model.id,
    ];
    return SpeechCatalog(
      selectedId: ready.contains(stored) ? stored : ready.firstOrNull,
      models: models,
    );
  }

  /// Загружает каталог один раз; ошибка чтения корня допускает повтор.
  Future<void> ensureLoaded() {
    if (_loaded) return Future.value();
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  /// Восстанавливает загрузки на старте сервиса без открытия каталога.
  /// Ожидает только подготовки, а не скачивания; повторный вызов безопасен.
  Future<void> resumeDownloads() async {
    await ensureLoaded();
    if (_closing != null) return;
    await Future.wait([
      for (final record in _records.values.toList())
        if (record.status == SpeechModelStatus.downloading &&
            !_requested.containsKey(record.manifest.id) &&
            !_pending.containsKey(record.manifest.id.toLowerCase()))
          startDownload(record.manifest.id),
    ]);
  }

  /// Проверяет весь манифест до отмены работающей установки. Ошибка записи
  /// не публикует новый состав и не оставляет его поверх старых весов.
  Future<void> saveManifest(SpeechModelManifest manifest) async {
    final next = _validated(manifest);
    final id = next.id;
    _requested.remove(id);
    await _queue(id, () async {
      _checkSpelling(id);
      final newDirectory = !_directory(id).existsSync();
      await _stop(id, suspend: true);
      final old = _records[id];
      final staged = _Record(
        next,
        versioned: {
          for (final asset in next.downloadAssets)
            if (old == null
                ? !newDirectory
                : old.versioned.contains(asset.path) ||
                      !_sameFile(old.manifest, next, asset))
              asset.path,
        },
      );
      try {
        await _commit(staged.at(_restingStatus(staged)));
      } on Object {
        _resumePrevious(old);
        rethrow;
      }
      if (old != null) await _discardObsolete(old, staged);
    });
  }

  /// Резервирует ID синхронно: даже два запроса при холодном старте ждут
  /// одну и ту же подготовку и получают одну и ту же ошибку, если она упала.
  Future<void> startDownload(String id) async {
    _checkId(id);
    if (_closing != null) throw StateError('speech model store is closed');
    final requested = _requested[id];
    if (requested != null) return requested.started;
    final run = _DownloadRun();
    _requested[id] = run;
    run.started = _queue(id, () async {
      // Неудачная операция замены могла сохранить предыдущую передачу.
      if (_active[id] case final active?) {
        if (identical(_requested[id], run)) _requested[id] = active;
        return;
      }
      final old = _known(id);
      final staged = old.at(SpeechModelStatus.downloading);
      await _commit(staged);
      _launch(staged, run);
    });
    try {
      await run.started;
    } on Object {
      _release(id, run);
      rethrow;
    }
  }

  /// Пользовательская отмена оставляет `.part` для ручного повтора, но больше
  /// не запускается автоматически при следующем старте демона.
  Future<void> cancelDownload(String id) async {
    _checkId(id);
    _requested.remove(id);
    await _queue(id, () async {
      await _stop(id, suspend: false);
      if (_records[id] case final record?
          when record.status == SpeechModelStatus.downloading) {
        await _commit(record.at(_restingStatus(record)));
      }
    });
  }

  /// Удаляет модель. Переименование сначала скрывает каталог целиком; сбой
  /// последующей очистки не восстанавливает наполовину удалённую модель и не
  /// превращает успешное удаление в ошибку.
  Future<void> remove(String id) async {
    _checkId(id);
    _requested.remove(id);
    await _queue(id, () async {
      _checkSpelling(id);
      final directory = _directory(id);
      await _stop(id, suspend: true);
      final old = _records[id];
      final trash = Directory(p.join(_root.path, '.removed-$id'));
      var moved = false;
      try {
        if (trash.existsSync()) await trash.delete(recursive: true);
        if (directory.existsSync()) {
          await directory.rename(trash.path);
          moved = true;
        }
      } on Object {
        _resumePrevious(old);
        rethrow;
      }
      final preset = _builtIns[id];
      if (preset == null) {
        _records.remove(id);
      } else {
        _records[id] = _Record(preset);
      }
      // Переименование уже скрыло модель из каталога: сбой очистки настроек
      // или корзины не должен выдавать успешное удаление за ошибку.
      try {
        if (await _settings.read(SettingsRepository.keySpeechModel) == id) {
          await _settings.write(SettingsRepository.keySpeechModel, null);
        }
      } on Object catch (error, stack) {
        AppLog.root.warning(
          'cannot clear selected speech model after removal',
          error,
          stack,
        );
      }
      if (moved) {
        try {
          await trash.delete(recursive: true);
        } on Object catch (error, stack) {
          AppLog.root.warning(
            'cannot clean removed speech model directory',
            error,
            stack,
          );
        }
      }
    });
  }

  /// Запоминает только проверенную и по-прежнему полную модель.
  Future<void> select(String id) => _queue(id, () async {
    final record = _records[id];
    if (record == null || !_scan(record).installed) {
      throw SpeechException('model_not_ready', 'model $id is not ready');
    }
    await _settings.write(SettingsRepository.keySpeechModel, id);
  });

  /// Возвращает манифест, либо null для неизвестной модели.
  Future<SpeechModelManifest?> manifestOf(String id) async {
    await ensureLoaded();
    return _records[id]?.manifest;
  }

  /// Снимок состояния одной модели, не сканирующий остальные модели.
  Future<SpeechModelInfo?> infoOf(String id) async {
    await ensureLoaded();
    final record = _records[id];
    return record == null ? null : _scan(record);
  }

  /// Готова ли модель к использованию.
  Future<bool> isReady(String id) async =>
      (await infoOf(id))?.status == SpeechModelStatus.ready;

  /// Возвращает локальный файл выбранной роли.
  File assetFile(String id, SpeechAssetRole role) {
    final record = _known(id);
    final asset = record.manifest.assetFor(role);
    if (asset == null) {
      throw SpeechException('missing_asset', 'model $id has no ${role.name}');
    }
    return _assetFile(record, asset);
  }

  /// Пути всех назначенных ролей для worker-а.
  Map<SpeechAssetRole, String> pathsOf(String id) {
    final record = _known(id);
    return {
      for (final asset in record.manifest.downloadAssets)
        asset.role: _assetFile(record, asset).path,
    };
  }

  /// Каталог модели; отклоняет ID, который не образует безопасный компонент.
  String directoryOf(String id) {
    _checkId(id);
    return p.join(_root.path, id);
  }

  /// Учитывает и загрузку, ещё не вышедшую из очереди подготовки.
  bool isDownloading(String id) =>
      _requested.containsKey(id) || _active.containsKey(id);

  /// Фиксирует начало проверки до запуска worker-а.
  Future<void> markValidating(String id) => _queue(id, () async {
    final record = _known(id);
    if (!_scan(record).filesComplete || _active.containsKey(id)) {
      throw SpeechException('model_missing', 'model $id is not downloaded');
    }
    await _commit(record.at(SpeechModelStatus.validating));
  });

  /// Сохраняет результат проверки; при успехе выбирает первую готовую модель.
  Future<void> markValidated(
    String id, {
    required bool ok,
    String? error,
    String? log,
  }) => _queue(id, () async {
    final record = _known(id);
    if (ok && !_scan(record).filesComplete) {
      throw SpeechException('model_missing', 'model $id is not downloaded');
    }
    await _commit(
      record.at(
        ok ? SpeechModelStatus.ready : SpeechModelStatus.error,
        validationError: ok ? null : error ?? 'validation failed',
        validationLog: log,
      ),
    );
    if (ok) {
      final selected = await _settings.read(SettingsRepository.keySpeechModel);
      final previous = _records[selected];
      if (previous == null || !_scan(previous).installed) {
        await _settings.write(SettingsRepository.keySpeechModel, id);
      }
    }
  });

  /// Прерывает HTTP, дожидается закрытия файлов и завершения всех записей.
  /// В отличие от явной отмены, намерение `downloading` остаётся на диске.
  Future<void> close() => _closing ??= _drain();

  Future<void> _drain() async {
    for (final run in _active.values) {
      run.stop(suspend: true);
    }
    try {
      await Future.wait([
        ?_loading,
        ..._pending.values,
        for (final run in _active.values) _settle(run),
      ]);
    } finally {
      // Начатая до close подготовка могла запустить передачу уже после снимка.
      await Future.wait([for (final run in _active.values) _settle(run)]);
    }
  }

  /// Ошибка терминальной записи уже видна в каталоге; `close` не должен
  /// падать и оставлять после себя незакрытые ресурсы.
  Future<void> _settle(_DownloadRun run) async {
    try {
      await run.done;
    } on Object {
      // Уже залогировано в `_launch` и сохранено как статус error.
    }
  }

  /// Подготовки, замены и удаления одного ID упорядочены, но сетевой цикл
  /// находится вне очереди, иначе отмена ждала бы всей загрузки.
  Future<void> _queue(String id, Future<void> Function() action) async {
    _checkId(id);
    if (_closing != null) throw StateError('speech model store is closed');
    final key = id.toLowerCase();
    final previous = _pending[key] ?? Future<void>.value();
    final done = Completer<void>();
    _pending[key] = done.future;
    try {
      await previous;
      await ensureLoaded();
      await action();
    } finally {
      if (identical(_pending[key], done.future)) _pending.remove(key);
      done.complete();
    }
  }

  Future<void> _stop(String id, {required bool suspend}) async {
    final active = _active[id];
    if (active == null) return;
    active.stop(suspend: suspend);
    await active.done;
  }

  void _resumePrevious(_Record? old) {
    if (old == null ||
        old.status != SpeechModelStatus.downloading ||
        _closing != null ||
        _requested.containsKey(old.manifest.id)) {
      return;
    }
    final run = _DownloadRun()..started = Future.value();
    _requested[old.manifest.id] = run;
    _launch(old, run);
  }

  void _launch(_Record record, _DownloadRun run) {
    final id = record.manifest.id;
    _active[id] = run;
    if (_closing != null) run.stop(suspend: true);
    run.done = _transfer(record, run).whenComplete(() => _release(id, run));
    // У фоновой загрузки нет ожидающего клиента. Сбой фиксации остаётся
    // виден в каталоге, а cancel/close, если ждут её сейчас, получат ошибку.
    unawaited(
      run.done.catchError((Object error, StackTrace stack) {
        _records[id] = record.at(SpeechModelStatus.error, error: '$error');
        AppLog.root.warning(
          'cannot finish speech model download $id',
          error,
          stack,
        );
      }),
    );
  }

  void _release(String id, _DownloadRun run) {
    if (identical(_requested[id], run)) _requested.remove(id);
    if (identical(_active[id], run)) _active.remove(id);
  }

  Future<void> _load() async {
    await _root.create(recursive: true);
    final byId = {
      for (final preset in _builtIns.values) preset.id: _Record(preset),
    };
    await for (final entry in _root.list(followLinks: false)) {
      final name = p.basename(entry.path);
      if (name.startsWith('.removed-')) {
        // Каталог уже не принадлежит модели: сбой очистки после
        // переименования не должен оставлять его навсегда.
        try {
          if (entry is Directory) {
            await entry.delete(recursive: true);
          } else {
            await entry.delete();
          }
        } on FileSystemException catch (error, stack) {
          AppLog.root.warning(
            'cannot clean removed speech model',
            error,
            stack,
          );
        }
        continue;
      }
      if (entry is! Directory || name.startsWith('.')) continue;
      final id = name;
      try {
        _checkId(id);
        if (byId.keys.any(
          (key) => key != id && key.toLowerCase() == id.toLowerCase(),
        )) {
          throw SpeechException(
            'invalid_model_id',
            'conflicting model id: $id',
          );
        }
        final file = File(p.join(entry.path, 'model.json'));
        if (_type(file.path) == FileSystemEntityType.notFound) {
          if (byId[id] case final record?) {
            await _migrateLegacy(record);
            // Установка предыдущей версии не знала model.json и проверки:
            // файлы уже использовались, поэтому пресет остаётся рабочим без
            // повторной загрузки. Неполный набор так и остаётся missing.
            if (_scan(record).filesComplete) {
              byId[id] = record.at(SpeechModelStatus.ready);
            }
          }
          continue;
        }
        if (_type(file.path) != FileSystemEntityType.file) {
          _invalid('invalid model.json');
        }
        final record = _decodeRecord(await file.readAsString(), id);
        if (_builtIns.containsKey(id)) await _migrateLegacy(record);
        byId[id] = record.status == SpeechModelStatus.validating
            ? record.at(_restingStatus(record))
            : record;
      } on Object catch (error, stack) {
        // Не признаём старые файлы подходящими к пресету, если происхождение
        // существующей установки из испорченного model.json неизвестно.
        if (_builtIns[id] case final preset?) {
          byId[id] = _Record(
            preset,
            versioned: {for (final a in preset.downloadAssets) a.path},
          );
        }
        AppLog.root.warning('cannot load speech model $id', error, stack);
      }
    }
    _records.addAll(byId);
    _loaded = true;
  }

  Future<void> _migrateLegacy(_Record record) async {
    for (final asset in record.manifest.downloadAssets) {
      final legacy = legacySpeechAssetName(record.manifest, asset);
      if (legacy == null ||
          record.versioned.contains(asset.path) ||
          record.manifest.assets.any(
            (a) => _localName(a.path).toLowerCase() == legacy,
          )) {
        continue;
      }
      final target = _assetFile(record, asset);
      final old = File(p.join(target.parent.path, legacy));
      for (final suffix in ['', '.part']) {
        final from = File('${old.path}$suffix');
        final to = File('${target.path}$suffix');
        final size = _length(from);
        if (size == null ||
            size <= 0 ||
            (suffix.isEmpty
                ? size != asset.sizeBytes
                : size > asset.sizeBytes)) {
          continue;
        }
        if (_type(to.path) == FileSystemEntityType.notFound) {
          await from.rename(to.path);
        }
      }
    }
  }

  _Record _known(String id) =>
      _records[id] ??
      (throw SpeechException('unknown_model', 'model $id is unknown'));

  void _checkSpelling(String id) {
    bool conflicts(String key) =>
        key != id && key.toLowerCase() == id.toLowerCase();
    if (_records.keys.any(conflicts) ||
        (_root.existsSync() &&
            _root
                .listSync(followLinks: false)
                .any((entry) => conflicts(p.basename(entry.path))))) {
      throw SpeechException('invalid_model_id', 'conflicting model id: $id');
    }
  }

  Directory _directory(String id) {
    final directory = Directory(directoryOf(id));
    final type = _type(directory.path);
    if (type != FileSystemEntityType.directory &&
        type != FileSystemEntityType.notFound) {
      throw FileSystemException('not a model directory', directory.path);
    }
    return directory;
  }

  File _assetFile(_Record record, SpeechAsset asset) => File(
    p.join(
      directoryOf(record.manifest.id),
      record.versioned.contains(asset.path)
          ? _versionedName(record.manifest, asset)
          : _localName(asset.path),
    ),
  );

  SpeechModelStatus _restingStatus(_Record record) =>
      _scan(record).filesComplete
      ? SpeechModelStatus.downloaded
      : SpeechModelStatus.missing;

  SpeechModelInfo _scan(_Record record) {
    final run = _active[record.manifest.id];
    final hasDirectory =
        _type(directoryOf(record.manifest.id)) ==
        FileSystemEntityType.directory;
    var received = 0;
    var complete = true;
    for (final asset in record.manifest.downloadAssets) {
      final target = _assetFile(record, asset);
      final present = hasDirectory && _length(target) == asset.sizeBytes;
      if (!present) complete = false;
      received +=
          run?.progress[asset.path] ??
          (present
              ? asset.sizeBytes
              : hasDirectory
              ? _partSize(target, asset)
              : 0);
    }
    final status = switch (record.status) {
      SpeechModelStatus.missing when complete => SpeechModelStatus.downloaded,
      SpeechModelStatus.ready ||
      SpeechModelStatus.downloaded when !complete => SpeechModelStatus.missing,
      _ => record.status,
    };
    return SpeechModelInfo(
      manifest: record.manifest,
      status: status,
      receivedBytes: received,
      filesComplete: complete,
      error: record.error,
      validationError: record.validationError,
      validationLog: record.validationLog,
    );
  }

  Future<void> _commit(_Record record) async {
    final directory = _directory(record.manifest.id);
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, 'model.json'));
    final temp = File('${file.path}.tmp');
    _requireWritableFile(temp);
    await temp.writeAsString(
      jsonEncode({
        'manifest': record.manifest.toJson(),
        'status': record.status.name,
        'versionedAssets': record.versioned.toList(),
        'error': record.error,
        'validationError': record.validationError,
        'validationLog': record.validationLog,
      }),
      flush: true,
    );
    await temp.rename(file.path);
    _records[record.manifest.id] = record;
  }

  Future<void> _discardObsolete(_Record old, _Record next) async {
    final keep = {
      for (final a in next.manifest.downloadAssets) _assetFile(next, a).path,
    };
    for (final asset in old.manifest.downloadAssets) {
      final previous = _assetFile(old, asset);
      if (keep.contains(previous.path)) continue;
      for (final path in [previous.path, '${previous.path}.part']) {
        try {
          if (_type(path) == FileSystemEntityType.file) {
            await File(path).delete();
          }
        } on FileSystemException catch (error, stack) {
          // Манифест уже зафиксирован; старый файл больше не используется.
          AppLog.root.warning(
            'cannot remove obsolete speech asset',
            error,
            stack,
          );
        }
      }
    }
  }
}

FileSystemEntityType _type(String path) =>
    FileSystemEntity.typeSync(path, followLinks: false);

int? _length(File file) =>
    _type(file.path) == FileSystemEntityType.file ? file.lengthSync() : null;

int _partSize(File target, SpeechAsset asset) {
  final length = _length(File('${target.path}.part')) ?? 0;
  return length <= asset.sizeBytes ? length : 0;
}

void _requireWritableFile(File file) {
  final type = _type(file.path);
  if (type != FileSystemEntityType.file &&
      type != FileSystemEntityType.notFound) {
    throw FileSystemException('not a regular model file', file.path);
  }
}
