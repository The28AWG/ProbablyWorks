import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/hugging_face_client.dart';
import 'package:pw_agent/agent/speech/speech_model_store.dart';
import 'package:pw_agent/agent/speech/speech_runtime.dart';
import 'package:pw_agent/agent/speech/speech_service.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:test/test.dart';

const _model = SpeechModelManifest(
  id: 'test-model',
  title: 'Test',
  family: SpeechModelFamily.onlineCtc,
  modelType: 'zipformer2',
  languages: ['ru'],
  sourceRepo: 'owner/test',
  revision: 'r1',
  assets: [
    SpeechAsset(role: SpeechAssetRole.model, path: 'model.onnx', sizeBytes: 1),
    SpeechAsset(role: SpeechAssetRole.tokens, path: 'tokens.txt', sizeBytes: 1),
  ],
);

void main() {
  late Directory root;
  late AppDatabase db;
  late SpeechModelStore store;
  late SpeechService service;
  late _Runtime worker;
  late Future<SpeechRuntime> Function() load;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-speech-service-');
    db = openInMemoryDatabase();
    final settings = SettingsRepository(db);
    await settings.preload();
    final secrets = MemorySecretStore();
    store = SpeechModelStore(
      root,
      settings,
      builtIns: [],
      secrets: secrets,
      clientFactory: () =>
          MockClient((_) async => http.Response.bytes([1], HttpStatus.ok)),
    );
    worker = _Runtime();
    load = () async => worker;
    service = SpeechService.withRuntime(
      store,
      HuggingFaceClient(secrets),
      () => load(),
    );
  });

  tearDown(() async {
    await service.shutdown();
    await db.close();
    await root.delete(recursive: true);
  });

  Future<SpeechModelInfo> waitFor(String id, SpeechModelStatus status) async {
    for (var i = 0; i < 200; i++) {
      final info = (await service.catalog()).model(id);
      if (info != null && info.status == status && !store.isDownloading(id)) {
        return info;
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('$id did not reach $status');
  }

  Future<void> install(SpeechModelManifest manifest) async {
    await service.saveManifest(manifest);
    await service.startDownload(manifest.id);
    await waitFor(manifest.id, SpeechModelStatus.downloaded);
  }

  Future<_Check> beginCheck(String id) async {
    final next = worker.nextCheck(id);
    await service.validate(id);
    return next;
  }

  test(
    'recovers the pending queue after the speech directory becomes available',
    () async {
      // Ошибка этого тома не должна помешать загрузке остальных сервисов.
      await root.delete();
      final unavailable = await File(root.path).create();
      await service.start();
      await unavailable.delete();
      final directory = await Directory(p.join(root.path, _model.id))
          .create(recursive: true);
      await File(p.join(directory.path, 'model.json')).writeAsString(
        jsonEncode({'manifest': _model.toJson(), 'status': 'downloading'}),
      );
      final info = await waitFor(_model.id, SpeechModelStatus.downloaded);
      expect(info.filesComplete, isTrue);
    },
  );

  test(
    'acknowledges persisted validation once per id before decoding completes',
    () async {
      final second = _model.copyWith(id: 'another');
      await install(_model);
      await install(second);
      final firstStarted = beginCheck(_model.id);
      final otherStarted = beginCheck(second.id);
      await service.validate(_model.id);
      final first = await firstStarted;
      final other = await otherStarted;

      final state = jsonDecode(
        await File(p.join(root.path, _model.id, 'model.json')).readAsString(),
      ) as Map;
      expect(state['status'], 'validating');
      expect(worker.checks, hasLength(2));
      other.result.complete('ok');
      expect(
        (await waitFor(second.id, SpeechModelStatus.ready)).validationLog,
        'ok',
      );
      expect(
        (await service.catalog()).model(_model.id)?.status,
        SpeechModelStatus.validating,
      );
      first.result.completeError(StateError('invalid weights'));
      expect(
        (await waitFor(_model.id, SpeechModelStatus.error)).validationError,
        contains('invalid weights'),
      );
    },
  );

  test(
    'a stale check cannot validate a saved manifest or replace a newer result',
    () async {
      await install(_model);
      final old = await beginCheck(_model.id);
      final newer = _model.copyWith(revision: 'r2');
      await install(newer);
      final current = await beginCheck(newer.id);
      expect(current.model.installation, isNot(old.model.installation));
      old.result.complete('stale success');
      await service.validate(newer.id);
      expect(worker.checks, hasLength(2));
      expect(
        (await service.catalog()).model(newer.id)?.status,
        SpeechModelStatus.validating,
      );
      current.result.complete('current success');
      expect(
        (await waitFor(newer.id, SpeechModelStatus.ready)).validationLog,
        'current success',
      );
    },
  );

  test('failure to persist a result ends polling and allows retry', () async {
    await install(_model);
    final first = await beginCheck(_model.id);
    final blocker = await Directory(
      p.join(root.path, _model.id, 'model.json.tmp'),
    ).create();
    first.result.complete('decoded');
    final failed = await waitFor(_model.id, SpeechModelStatus.error);
    expect(failed.validationError, isNotEmpty);
    expect(failed.canValidate, isTrue);
    await blocker.delete();
    final retry = await beginCheck(_model.id);
    retry.result.complete('retry');
    expect(
      (await waitFor(_model.id, SpeechModelStatus.ready)).validationLog,
      'retry',
    );
  });

  test(
    'removing and reinstalling the same id ignores the old failed check',
    () async {
      await install(_model);
      final old = await beginCheck(_model.id);
      await service.remove(_model.id);
      expect((await service.catalog()).model(_model.id), isNull);
      expect(worker.retired, contains(_model.id));
      await install(_model);
      final current = await beginCheck(_model.id);
      current.result.complete('success');
      await waitFor(_model.id, SpeechModelStatus.ready);
      old.result.completeError(StateError('stale failure'));
      await service.select(_model.id);
      expect(
        (await service.catalog()).model(_model.id)?.validationLog,
        'success',
      );
    },
  );

  for (final family in [
    SpeechModelFamily.onlineCtc,
    SpeechModelFamily.offlineCtc,
  ]) {
    test(
      'recognition uses the validated installation after reinstall: ${family.name}',
      () async {
        final manifest = _model.copyWith(family: family);
        await install(manifest);
        final before = await beginCheck(manifest.id);
        before.result.complete('ok');
        await waitFor(manifest.id, SpeechModelStatus.ready);
        final stream = family.isStreaming
            ? await service.openStream(manifest.id)
            : null;
        if (!family.isStreaming) {
          await service.transcribe(modelId: manifest.id, pcm16: Uint8List(2));
        }
        expect(worker.used.single.installation, before.model.installation);
        await service.startDownload(manifest.id);
        expect(worker.retired, contains(manifest.id));
        await waitFor(manifest.id, SpeechModelStatus.downloaded);
        final after = await beginCheck(manifest.id);
        after.result.complete('ok');
        await waitFor(manifest.id, SpeechModelStatus.ready);
        expect(
          await service.transcribe(modelId: manifest.id, pcm16: Uint8List(2)),
          'result',
        );
        expect(worker.used.last.installation, after.model.installation);
        expect(after.model.generation, isNot(before.model.generation));
        expect(after.model.manifest.revision, before.model.manifest.revision);
        expect(after.model.paths, before.model.paths);
        await stream?.cancel();
      },
    );
  }

  test('validation is acknowledged while an offline transcription is still decoding', () async {
    final manifest = _model.copyWith(family: SpeechModelFamily.offlineCtc);
    await install(manifest);
    (await beginCheck(manifest.id)).result.complete('ok');
    await waitFor(manifest.id, SpeechModelStatus.ready);
    final decoding = worker.decoding = Completer<String>();
    final text = service.transcribe(modelId: manifest.id, pcm16: Uint8List(2));
    await worker.offlineStarted.future;
    try {
      final check = await beginCheck(manifest.id)
          .timeout(const Duration(seconds: 2));
      expect(
        (await service.catalog()).model(manifest.id)?.status,
        SpeechModelStatus.validating,
      );
      check.result.complete('checked again');
    } finally {
      decoding.complete('already running');
    }
    expect(await text, 'already running');
    expect(
      (await waitFor(manifest.id, SpeechModelStatus.ready)).validationLog,
      'checked again',
    );
  });

  test('shutdown during worker startup closes it without starting the accepted check', () async {
    final starting = Completer<SpeechRuntime>();
    load = () => starting.future;
    await install(_model);
    await service.validate(_model.id);
    final stopping = service.shutdown();
    starting.complete(worker);
    await stopping;
    expect(worker.closed, isTrue);
    expect(worker.checks, isEmpty);
    await expectLater(service.validate(_model.id), throwsStateError);
  });

  test(
    'validation completing after shutdown cannot write a terminal result',
    () async {
      await install(_model);
      final check = await beginCheck(_model.id);
      await service.shutdown();
      check.result.complete('stale success');
      final state = jsonDecode(
        await File(p.join(root.path, _model.id, 'model.json')).readAsString(),
      ) as Map;
      expect(state['status'], isNot('ready'));
      expect(state['validationLog'], isNull);
    },
  );
}

typedef _Check = ({SpeechRuntimeModel model, Completer<String> result});

final class _Runtime implements SpeechRuntime {
  final checks = <_Check>[];
  final retired = <String>[];
  final used = <SpeechRuntimeModel>[];
  final offlineStarted = Completer<void>();
  Completer<String>? decoding;
  var closed = false;

  final _next = <String, Completer<_Check>>{};

  Future<_Check> nextCheck(String id) =>
      (_next[id] = Completer<_Check>()).future;

  @override
  Future<String> validate(SpeechRuntimeModel model) {
    final result = Completer<String>();
    final check = (model: model, result: result);
    checks.add(check);
    _next.remove(model.manifest.id)?.complete(check);
    return result.future;
  }

  @override
  Future<SpeechStreamHandle> openStream(
    SpeechRuntimeModel model, {
    required int sampleRate,
  }) async {
    used.add(model);
    return _Stream();
  }

  @override
  Future<String> transcribeOffline(
    SpeechRuntimeModel model, {
    required Uint8List pcm16,
    required int sampleRate,
  }) async {
    used.add(model);
    if (!offlineStarted.isCompleted) offlineStarted.complete();
    if (decoding case final active?) return active.future;
    return 'result';
  }

  @override
  void retire(String id) => retired.add(id);

  @override
  Future<void> close() async => closed = true;
}

final class _Stream implements SpeechStreamHandle {
  @override
  Stream<SpeechStreamEvent> get events => const Stream.empty();

  @override
  void addPcm16(Uint8List bytes) => expect(bytes, isNotEmpty);

  @override
  Future<String> finish() async => 'result';

  @override
  Future<void> cancel() => Future.value();
}
