import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/agent/speech/speech_model_store.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AppDatabase db;
  late SettingsRepository settings;
  late SpeechModelManifest manifest;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-speech-store-');
    db = openInMemoryDatabase();
    settings = SettingsRepository(db);
    await settings.preload();
    manifest = const SpeechModelManifest(
      id: 'test-model',
      title: 'Test streaming',
      family: SpeechModelFamily.onlineTransducer,
      modelType: 'zipformer2',
      languages: ['ru'],
      sourceRepo: 'owner/repo',
      revision: 'main',
      assets: [
        SpeechAsset(
          role: SpeechAssetRole.encoder,
          path: 'encoder.int8.onnx',
          sizeBytes: 4,
        ),
        SpeechAsset(
          role: SpeechAssetRole.decoder,
          path: 'decoder.onnx',
          sizeBytes: 3,
        ),
        SpeechAsset(
          role: SpeechAssetRole.joiner,
          path: 'joiner.int8.onnx',
          sizeBytes: 2,
        ),
        SpeechAsset(
          role: SpeechAssetRole.tokens,
          path: 'tokens.txt',
          sizeBytes: 2,
        ),
      ],
    );
  });

  tearDown(() async {
    await db.close();
    if (root.existsSync()) await root.delete(recursive: true);
  });

  SpeechModelStore createStore(
    Future<http.Response> Function(http.Request) handler,
  ) => SpeechModelStore(
    root,
    settings,
    builtIns: [manifest],
    secrets: MemorySecretStore(),
    clientFactory: () => MockClient(handler),
  );

  File disk(String name, {String id = 'test-model'}) =>
      File(p.join(root.path, id, name));

  http.Response ok(http.Request request, {int byte = 7}) {
    final size = manifest.assets
        .firstWhere((a) => a.path == request.url.pathSegments.last)
        .sizeBytes;
    return http.Response.bytes(List.filled(size, byte), 200);
  }

  Future<void> put(String name, List<int> bytes) async {
    final file = disk(name);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  test('downloads files, persists the manifest and restores state', () async {
    final store = createStore((request) async {
      final name = request.url.pathSegments.last;
      final size = manifest.assets
          .firstWhere((file) => file.path.split('/').last == name)
          .sizeBytes;
      return http.Response.bytes(List.filled(size, 7), 200);
    });

    await store.saveManifest(manifest);
    expect(
      (await store.infoOf('test-model'))?.status,
      isNot(SpeechModelStatus.ready),
    );
    await store.startDownload('test-model');
    await _waitFor(store, SpeechModelStatus.downloaded);

    final info = (await store.infoOf('test-model'))!;
    expect(info.filesComplete, isTrue);
    expect(info.status, SpeechModelStatus.downloaded);
    expect(
      File(p.join(root.path, 'test-model', 'decoder.onnx')).lengthSync(),
      3,
    );
    expect(
      File(p.join(root.path, 'test-model', 'model.json')).existsSync(),
      isTrue,
    );

    final restarted = createStore(
      (_) async => http.Response('unexpected request', 500),
    );
    await restarted.ensureLoaded();
    final restored = await restarted.infoOf('test-model');
    expect(restored?.status, SpeechModelStatus.downloaded);
    expect(restored?.filesComplete, isTrue);
  });

  test('keeps an error and can resume a partial download', () async {
    var failed = false;
    final store = createStore((request) async {
      if (!failed) {
        failed = true;
        return http.Response('down', 503);
      }
      final name = request.url.pathSegments.last;
      final size = manifest.assets
          .firstWhere((file) => file.path.split('/').last == name)
          .sizeBytes;
      return http.Response.bytes(List.filled(size, 1), 200);
    });

    await store.saveManifest(manifest);
    await store.startDownload('test-model');
    await _waitFor(store, SpeechModelStatus.error);
    expect((await store.infoOf('test-model'))?.error, contains('503'));

    await store.startDownload('test-model');
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect((await store.infoOf('test-model'))?.error, isNull);
  });

  test('selects only ready models and removes files', () async {
    final store = createStore(
      (request) async => http.Response.bytes(
        List.filled(
          manifest.assets
              .firstWhere(
                (file) =>
                    file.path.split('/').last == request.url.pathSegments.last,
              )
              .sizeBytes,
          1,
        ),
        200,
      ),
    );
    await store.saveManifest(manifest);
    await store.startDownload('test-model');
    await _waitFor(store, SpeechModelStatus.downloaded);
    await expectLater(
      store.select('test-model'),
      throwsA(isA<SpeechException>()),
    );

    await store.markValidated('test-model', ok: true, log: 'ok');
    expect((await store.infoOf('test-model'))?.status, SpeechModelStatus.ready);
    expect(
      await settings.read(SettingsRepository.keySpeechModel),
      'test-model',
    );

    await store.remove('test-model');
    expect(Directory(p.join(root.path, 'test-model')).existsSync(), isFalse);
    final info = await store.infoOf('test-model');
    expect(info?.status, SpeechModelStatus.missing);
  });

  test(
    'invalid replacements cannot mutate or cancel an active download',
    () async {
      final pending = Completer<http.Response>();
      final entered = Completer<void>();
      final store = createStore((request) async {
        if (!entered.isCompleted) {
          entered.complete();
          return pending.future;
        }
        return ok(request);
      });
      await store.startDownload(manifest.id);
      await entered.future;
      final before = await disk('model.json').readAsString();
      SpeechModelManifest withEncoder({
        String? path,
        int size = 4,
        String? sha,
      }) => manifest.copyWith(
        assets: [
          SpeechAsset(
            role: SpeechAssetRole.encoder,
            path: path ?? 'encoder',
            sizeBytes: size,
            sha256: sha,
          ),
          ...manifest.assets.skip(1),
        ],
      );
      for (final invalid in [
        withEncoder(size: 0),
        withEncoder(size: -1),
        withEncoder(sha: 'bad'),
        withEncoder(size: 0x7fffffffffffffff),
        for (final path in [
          '',
          '/absolute',
          '../file',
          r'nested\file',
          'dir//file',
          'dir/./file',
          'C:/file',
          'NUL.onnx',
          'model.json',
          'MODEL.JSON.TMP',
          '.asset-fake',
          'tokens.txt',
          'TOKENS.TXT.PART',
        ])
          withEncoder(path: path),
        manifest.copyWith(
          assets: [
            for (final a in manifest.assets)
              if (a.role != SpeechAssetRole.joiner) a,
          ],
        ),
        manifest.copyWith(
          assets: [
            ...manifest.assets,
            const SpeechAsset(
              role: SpeechAssetRole.encoder,
              path: 'other',
              sizeBytes: 1,
            ),
          ],
        ),
        manifest.copyWith(
          assets: [
            const SpeechAsset(
              role: SpeechAssetRole.encoder,
              path: 'd/f.onnx',
              sizeBytes: 4,
            ),
            const SpeechAsset(
              role: SpeechAssetRole.decoder,
              path: 'D__F.onnx',
              sizeBytes: 3,
            ),
            ...manifest.assets.skip(2),
          ],
        ),
        manifest.copyWith(sourceRepo: '../repo'),
        manifest.copyWith(sourceRepo: 'owner/repo/tree/main'),
        manifest.copyWith(revision: '../main'),
        manifest.copyWith(revision: ''),
        manifest.copyWith(title: '  '),
        manifest.copyWith(modelType: 'bad\u0000type'),
        manifest.copyWith(languages: [' ']),
      ]) {
        await expectLater(
          store.saveManifest(invalid),
          throwsA(_code('incomplete_manifest')),
        );
      }
      for (final id in ['../bad', 'CON', 'test-model.', 'TEST-MODEL']) {
        await expectLater(
          store.saveManifest(manifest.copyWith(id: id)),
          throwsA(_code('invalid_model_id')),
        );
      }
      expect(await disk('model.json').readAsString(), before);
      expect(store.isDownloading(manifest.id), isTrue);
      expect((await store.catalog()).model(manifest.id)?.manifest, manifest);
      pending.complete(http.Response.bytes([1, 2, 3, 4], 200));
      await _waitFor(store, SpeechModelStatus.downloaded);
      await store.close();
    },
  );

  test('failed saves and install preparations preserve the last commit and can retry', () async {
    final store = createStore((request) async => ok(request));
    await store.saveManifest(manifest);
    final before = await disk('model.json').readAsString();
    final blocker = await Directory(disk('model.json.tmp').path).create();
    await expectLater(
      store.saveManifest(manifest.copyWith(title: 'New')),
      throwsA(isA<FileSystemException>()),
    );
    await Future.wait([
      for (var i = 0; i < 4; i++)
        expectLater(
          store.startDownload(manifest.id),
          throwsA(isA<FileSystemException>()),
        ),
    ]);
    expect(store.isDownloading(manifest.id), isFalse);
    expect(await store.manifestOf(manifest.id), manifest);
    expect(await disk('model.json').readAsString(), before);
    final otherBlock = await Directory(disk('model.json', id: 'new-model').path)
        .create(recursive: true);
    await expectLater(
      store.saveManifest(manifest.copyWith(id: 'new-model')),
      throwsA(isA<FileSystemException>()),
    );
    expect(await store.infoOf('new-model'), isNull);
    await otherBlock.parent.delete(recursive: true);
    await blocker.delete();
    await store.saveManifest(manifest.copyWith(title: 'New'));
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect((await store.manifestOf(manifest.id))?.title, 'New');
    await store.close();
  });

  test('failed replacement restarts the previous in-flight download', () async {
    final first = Completer<http.Response>();
    final second = Completer<http.Response>();
    var requests = 0;
    final store = createStore((request) async {
      requests++;
      if (requests == 1) return first.future;
      if (requests == 2) return second.future;
      return ok(request);
    });
    await store.startDownload(manifest.id);
    await _until(() async => requests == 1);
    final blocker = await Directory(disk('model.json.tmp').path).create();
    await expectLater(
      store.saveManifest(manifest.copyWith(revision: 'next')),
      throwsA(isA<FileSystemException>()),
    );
    await _until(() async => requests == 2);
    expect(await store.manifestOf(manifest.id), manifest);
    expect(store.isDownloading(manifest.id), isTrue);
    await blocker.delete();
    first.complete(http.Response('stale request', 503));
    second.complete(http.Response.bytes([1, 2, 3, 4], 200));
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect(await disk(manifest.assets.first.path).readAsBytes(), [1, 2, 3, 4]);
    await store.close();
  });

  test('failed terminal persist is visible; retry does not fetch complete files again', () async {
    final last = Completer<http.Response>();
    var requests = 0;
    final store = createStore((request) async {
      requests++;
      return requests == manifest.assets.length ? last.future : ok(request);
    });
    await store.startDownload(manifest.id);
    await _until(() async => requests == manifest.assets.length);
    final blocker = await Directory(disk('model.json.tmp').path).create();
    last.complete(http.Response.bytes([1, 2], 200));
    await _waitFor(store, SpeechModelStatus.error);
    final info = await store.infoOf(manifest.id);
    expect(info?.error, contains('model.json.tmp'));
    expect(info?.filesComplete, isTrue);
    expect(store.isDownloading(manifest.id), isFalse);
    expect(
      (jsonDecode(await disk('model.json').readAsString()) as Map)['status'],
      'downloading',
    );
    await blocker.delete();
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect(requests, manifest.assets.length);
    await store.close();
  });

  test('failed removal keeps the selected record and can be retried', () async {
    final store = createStore((request) async => ok(request));
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    await store.markValidated(manifest.id, ok: true);
    final blocker = await File(p.join(root.path, '.removed-${manifest.id}'))
        .create();
    await expectLater(
      store.remove(manifest.id),
      throwsA(isA<FileSystemException>()),
    );
    expect((await store.catalog()).selectedId, manifest.id);
    expect(await store.isReady(manifest.id), isTrue);
    expect(disk('model.json').existsSync(), isTrue);
    await blocker.delete();
    await store.remove(manifest.id);
    expect(await settings.read(SettingsRepository.keySpeechModel), isNull);
    expect(
      (await store.infoOf(manifest.id))?.status,
      SpeechModelStatus.missing,
    );
    await store.close();
  });

  test('reclaims a trash directory left by an interrupted removal', () async {
    final trash = Directory(p.join(root.path, '.removed-test-model'));
    await File(p.join(trash.path, 'model.json')).create(recursive: true);
    final store = createStore((request) async => ok(request));
    await store.ensureLoaded();
    expect(trash.existsSync(), isFalse);
    await store.close();
  });

  test(
    'poisoned records on disk are isolated before scan or auto-resume',
    () async {
      final store = createStore((request) async => ok(request));
      await store.saveManifest(manifest);
      await store.close();
      var i = 0;
      for (final patch in <Map<String, dynamic> Function(String)>[
        (id) => {'id': manifest.id, 'title': 'forged'},
        (id) => {'family': 'unknown'},
        (id) => {
          'assets': [
            {...manifest.assets.first.toJson(), 'sizeBytes': -4},
            ...manifest.assets.skip(1).map((a) => a.toJson()),
          ],
        },
        (id) => {
          'assets': [
            {...manifest.assets.first.toJson(), 'sizeBytes': 4.5},
            ...manifest.assets.skip(1).map((a) => a.toJson()),
          ],
        },
        (id) => {
          'assets': [
            {...manifest.assets.first.toJson(), 'role': 'other'},
            ...manifest.assets.skip(1).map((a) => a.toJson()),
          ],
        },
        (id) => {
          'assets': [
            {...manifest.assets.first.toJson(), 'path': 'model.json.tmp'},
            ...manifest.assets.skip(1).map((a) => a.toJson()),
          ],
        },
        (id) => {
          'languages': [false],
        },
        (id) => {'revision': '..'},
      ]) {
        final id = 'poison-${i++}';
        final file = disk('model.json', id: id);
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({
            'status': 'downloading',
            'manifest': {...manifest.toJson(), 'id': id, ...patch(id)},
          }),
        );
      }
      var requests = 0;
      final restarted = createStore((request) async {
        requests++;
        return ok(request);
      });
      await restarted.resumeDownloads();
      final catalog = await restarted.catalog();
      expect(catalog.models.map((m) => m.manifest), [manifest]);
      expect(requests, 0);
      await restarted.close();
    },
  );

  test(
    'one cold install counts completed and partial files but not extras',
    () async {
      manifest = manifest.copyWith(
        assets: [
          ...manifest.assets,
          const SpeechAsset(role: .extra, path: 'example.wav', sizeBytes: 99),
        ],
      );
      final first = manifest.assets.first;
      await put(first.path, [1, 2, 3, 4]);
      await put('decoder.onnx.part', [8]);
      final requests = <String>[];
      final entered = Completer<void>();
      final release = Completer<http.Response>();
      final store = createStore((request) async {
        requests.add(request.url.pathSegments.last);
        if (request.url.pathSegments.last == 'decoder.onnx') {
          expect(request.headers['range'], 'bytes=1-');
          entered.complete();
          return release.future;
        }
        return ok(request);
      });
      final starts = [
        for (var i = 0; i < 10; i++) store.startDownload(manifest.id),
      ];
      expect(store.isDownloading(manifest.id), isTrue);
      await Future.wait(starts);
      await entered.future;
      final downloading = (await store.infoOf(manifest.id))!;
      release.complete(
        http.Response.bytes(
          [9, 10],
          206,
          headers: {'content-range': 'bytes 1-2/3'},
        ),
      );
      await _waitFor(store, SpeechModelStatus.downloaded);
      expect(downloading.sizeBytes, 11);
      expect(downloading.receivedBytes, 5);
      expect(downloading.progress, 5 / 11);
      expect(requests, ['decoder.onnx', 'joiner.int8.onnx', 'tokens.txt']);
      expect(await disk('decoder.onnx').readAsBytes(), [8, 9, 10]);
      expect(
        (await store.infoOf(manifest.id))?.receivedBytes,
        manifest.totalBytes,
      );
      await store.close();
    },
  );

  test('rejects invalid Range responses without appending and handles HTTP 200 fallback', () async {
    final responses = [
      for (final range in [
        null,
        'bytes 0-1/4',
        'bytes 2-3/5',
        'bytes 2-4/4',
        'bytes 2-3/*',
      ])
        http.Response.bytes([7, 8], 206, headers: {'content-range': ?range}),
      http.Response.bytes([7], 206, headers: {'content-range': 'bytes 2-3/4'}),
      http.Response.bytes([5, 6, 7, 8], 200),
    ];
    await put('encoder.int8.onnx.part', [1, 2]);
    final headers = <String?>[];
    final store = createStore((request) async {
      if (request.url.pathSegments.last == manifest.assets.first.path) {
        headers.add(request.headers['range']);
        return responses.removeAt(0);
      }
      return ok(request);
    });
    while (responses.length > 1) {
      await store.startDownload(manifest.id);
      await _waitFor(store, SpeechModelStatus.error);
      expect(await disk('encoder.int8.onnx.part').readAsBytes(), [1, 2]);
    }
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect(headers, everyElement('bytes=2-'));
    expect(await disk(manifest.assets.first.path).readAsBytes(), [5, 6, 7, 8]);
    await store.close();
  });

  test('oversized chunked response rolls back the range prefix; capped valid ranges continue', () async {
    final path = manifest.assets.first.path;
    await put('$path.part', [1, 2]);
    final offsets = <String?>[];
    final store = SpeechModelStore(
      root,
      settings,
      builtIns: [manifest],
      clientFactory: () => MockClient.streaming((request, _) async {
        if (request.url.pathSegments.last != path) {
          final file = manifest.assets.firstWhere(
            (a) => a.path == request.url.pathSegments.last,
          );
          return http.StreamedResponse(
            Stream.value(List.filled(file.sizeBytes, 7)),
            200,
          );
        }
        offsets.add(request.headers['range']);
        final (chunks, range) = switch (offsets.length) {
          1 => (
            <List<int>>[
              [99, 99],
              [99],
            ],
            'bytes 2-3/4',
          ),
          2 => (
            <List<int>>[
              [3],
            ],
            'bytes 2-2/4',
          ),
          _ => (
            <List<int>>[
              [4],
            ],
            'bytes 3-3/4',
          ),
        };
        return http.StreamedResponse(
          Stream.fromIterable(chunks),
          206,
          headers: {'content-range': range},
        );
      }),
    );
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.error);
    expect(await disk('$path.part').readAsBytes(), [1, 2]);
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect(await disk(path).readAsBytes(), [1, 2, 3, 4]);
    expect(offsets, ['bytes=2-', 'bytes=2-', 'bytes=3-']);
    await store.close();
  });

  test('same revision reuses non-LFS bytes; changed revision drops both final and partial bytes', () async {
    final requests = <http.Request>[];
    final store = createStore((request) async {
      requests.add(request);
      return ok(
        request,
        byte: request.url.pathSegments.contains('next') ? 9 : 7,
      );
    });
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    await store.saveManifest(manifest.copyWith(title: 'Renamed'));
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    expect(requests.length, manifest.assets.length);
    await disk('tokens.txt').delete();
    await put('tokens.txt.part', [7]);
    await store.saveManifest(manifest.copyWith(revision: 'next'));
    expect((await store.infoOf(manifest.id))?.receivedBytes, 0);
    await store.close();
    final restarted = createStore((request) async {
      requests.add(request);
      return ok(request, byte: 9);
    });
    await restarted.startDownload(manifest.id);
    await _waitFor(restarted, SpeechModelStatus.downloaded);
    for (final request in requests.skip(manifest.assets.length)) {
      expect(request.url.pathSegments, contains('next'));
      expect(request.headers['range'], isNull);
    }
    expect(requests.length, manifest.assets.length * 2);
    for (final asset in manifest.assets) {
      expect(
        await restarted.assetFile(manifest.id, asset.role).readAsBytes(),
        List.filled(asset.sizeBytes, 9),
      );
    }
    await restarted.close();
  });

  for (final suspend in [true, false]) {
    test(
      '${suspend ? 'shutdown' : 'cancel'} drains the stream and persists the correct restart intent',
      () async {
        final body = StreamController<List<int>>();
        final store = SpeechModelStore(
          root,
          settings,
          builtIns: [manifest],
          clientFactory: () => MockClient.streaming(
            (request, _) async => http.StreamedResponse(body.stream, 200),
          ),
        );
        await store.startDownload(manifest.id);
        body.add([1, 2]);
        await _until(
          () async => (await store.infoOf(manifest.id))?.receivedBytes == 2,
        );
        if (!suspend) await store.cancelDownload(manifest.id);
        await store.close();
        await body.close();
        expect(await disk('encoder.int8.onnx.part').readAsBytes(), [1, 2]);
        expect(store.isDownloading(manifest.id), isFalse);
        final saved =
            jsonDecode(await disk('model.json').readAsString()) as Map;
        expect(saved['status'], suspend ? 'downloading' : 'missing');
        final requests = <http.Request>[];
        final restarted = createStore((request) async {
          requests.add(request);
          if (request.url.pathSegments.last == manifest.assets.first.path) {
            expect(request.headers['range'], 'bytes=2-');
            return http.Response.bytes(
              [3, 4],
              206,
              headers: {'content-range': 'bytes 2-3/4'},
            );
          }
          return ok(request);
        });
        await Future.wait([
          restarted.resumeDownloads(),
          restarted.resumeDownloads(),
        ]);
        if (!suspend) {
          expect(requests, isEmpty);
          expect(
            (await restarted.infoOf(manifest.id))?.status,
            SpeechModelStatus.missing,
          );
          await restarted.startDownload(manifest.id);
        }
        await _waitFor(restarted, SpeechModelStatus.downloaded);
        expect(requests.length, manifest.assets.length);
        expect(await disk('encoder.int8.onnx').readAsBytes(), [1, 2, 3, 4]);
        await restarted.close();
      },
    );
  }

  test('queued cancel, remove and save wait for cold preparations', () async {
    final store = createStore((request) async => ok(request));
    final first = store.startDownload(manifest.id);
    final cancelled = store.cancelDownload(manifest.id);
    final second = store.startDownload(manifest.id);
    final removed = store.remove(manifest.id);
    final saved = store.saveManifest(manifest.copyWith(revision: 'next'));
    await Future.wait([first, cancelled, second, removed, saved]);
    final info = await store.infoOf(manifest.id);
    expect(info?.manifest.revision, 'next');
    expect(info?.status, SpeechModelStatus.missing);
    expect(store.isDownloading(manifest.id), isFalse);
    await store.startDownload(manifest.id);
    await _waitFor(store, SpeechModelStatus.downloaded);
    await store.close();
  });

  test(
    'hash mismatch discards bad bytes instead of accepting a file by size',
    () async {
      final original = manifest.assets.first;
      final expected = [10, 11, 12, 13];
      final withHash = manifest.copyWith(
        assets: [
          SpeechAsset(
            role: original.role,
            path: original.path,
            sizeBytes: original.sizeBytes,
            sha256: sha256.convert(expected).toString(),
          ),
          ...manifest.assets.skip(1),
        ],
      );
      var repair = false;
      final store = createStore(
        (request) async =>
            repair && request.url.pathSegments.last == original.path
            ? http.Response.bytes(expected, 200)
            : ok(request),
      );
      await store.saveManifest(withHash);
      final target = store.assetFile(manifest.id, original.role);
      await target.writeAsBytes([1, 1, 1, 1]);
      await store.startDownload(manifest.id);
      await _waitFor(store, SpeechModelStatus.error);
      expect(target.existsSync(), isFalse);
      expect(File('${target.path}.part').existsSync(), isFalse);
      repair = true;
      await store.startDownload(manifest.id);
      await _waitFor(store, SpeechModelStatus.downloaded);
      expect(await target.readAsBytes(), expected);
      await store.close();
    },
  );

  test(
    'legacy English preset is discovered and reused without a network request',
    () async {
      final preset = speechModelById('zipformer-en-streaming');
      for (final asset in preset.assets) {
        final name = asset.role == SpeechAssetRole.tokens
            ? 'tokens.txt'
            : '${asset.role.name}.int8.onnx';
        final file = disk(name, id: preset.id);
        await file.parent.create(recursive: true);
        final handle = await file.open(mode: FileMode.write);
        try {
          await handle.truncate(asset.sizeBytes);
        } finally {
          await handle.close();
        }
      }
      var requests = 0;
      final store = SpeechModelStore(
        root,
        settings,
        clientFactory: () => MockClient((_) async {
          requests++;
          return http.Response('unexpected', 500);
        }),
      );
      // Установка прошлой версии не проходила новую проверку, но файлы уже
      // использовались: миграция сохраняет её рабочей без загрузки и сети.
      expect((await store.infoOf(preset.id))?.status, SpeechModelStatus.ready);
      for (final asset in preset.assets) {
        expect(
          await store.assetFile(preset.id, asset.role).length(),
          asset.sizeBytes,
        );
      }
      await store.startDownload(preset.id);
      await _until(() async => !store.isDownloading(preset.id));
      expect(requests, 0);
      expect((await store.infoOf(preset.id))?.filesComplete, isTrue);
      await store.close();
    },
  );

  test('partial legacy preset is not reported ready', () async {
    final preset = speechModelById('zipformer-en-streaming');
    final asset = preset.assets.first;
    final file = disk('${asset.role.name}.int8.onnx', id: preset.id);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(List.filled(asset.sizeBytes - 1, 1));
    final store = SpeechModelStore(
      root,
      settings,
      clientFactory: () => MockClient((_) async {
        fail('migration must not use the network');
      }),
    );
    expect((await store.infoOf(preset.id))?.status, SpeechModelStatus.missing);
    await store.close();
  });
}

Matcher _code(String code) =>
    isA<SpeechException>().having((e) => e.code, 'code', code);

Future<void> _until(Future<bool> Function() predicate) async {
  for (var i = 0; i < 200; i++) {
    if (await predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('condition was not met');
}

Future<void> _waitFor(SpeechModelStore store, SpeechModelStatus status) async {
  for (var i = 0; i < 100; i++) {
    final info = await store.infoOf('test-model');
    if (info?.status == status) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('model did not reach $status');
}
