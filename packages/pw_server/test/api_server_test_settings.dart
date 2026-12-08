part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «settings api».
void _registerSettingsApiTests() {
  group('settings api', () {
    late _FakeSettings settings;
    late ApiServer settingsServer;
    late String settingsBase;

    setUp(() async {
      settings = _FakeSettings();
      settingsServer = ApiServer(
        _backend,
        _token,
        port: 0,
        requireSession: false,
        settingsApi: settings,
      );
      final port = await settingsServer.start();
      settingsBase = 'http://127.0.0.1:$port';
    });

    tearDown(() => settingsServer.stop());

    test('returns the settings snapshot', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/settings',
        token: _token,
      );

      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map<String, dynamic>;
      expect(json['defaultModel'], 'openai/gpt-4o');
      expect(json['defaultReasoning'], 'high');
      expect(json['dictationModel'], 'openai/gpt-4o-mini');
      expect(json['dictationReasoning'], 'high');
      expect(json['pinnedModels'], ['openai/gpt-4o']);
      expect(json['autoModelSelection'], isTrue);
      expect(json['autoModelCheap'], 'openai/gpt-4o-mini');
      expect(json['autoModelStrong'], 'openai/gpt-4o');
      expect(json['autoModelThreshold'], 3);
      expect(json['autoModelDecide'], 'typesafe/jev-1.13');
      expect(json['autoModelDecideMode'], 'balanced');
      expect(json['steps'], containsPair('thoughts', 'all'));
      expect((json['catalog'] as Map)['models'], hasLength(1));
    });

    test('exposes model runtime and routes load/unload', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/models/runtime',
        token: _token,
      );
      expect(status, HttpStatus.ok);
      expect(jsonDecode(body), containsPair('providers', isEmpty));

      final (loadStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/runtime/load',
        token: _token,
        body: {'model': 'llamacpp:qwen'},
      );
      expect(loadStatus, HttpStatus.noContent);
      expect(settings.runtime.loads, ['llamacpp:qwen']);

      final (unloadStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/runtime/unload',
        token: _token,
        body: {'model': 'llamacpp:qwen'},
      );
      expect(unloadStatus, HttpStatus.noContent);
      expect(settings.runtime.unloads, ['llamacpp:qwen']);
    });

    test('serves local model files and routes actions', () async {
      final (status, body) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/models/files',
        token: _token,
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['supported'], isTrue);

      final (installStatus, installBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/install',
        token: _token,
        body: {'source': 'hf://owner/repo/model.gguf', 'name': 'Model'},
      );
      expect(installStatus, HttpStatus.ok);
      expect(jsonDecode(installBody), {'id': 'model-1'});
      expect(settings.localModelsApi.installs, ['hf://owner/repo/model.gguf']);

      final (importStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/import',
        token: _token,
        body: {'path': '/models/local.gguf'},
      );
      expect(importStatus, HttpStatus.ok);
      expect(settings.localModelsApi.imports, ['/models/local.gguf']);

      final (settingsStatus, _) = await _request(
        client,
        settingsBase,
        'PATCH',
        '/api/v1/models/files/model-1',
        token: _token,
        body: {
          'settings': {'contextSize': 8192, 'supportsTools': false},
        },
      );
      expect(settingsStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.settings?.contextSize, 8192);
      expect(settings.localModelsApi.settings?.supportsTools, isFalse);

      final (autoStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/models/files/auto-unload',
        token: _token,
        body: {'minutes': 30},
      );
      expect(autoStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.autoUnload, 30);

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/models/files/model-1',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.deleted, ['model-1']);

      final (clearStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/files/clear',
        token: _token,
      );
      expect(clearStatus, HttpStatus.noContent);
      expect(settings.localModelsApi.cleared, 1);
    });

    test('reads and writes provider settings', () async {
      final (listStatus, listBody) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/providers',
        token: _token,
      );
      expect(listStatus, HttpStatus.ok);
      final listJson = jsonDecode(listBody) as Map<String, dynamic>;
      expect(listJson['providers'], hasLength(2));

      final (snapshotStatus, snapshotBody) = await _request(
        client,
        settingsBase,
        'GET',
        '/api/v1/settings',
        token: _token,
      );
      expect(snapshotStatus, HttpStatus.ok);
      final json = jsonDecode(snapshotBody) as Map<String, dynamic>;
      final catalog = json['catalog'] as Map;
      expect(catalog['providers'], hasLength(2));
      expect(catalog['providerStatuses'], contains(llamaCppProviderId));

      final (baseUrlStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/providers/$llamaCppProviderId',
        token: _token,
        body: {'baseUrl': 'http://127.0.0.1:9000'},
      );
      expect(baseUrlStatus, HttpStatus.noContent);
      expect(settings.llamaCppBaseUrl, 'http://127.0.0.1:9000');

      final (enabledStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/providers/$llamaCppProviderId',
        token: _token,
        body: {'enabled': false},
      );
      expect(enabledStatus, HttpStatus.noContent);
      expect(settings.llamaCppEnabled, isFalse);

      final (keyStatus, keyBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$llamaCppProviderId/key',
        token: _token,
        body: {'key': 'secret-key'},
      );
      expect(keyStatus, HttpStatus.ok);
      expect(settings.llamaCppApiKey, isTrue);
      final keyJson = jsonDecode(keyBody) as Map<String, dynamic>;
      expect(keyJson['apiKeySet'], isTrue);

      final (checkStatus, checkBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$llamaCppProviderId/check',
        token: _token,
      );
      expect(checkStatus, HttpStatus.ok);
      final statusJson = jsonDecode(checkBody) as Map<String, dynamic>;
      expect(statusJson['enabled'], isFalse);
      expect(statusJson['baseUrl'], 'http://127.0.0.1:9000');
      expect(statusJson['apiKeySet'], isTrue);
      expect(settings.llamaCppChecked, 1);

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/providers/$llamaCppProviderId/key',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.llamaCppApiKey, isFalse);
    });

    test('writes an arbitrary setting', () async {
      final (status, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/titleModel',
        token: _token,
        body: {'value': 'openai/gpt-4o-mini'},
      );

      expect(status, HttpStatus.noContent);
      expect(settings.written, {'titleModel': 'openai/gpt-4o-mini'});
    });

    test('writes several keys as one action', () async {
      final (status, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings',
        token: _token,
        body: {
          'values': {'model': 'a', 'reasoning': 'high'},
        },
      );

      expect(status, HttpStatus.noContent);
      expect(settings.written, {'model': 'a', 'reasoning': 'high'});
    });

    test('saves structured settings without treating them as keys', () async {
      final (pinnedStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/pinned',
        token: _token,
        body: {
          'pinnedModels': ['a', 'b'],
        },
      );
      final (stepsStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/steps',
        token: _token,
        body: {
          'group': false,
          'expandWhileActive': false,
          'thoughts': 'expanded',
          'tools': 'active',
        },
      );
      final (denylistStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/denylist',
        token: _token,
        body: {
          'denylist': ['rm -rf', 'mkfs'],
        },
      );
      final (limitsStatus, _) = await _request(
        client,
        settingsBase,
        'PUT',
        '/api/v1/settings/limits',
        token: _token,
        body: {'limits': const AppLimits(attachmentsPerMessage: 3).toMap()},
      );

      expect(pinnedStatus, HttpStatus.noContent);
      expect(stepsStatus, HttpStatus.noContent);
      expect(denylistStatus, HttpStatus.noContent);
      expect(limitsStatus, HttpStatus.noContent);
      expect(settings.pinned, ['a', 'b']);
      expect(settings.steps.group, isFalse);
      expect(settings.steps.thoughts, ThoughtsVisibility.expanded);
      expect(settings.denylist, ['rm -rf', 'mkfs']);
      expect(settings.limits.attachmentsPerMessage, 3);
      expect(settings.written, isEmpty);
    });

    test('saves and deletes the OpenRouter key', () async {
      final (saveStatus, saveBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$openRouterProviderId/key',
        token: _token,
        body: {'key': 'sk-or-v1-secret-abc'},
      );
      expect(saveStatus, HttpStatus.ok);
      expect(settings.savedKey, 'sk-or-v1-secret-abc');
      expect((jsonDecode(saveBody) as Map)['apiKeySet'], isTrue);

      final (checkStatus, checkBody) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/providers/$openRouterProviderId/check',
        token: _token,
      );
      expect(checkStatus, HttpStatus.ok);
      expect(
        ((jsonDecode(checkBody) as Map)['keyInfo'] as Map)['label'],
        'sk-or-v1-...abc',
      );

      final (deleteStatus, _) = await _request(
        client,
        settingsBase,
        'DELETE',
        '/api/v1/providers/$openRouterProviderId/key',
        token: _token,
      );
      expect(deleteStatus, HttpStatus.noContent);
      expect(settings.savedKey, isNull);
    });

    test('refreshes and remembers models', () async {
      final (refreshStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/refresh',
        token: _token,
      );
      final (rememberStatus, _) = await _request(
        client,
        settingsBase,
        'POST',
        '/api/v1/models/remember',
        token: _token,
        body: {
          'ids': ['openai/gpt-4o'],
        },
      );

      expect(refreshStatus, HttpStatus.accepted);
      expect(rememberStatus, HttpStatus.noContent);
      expect(settings.refreshed, 1);
      expect(settings.remembered, ['openai/gpt-4o']);
    });
  });
}
