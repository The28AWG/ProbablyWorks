import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/agent/speech/speech_model_store.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late AppDatabase db;
  late SettingsRepository settings;
  late SpeechModelDescriptor descriptor;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('pw-speech-store-');
    db = openInMemoryDatabase();
    settings = SettingsRepository(db);
    await settings.preload();
    descriptor = const SpeechModelDescriptor(
      id: 'test-model',
      title: 'Test streaming',
      kind: SpeechModelKind.streaming,
      languages: ['ru'],
      modelType: 'zipformer2',
      files: [
        SpeechAsset(
          role: SpeechAssetRole.encoder,
          name: 'encoder.int8.onnx',
          url: 'https://example.test/encoder.int8.onnx',
          sizeBytes: 4,
        ),
        SpeechAsset(
          role: SpeechAssetRole.decoder,
          name: 'decoder.onnx',
          url: 'https://example.test/decoder.onnx',
          sizeBytes: 3,
        ),
        SpeechAsset(
          role: SpeechAssetRole.tokens,
          name: 'tokens.txt',
          url: 'https://example.test/tokens.txt',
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
    models: [descriptor],
    clientFactory: () => MockClient(handler),
  );

  test('downloads all files and restores the installed model', () async {
    final store = createStore((request) async {
      final name = request.url.pathSegments.last;
      final size = descriptor.files
          .firstWhere((file) => file.name == name)
          .sizeBytes;
      return http.Response.bytes(List.filled(size, 7), 200);
    });

    expect((await store.catalog()).selected?.installed, isFalse);
    await store.startInstall('test-model');
    await _waitFor(store, installed: true);

    final catalog = await store.catalog();
    expect(catalog.selectedId, 'test-model');
    expect(catalog.selected?.installed, isTrue);
    expect(settings.cached(SettingsRepository.keySpeechModel), 'test-model');
    expect(
      await File(p.join(root.path, 'test-model', 'decoder.onnx')).length(),
      3,
    );
  });

  test('keeps an error and removes partial files', () async {
    final store = createStore((_) async => http.Response('unavailable', 503));

    await store.startInstall('test-model');
    await _waitFor(store, installed: false, error: true);

    final catalog = await store.catalog();
    expect(catalog.selected?.installed, isFalse);
    expect(catalog.selected?.error, contains('503'));
    expect(
      File(p.join(root.path, 'test-model', 'encoder.int8.onnx.part'))
          .existsSync(),
      isFalse,
    );
  });

  test('removes model files', () async {
    final store = createStore(
      (request) async => http.Response.bytes(
        List.filled(
          descriptor.files
              .firstWhere((file) => file.name == request.url.pathSegments.last)
              .sizeBytes,
          1,
        ),
        200,
      ),
    );
    await store.startInstall('test-model');
    await _waitFor(store, installed: true);

    await store.remove('test-model');

    expect((await store.catalog()).selected?.installed, isFalse);
    expect(Directory(p.join(root.path, 'test-model')).existsSync(), isFalse);
  });
}

Future<void> _waitFor(
  SpeechModelStore store, {
  required bool installed,
  bool error = false,
}) async {
  for (var i = 0; i < 100; i++) {
    final model = (await store.catalog()).selected;
    if (model != null &&
        model.installed == installed &&
        (!error || model.error != null)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('model did not reach the expected state');
}
