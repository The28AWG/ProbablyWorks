part of 'speech_model_store.dart';

/// Одна резервация ID от подготовки до закрытия последнего файла.
final class _DownloadRun {
  final abort = Completer<void>();
  final progress = <String, int>{};
  late Future<void> started;
  late Future<void> done;
  bool suspended = false;
  http.Client? client;
  StreamIterator<List<int>>? reader;

  bool get stopped => abort.isCompleted;

  void stop({required bool suspend}) {
    // Явная отмена приоритетнее одновременного завершения демона.
    suspended = stopped ? suspended && suspend : suspend;
    if (stopped) return;
    abort.complete();
    unawaited(reader?.cancel());
  }

  void check() {
    if (stopped) throw const _Stopped();
  }
}

final class _Stopped implements Exception {
  const _Stopped();
}

extension _Download on SpeechModelStore {
  Future<void> _transfer(_Record record, _DownloadRun run) async {
    Object? failure;
    try {
      run.check();
      final token = await _secrets?.read(huggingFaceTokenKey);
      for (final asset in record.manifest.downloadAssets) {
        run.check();
        await _fetch(record, asset, run, token);
      }
    } on Object catch (error, stack) {
      if (!run.stopped) {
        failure = error;
        AppLog.root.warning(
          'speech download failed: ${record.manifest.id}',
          error,
          stack,
        );
      }
    } finally {
      run.client?.close();
    }
    if (run.stopped && run.suspended) return;
    await _commit(
      failure == null
          ? record.at(_restingStatus(record))
          : record.at(SpeechModelStatus.error, error: '$failure'),
    );
  }

  Future<void> _fetch(
    _Record record,
    SpeechAsset asset,
    _DownloadRun run,
    String? token,
  ) async {
    final target = _assetFile(record, asset);
    final part = File('${target.path}.part');
    _requireWritableFile(target);
    _requireWritableFile(part);
    if (_length(target) == asset.sizeBytes) {
      if (await _matchesDigest(target, asset)) return;
      await target.delete();
    }
    var received = _length(part) ?? 0;
    if (received > asset.sizeBytes) {
      await part.delete();
      received = 0;
    }
    run.progress[asset.path] = received;
    while (received < asset.sizeBytes) {
      run.check();
      received = await _getRange(
        record.manifest,
        asset,
        run,
        token,
        part,
        received,
      );
    }
    run.check();
    if (!await _matchesDigest(part, asset)) {
      await part.delete();
      throw HttpException('SHA256 mismatch for ${asset.path}');
    }
    run.check();
    await part.rename(target.path);
  }

  Future<int> _getRange(
    SpeechModelManifest manifest,
    SpeechAsset asset,
    _DownloadRun run,
    String? token,
    File part,
    int start,
  ) async {
    final uri = Uri.https('huggingface.co', '').replace(
      pathSegments: [
        ...manifest.sourceRepo.split('/'),
        'resolve',
        manifest.revision,
        ...asset.path.split('/'),
      ],
    );
    final request = http.AbortableRequest(
      'GET',
      uri,
      abortTrigger: run.abort.future,
    );
    request.headers['Accept'] = 'application/octet-stream';
    if (token != null && token.isNotEmpty) {
      request.headers['Authorization'] = 'Bearer $token';
    }
    if (start > 0) request.headers['Range'] = 'bytes=$start-';
    final client = run.client ??= _clientFactory();
    final response = await Future.any([
      _send(client, request, run),
      _aborted(run),
    ]).timeout(const Duration(seconds: 30));
    final reader = StreamIterator<List<int>>(
      response.stream.timeout(const Duration(seconds: 30)),
    );
    run.reader = reader;
    try {
      run.check();
      final partial = response.statusCode == HttpStatus.partialContent;
      if (!partial && response.statusCode != HttpStatus.ok) {
        throw HttpException(
          'Cannot download ${asset.path}: HTTP ${response.statusCode}',
        );
      }
      final offset = partial ? start : 0;
      final end = partial
          ? _rangeEnd(response, start, asset.sizeBytes)
          : asset.sizeBytes;
      final length = response.contentLength;
      if (length != null && length != end - offset) {
        throw HttpException('Unexpected Content-Length for ${asset.path}');
      }
      final file = await part.open(
        mode: offset == 0 ? FileMode.write : FileMode.append,
      );
      var received = offset;
      run.progress[asset.path] = offset;
      try {
        while (await reader.moveNext()) {
          run.check();
          final chunk = reader.current;
          if (chunk.length > end - received) {
            // Лишний чанк может прийти уже после ровно sizeBytes. Не даём
            // повтору принять такой `.part` за полный файл без LFS-хеша.
            await file.truncate(offset);
            run.progress[asset.path] = offset;
            throw HttpException(
              'Response exceeds declared size of ${asset.path}',
            );
          }
          await file.writeFrom(chunk);
          received += chunk.length;
          run.progress[asset.path] = received;
        }
        run.check();
        if (received != end) {
          throw HttpException('Incomplete response for ${asset.path}');
        }
      } finally {
        await file.close();
      }
      return received;
    } finally {
      run.reader = null;
      await reader.cancel();
    }
  }
}

Future<http.StreamedResponse> _send(
  http.Client client,
  http.BaseRequest request,
  _DownloadRun run,
) async {
  final response = await client.send(request);
  if (run.stopped) {
    await response.stream.listen(null).cancel();
    throw const _Stopped();
  }
  return response;
}

Future<Never> _aborted(_DownloadRun run) async {
  await run.abort.future;
  throw const _Stopped();
}

Future<bool> _matchesDigest(File file, SpeechAsset asset) async {
  final expected = asset.sha256;
  if (expected == null) return true;
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString() == expected.toLowerCase();
}

/// 206 без верного Content-Range нельзя дописывать к уже скачанному префиксу:
/// у файлов Git без LFS нет контрольной суммы для последующей защиты.
int _rangeEnd(http.StreamedResponse response, int start, int size) {
  final range = RegExp(
    r'^bytes (\d+)-(\d+)/(\d+)$',
    caseSensitive: false,
  ).firstMatch(response.headers['content-range'] ?? '');
  if (range == null ||
      int.tryParse(range[1]!) != start ||
      int.tryParse(range[3]!) != size) {
    throw const HttpException('Invalid Content-Range');
  }
  final end = int.tryParse(range[2]!);
  if (end == null || end < start || end >= size) {
    throw const HttpException('Invalid Content-Range');
  }
  return end + 1;
}
