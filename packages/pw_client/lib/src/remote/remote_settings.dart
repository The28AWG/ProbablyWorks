part of '../remote_agent_api.dart';

/// Настройки, модели, MCP и плагины.
///
/// Примесь не импортирует другие домены и ходит только в ядро транспорта.
mixin RemoteSettingsMethods on RemoteAgentCore {
  /// Изменения настроек, включая пришедшие из другого окна.
  Stream<void> get settingsChanges => _settingsChanges.stream;

  ModelRuntimeSource get modelRuntime => models;

  Stream<ModelCatalogState> watchCatalog() async* {
    if (_snapshot == null) {
      try {
        await load();
      } on AgentApiException {
        // Каталог обновится при следующем открытии или запросе.
      }
    }
    yield _catalog ?? const ModelCatalogState();
    yield* _catalogChanges.stream;
  }

  Stream<List<String>> watchPinnedModels() async* {
    if (_snapshot == null) {
      try {
        await load();
      } on AgentApiException {
        // Закрепления обновятся при следующем открытии или запросе.
      }
    }
    yield _snapshot?.pinnedModels ?? const [];
    yield* _pinnedChanges.stream;
  }

  Future<void> writeSetting(
    String key,
    String? value, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/$key', body: {'value': value});
    _publishSettings({key: value});
  }

  Future<void> writeSettings(
    Map<String, String?> values, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
    ActionOrigin? origin,
  }) async {
    if (values.isEmpty) return;
    try {
      await _send('PUT', '/settings', body: {'values': values});
    } on AgentApiException catch (error) {
      // Старый демон не знает пакетную запись: сохраняем по одному ключу.
      // Журнала undo у него всё равно нет, поэтому частичная отмена не
      // появится.
      if (error.status != 404 && error.status != 501) rethrow;
      for (final entry in values.entries) {
        await writeSetting(entry.key, entry.value);
      }
      return;
    }
    _publishSettings(values);
  }

  Future<void> savePinnedModels(
    List<String> ids, {
    // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
    ActionOrigin? origin,
  }) async {
    await _send('PUT', '/settings/pinned', body: {'pinnedModels': ids});
    _publishSettings({'pinnedModels': ids});
    if (!_pinnedChanges.isClosed) _pinnedChanges.add(ids);
  }

  Future<void> refreshModels() async {
    await _send('POST', '/models/refresh');
    await _loadModels();
  }

  Future<void> rememberModels(List<String> ids) async {
    await _send('POST', '/models/remember', body: {'ids': ids});
  }

  Future<List<LlmProviderStatus>> providerStatuses() async {
    final json = await _get('/providers');
    return _providerStatusesFrom(json);
  }

  Future<LlmProviderStatus> checkProvider(String providerId) async {
    final json = await _send('POST', '/providers/$providerId/check');
    return _providerStatusFrom(Map<String, dynamic>.from(json as Map));
  }

  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    await _send('PUT', '/providers/$providerId', body: {'baseUrl': baseUrl});
  }

  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    final json = await _send(
      'POST',
      '/providers/$providerId/key',
      body: {'key': key},
    );
    return _providerStatusFrom(Map<String, dynamic>.from(json as Map));
  }

  Future<void> deleteProviderApiKey(String providerId) async {
    await _send('DELETE', '/providers/$providerId/key');
  }

  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    await _send('PUT', '/providers/$providerId', body: {'enabled': enabled});
  }

  Future<McpSnapshot> mcpSnapshot() async {
    final snapshot = mcpSnapshotFromJson(await _get('/mcp'));
    _mcpSnapshot = snapshot;
    for (final state in snapshot.states.values) {
      if (!_mcpStateChanges.isClosed) _mcpStateChanges.add(state);
    }
    return snapshot;
  }

  Future<PluginSnapshot> pluginSnapshot() async =>
      pluginSnapshotFromJson(await _get('/plugins'));

  plugins.PluginSettings settingsFor(String id) =>
      _RemotePluginSettings(this as RemoteAgentApi, id);

  Future<void> resetSettings() async {
    await _send('POST', '/data/settings/reset', body: const {});
  }
}

final class _RemoteSettings implements SettingsStore {
  _RemoteSettings(this._api);

  final RemoteAgentApi _api;

  @override
  Stream<String?> watch(String key) async* {
    try {
      yield await read(key);
    } on Object {
      // Сервер offline: отдаём null; следующее изменение настроек попробует снова.
      yield null;
    }
    yield* _api._settingsChanges.stream.map((_) => _value(key));
  }

