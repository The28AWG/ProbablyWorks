part of '../remote_agent_api.dart';

final class _RemoteModels implements ModelStore {
  _RemoteModels(this._api);

  final RemoteAgentApi _api;

  @override
  ModelCatalogState get state => _api._catalog ?? const ModelCatalogState();

  @override
  Stream<ModelCatalogState> watch() async* {
    try {
      if (_api._catalog == null) await _api._loadModels();
    } on Object {
      // Сервер offline: отдаём пустой каталог, обновление придёт после reconnect.
    }
    yield state;
    yield* _api._catalogChanges.stream;
  }

  @override
  Future<void> refresh() => _api.refreshModels();

  @override
  Future<void> remember(List<String> ids) async {
    await _api.sendJson('POST', '/models/remember', body: {'ids': ids});
  }

  @override
  ModelRuntimeState get runtime => _api._runtime ?? const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() async* {
    if (_api._runtime == null) await _api._loadRuntime();
    yield runtime;
    yield* _api._runtimeChanges.stream;
  }

  @override
  Future<void> refreshRuntime() async {
    await _api._loadRuntime();
  }

  @override
  Future<void> loadModel(String modelId) async {
    await _api.sendJson(
      'POST',
      '/models/runtime/load',
      body: {'model': modelId},
    );
  }

  @override
  Future<void> unloadModel(String modelId) async {
    await _api.sendJson(
      'POST',
      '/models/runtime/unload',
      body: {'model': modelId},
    );
  }
}

/// Файлы локальных моделей через HTTP API демона.
final class _RemoteLocalModels implements LocalModelsSource {
  _RemoteLocalModels(this._api);

  final RemoteAgentApi _api;

  @override
  LocalModelsState get state => _api._localModels ?? const LocalModelsState();

  @override
  Stream<LocalModelsState> watch() => Stream.multi((controller) {
    // Подписка на изменения ставится сразу, до сетевого снимка: иначе
    // прогресс скачивания, пришедший между GET и подпиской, теряется.
    controller.add(state);
    final sub = _api._localModelsChanges.stream.listen(
      controller.add,
      onError: controller.addError,
      onDone: controller.close,
    );
    controller.onCancel = sub.cancel;
    unawaited(_api._loadLocalModels());
  });

  @override
  Future<void> refresh() => _api._loadLocalModels();

  /// Совместимый алиас: на клиенте завершение приходит через SSE.
  Future<String> install(String source, {String? name, String? sha256}) =>
      startInstall(source, name: name, sha256: sha256);

  @override
  Future<String> startInstall(
    String source, {
    String? name,
    String? sha256,
  }) async {
    final json = await _api._send(
      'POST',
      '/models/files/install',
      body: {'source': source, 'name': name, 'sha256': sha256},
    );
    await _api._loadLocalModels();
    return json is Map ? '${json['id'] ?? ''}' : '';
  }

  @override
  Future<void> cancelInstall(String id) async {
    await _api._send('POST', '/models/files/cancel', body: {'id': id});
  }

  @override
  Future<String> importPath(String path, {String? name}) async {
    final json = await _api._send(
      'POST',
      '/models/files/import',
      body: {'path': path, 'name': name},
    );
    await _api._loadLocalModels();
    return json is Map ? '${json['id'] ?? ''}' : '';
  }

  @override
  Future<void> delete(String id) async {
    await _api._send('DELETE', '/models/files/$id');
    await _api._loadLocalModels();
  }

  @override
  Future<void> updateSettings(String id, LocalModelSettings settings) async {
    await _api._send(
      'PATCH',
      '/models/files/$id',
      body: {'settings': settings.toJson()},
    );
    await _api._loadLocalModels();
  }

  @override
  Future<void> clearCache() async {
    await _api._send('POST', '/models/files/clear');
    await _api._loadLocalModels();
  }

  @override
  Future<void> saveAutoUnload(int minutes) async {
    await _api._send(
      'PUT',
      '/models/files/auto-unload',
      body: {'minutes': minutes},
    );
    await _api._loadLocalModels();
  }
}
