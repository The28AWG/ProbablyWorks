import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_client/pw_client.dart';
import 'package:test/test.dart';

/// Возвращает сырое тело каталога: текущий ApiServer сам всегда добавляет
/// манифесты, поэтому не воспроизводит ответ старой версии.
RemoteAgentApi _remote(Map<String, Object?> catalog, {List<String>? actions}) {
  final api = RemoteAgentApi(
    baseUri: Uri.parse('http://daemon.test'),
    token: 'test',
    client: MockClient((request) async {
      final path = request.url.path;
      if (path == '/api/v1/client/handshake') {
        return http.Response('{"sessionId":"test"}', 200);
      }
      if (path == '/api/v1/speech') {
        return http.Response(jsonEncode(catalog), 200);
      }
      if (path.startsWith('/api/v1/speech/')) {
        actions?.add('${request.method} $path');
      }
      return http.Response('', 204);
    }),
  );
  addTearDown(api.dispose);
  return api;
}

void main() {
  test(
    'keeps daemon ids, sizes and progress for manifestless presets',
    () async {
      const known = 'vosk-ru-streaming';
      const unknown = 'remote-only';
      final actions = <String>[];
      final api = _remote({
        'selectedId': unknown,
        'models': [
          {
            'id': known,
            'title': 'Remote preset',
            'kind': 'streaming',
            'languages': ['ru'],
            'sizeBytes': 2048,
            'receivedBytes': 512,
            'installing': true,
          },
          {
            'id': unknown,
            'title': 'Another preset',
            'kind': 'offline',
            'languages': ['en'],
            'sizeBytes': 700,
            'installed': true,
          },
        ],
      }, actions: actions);
      final catalog = await api.speechCatalog();
      expect(catalog.supportsModelManifests, isFalse);
      final knownModel = catalog.model(known)!;
      expect(knownModel.sizeBytes, 2048);
      expect(knownModel.progress, 0.25);
      expect(knownModel.title, 'Remote preset');
      expect(knownModel.kind, SpeechModelKind.streaming);
      expect(knownModel.languages, ['ru']);
      final unknownModel = catalog.selected!;
      expect(unknownModel.kind, SpeechModelKind.offline);
      expect(unknownModel.sizeBytes, 700);
      expect(unknownModel.installed, isTrue);
      for (final model in catalog.models) {
        expect(model.hasManifest, isFalse);
        expect(model.canDownload, isTrue);
        expect(model.canValidate, isFalse);
        await api.installSpeechModel(model.id);
      }
      expect(actions, [
        'POST /api/v1/speech/models/$known/install',
        'POST /api/v1/speech/models/$unknown/install',
      ]);
    },
  );

  test('keeps real manifests distinct from id-only presets', () async {
    final preset = speechModelCatalog.first;
    final catalog = await _remote({
      'models': [
        {
          'manifest': preset.toJson(),
          'status': 'downloaded',
          'filesComplete': true,
        },
        {'manifest': preset.copyWith(id: 'incomplete', assets: []).toJson()},
      ],
    }).speechCatalog();

    expect(catalog.supportsModelManifests, isTrue);
    final complete = catalog.model(preset.id)!;
    expect(complete.manifest, preset);
    expect(complete.hasManifest, isTrue);
    expect(complete.sizeBytes, preset.totalBytes);
    expect(complete.canDownload, isTrue);
    expect(complete.canValidate, isTrue);
    expect(catalog.model('incomplete')!.canDownload, isFalse);
  });

  test(
    'only advertises adding to an empty catalog with explicit support',
    () async {
      for (final flag in [null, false, true]) {
        final catalog = await _remote({
          'supportsModelManifests': ?flag,
          'models': [],
        }).speechCatalog();
        expect(catalog.supportsModelManifests, flag ?? false);
      }
    },
  );
}