  @override
  Future<String?> read(String key) async {
    await _api._loadGlobalSettings();
    return _value(key);
  }

  @override
  Future<ReasoningPreference> readReasoning(String key) async =>
      ReasoningPreference.parse(await read(key));

  /// Флаг автоматического выбора модели в том же виде, что у локального
  /// хранилища.
  ///
  /// Сервер присылает bool, а оптимистичная запись [writeSetting] кладёт
  /// строку `yes`. Оба варианта должны читаться одинаково: иначе сразу после
  /// включения кэш отдаёт null, пока настройки не перечитаны целиком.
  static String? _autoSelectionValue(Object? raw) =>
      raw == true || raw == 'yes' ? 'yes' : null;

  /// Значение ключа из кэша. Журналу шагов и закреплениям важно только
  /// изменение, но ключи возвращаются в том же виде, что и локальное хранилище.
  String? _value(String key) {
    final settings = _api._globalSettings;
    if (settings == null) return null;
    return switch (key) {
      SettingsRepository.keyDefaultModel => settings['defaultModel'] as String?,
      SettingsRepository.keyDefaultReasoning =>
        settings['defaultReasoning'] as String?,
      SettingsRepository.keyMemoryReasoning =>
        settings['memoryReasoning'] as String?,
      SettingsRepository.keySubagentReasoning =>
        settings['subagentReasoning'] as String?,
      SettingsRepository.keyFallbackReasoning =>
        settings['fallbackReasoning'] as String?,
      SettingsRepository.keyAutoModelSelection => _autoSelectionValue(
        settings['autoModelSelection'],
      ),
      SettingsRepository.keyAutoModelCheap =>
        '${settings['autoModelCheap'] ?? ''}',
      SettingsRepository.keyAutoModelStrong =>
        '${settings['autoModelStrong'] ?? ''}',
      SettingsRepository.keyAutoModelThreshold =>
        '${settings['autoModelThreshold'] ?? SettingsRepository.autoModelDefaultThreshold}',
      SettingsRepository.keyAutoModelDecide =>
        '${settings['autoModelDecide'] ?? ''}',
      SettingsRepository.keyAutoModelDecideMode =>
        '${settings['autoModelDecideMode'] ?? AutoModelDecideMode.off.settingValue}',
      SettingsRepository.keyDefaultPolicy =>
        settings['defaultPolicy'] as String?,
      SettingsRepository.keyPinnedModels =>
        settings['pinnedModels'] == null
            ? null
            : jsonEncode(settings['pinnedModels']),
      SettingsRepository.keyStepsGroup ||
      SettingsRepository.keyStepsExpandWhileActive ||
      SettingsRepository.keyStepsThoughts ||
      SettingsRepository.keyStepsTools => jsonEncode(settings['steps']),
      _ => null,
    };
  }

  @override
  Future<List<String>> readPinnedModels() async {
    await _api._loadGlobalSettings();
    return [
      for (final id
          in (_api._globalSettings?['pinnedModels'] as List? ?? const []))
        if (id is String) id,
    ];
  }

  @override
  Future<void> savePinnedModels(List<String> ids) async {
    await _api.sendJson('PUT', '/settings/pinned', body: {'pinnedModels': ids});
    _api._publishSettings({'pinnedModels': ids});
  }

  @override
  Future<StepsDisplay> readStepsDisplay() async {
    await _api._loadGlobalSettings();
    final raw = _api._globalSettings?['steps'];
    if (raw is! Map) return StepsDisplay.defaults;
    return _steps(Map<String, dynamic>.from(raw));
  }

  @override
  Future<ChatDailyUsage> readDailyUsage(String chatId) async {
    await _api._loadChatState(chatId);
    final raw = _api._usageByChat[chatId]?['usage'];
    if (raw is! Map) return const ChatDailyUsage();
    final map = Map<String, dynamic>.from(raw);
    return ChatDailyUsage(
      promptTokens: _int(map, 'promptTokens'),
      completionTokens: _int(map, 'completionTokens'),
      costUsd: _double(map['costUsd']) ?? 0,
      requests: _int(map, 'requests'),
    );
  }

  @override
  Future<double?> readDailyBudget(String chatId) async {
    await _api._loadChatState(chatId);
    return _double(_api._usageByChat[chatId]?['budget']);
  }

  @override
  Future<void> saveDailyBudget(String chatId, double? value) async {
    await _api.sendJson(
      'PUT',
      '/chats/$chatId/budget',
      body: {'budget': value},
    );
    _api._usageByChat[chatId] = {
      ...?_api._usageByChat[chatId],
      'budget': value,
    };
  }

  @override
  Future<ChatCompactionInfo?> readCompactionInfo(String chatId) async {
    await _api._loadChatState(chatId);
    final raw = _api._usageByChat[chatId]?['compaction'];
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    return ChatCompactionInfo(
      at: DateTime.parse('${map['at']}').toUtc(),
      reason: '${map['reason'] ?? 'threshold'}',
      cutoffSeq: _int(map, 'cutoffSeq'),
      summaryChars: _int(map, 'summaryChars'),
    );
  }

  @override
  Future<void> setTrusted(
    String hostId,
    String workspace, {
    required bool trusted,
  }) async {
    await _api.sendJson(
      'PUT',
      '/hosts/$hostId/trust',
      body: {'workspace': workspace, 'trusted': trusted},
    );
  }

  @override
  AppLimits cachedLimits() {
    final raw = _api._globalSettings?['limits'];
    if (raw is! Map) return const AppLimits();
    try {
      return AppLimits.fromJson(jsonEncode(Map<String, dynamic>.from(raw)));
    } on FormatException {
      return const AppLimits();
    }
  }

  @override
  List<String> cachedPinnedModels() => [
    for (final id
        in (_api._globalSettings?['pinnedModels'] as List? ?? const []))
      if (id is String) id,
  ];

  @override
  StepsDisplay cachedStepsDisplay() {
    final raw = _api._globalSettings?['steps'];
    return raw is Map
        ? _steps(Map<String, dynamic>.from(raw))
        : StepsDisplay.defaults;
  }

  @override
  @override
  ReasoningPreference cachedReasoning(String key) =>
      ReasoningPreference.parse(cached(key));

  @override
  String? cached(String key) => switch (key) {
    SettingsRepository.keyDefaultModel =>
      _api._globalSettings?['defaultModel'] as String?,
    SettingsRepository.keyDefaultReasoning =>
      _api._globalSettings?['defaultReasoning'] as String?,
    SettingsRepository.keyMemoryReasoning =>
      _api._globalSettings?['memoryReasoning'] as String?,
    SettingsRepository.keySubagentReasoning =>
      _api._globalSettings?['subagentReasoning'] as String?,
    SettingsRepository.keyFallbackReasoning =>
      _api._globalSettings?['fallbackReasoning'] as String?,
    SettingsRepository.keyAutoModelSelection => _autoSelectionValue(
      _api._globalSettings?['autoModelSelection'],
    ),
    SettingsRepository.keyAutoModelCheap =>
      '${_api._globalSettings?['autoModelCheap'] ?? ''}',
    SettingsRepository.keyAutoModelStrong =>
      '${_api._globalSettings?['autoModelStrong'] ?? ''}',
    SettingsRepository.keyAutoModelThreshold =>
      '${_api._globalSettings?['autoModelThreshold'] ?? SettingsRepository.autoModelDefaultThreshold}',
    SettingsRepository.keyAutoModelDecide =>
      '${_api._globalSettings?['autoModelDecide'] ?? ''}',
    SettingsRepository.keyAutoModelDecideMode =>
      '${_api._globalSettings?['autoModelDecideMode'] ?? AutoModelDecideMode.off.settingValue}',
    SettingsRepository.keyDefaultPolicy =>
      _api._globalSettings?['defaultPolicy'] as String?,
    _ => null,
  };
}

final class _RemotePluginSettings implements plugins.PluginSettings {
  _RemotePluginSettings(this._api, this._pluginId);

  final RemoteAgentApi _api;
  final String _pluginId;

  @override
  Future<Map<String, Object?>> read() async {
    final json = await _api._get('/plugins/$_pluginId/settings');
    return Map<String, Object?>.from(json);
  }

  @override
  Future<void> save(Map<String, Object?> value) async {
    await _api._send(
      'PUT',
      '/plugins/$_pluginId/settings',
      body: {'value': value},
    );
  }

  @override
  Future<bool> hasSecret(String name) async {
    final json = await _api._get(
      '/plugins/$_pluginId/secrets/${Uri.encodeComponent(name)}',
    );
    return json['exists'] == true;
  }

  @override
  Future<void> writeSecret(String name, String? value) async {
    await _api._send(
      'PUT',
      '/plugins/$_pluginId/secrets/${Uri.encodeComponent(name)}',
      body: {'value': value},
    );
  }
}
