import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/agent/undo/action_undo_service.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/llm_provider_registry.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_agent/providers/ai/model_runtime_service.dart';
import 'package:pw_agent/providers/ai/provider_settings_store.dart';

/// Локальные настройки агента.
@LazySingleton(as: AgentSettingsApi)
final class LocalAgentSettingsApi
    implements AgentSettingsApi, SettingsChangeSource {
  LocalAgentSettingsApi(
    this._settings,
    this._catalog,
    this._registry,
    this._providers,
    this._runtime,
    this._localModels, [
    this._undo,
  ]);

  final SettingsRepository _settings;
  final ModelCatalogService _catalog;
  final LlmProviderRegistry _registry;
  final LlmProviderSettingsStore _providers;
  final ModelRuntimeService _runtime;
  final LocalModelsSource _localModels;

  /// Журнал undo. Null в узких тестах без DI: настройки сохраняются, но
  /// кнопка «Отменить» не появляется.
  final ActionUndoService? _undo;

  @override
  ModelRuntimeSource get modelRuntime => _runtime;

  @override
  LocalModelsSource get localModels => _localModels;

  @override
  Future<AgentSettingsSnapshot> load() async {
    // Конфиг провайдеров нужен до первого кадра настроек: без сети.
    await _catalog.loadProviderConfigs();
    return AgentSettingsSnapshot(
      defaultModel:
          await _settings.read(SettingsRepository.keyDefaultModel) ?? '',
      titleModel: await _settings.read(SettingsRepository.keyTitleModel) ?? '',
      memoryModel:
          await _settings.read(SettingsRepository.keyMemoryModel) ?? '',
      dictationModel:
          await _settings.read(SettingsRepository.keyDictationModel) ?? '',
      subagentModel:
          await _settings.read(SettingsRepository.keySubagentModel) ?? '',
      fallbackModel:
          await _settings.read(SettingsRepository.keyFallbackModel) ?? '',
      autoModelSelection:
          await _settings.read(SettingsRepository.keyAutoModelSelection) ==
          'yes',
      autoModelCheap:
          await _settings.read(SettingsRepository.keyAutoModelCheap) ?? '',
      autoModelStrong:
          await _settings.read(SettingsRepository.keyAutoModelStrong) ?? '',
      autoModelThreshold: await _settings.readAutoModelThreshold(),
      autoModelDecide:
          await _settings.read(SettingsRepository.keyAutoModelDecide) ?? '',
      autoModelDecideMode: await _settings.readAutoModelDecideMode(),
      defaultReasoning: await _settings.readReasoning(
        SettingsRepository.keyDefaultReasoning,
      ),
      memoryReasoning: await _settings.readReasoning(
        SettingsRepository.keyMemoryReasoning,
      ),
      dictationReasoning: await _settings.readReasoning(
        SettingsRepository.keyDictationReasoning,
      ),
      subagentReasoning: await _settings.readReasoning(
        SettingsRepository.keySubagentReasoning,
      ),
      fallbackReasoning: await _settings.readReasoning(
        SettingsRepository.keyFallbackReasoning,
      ),
      defaultPolicy:
          await _settings.read(SettingsRepository.keyDefaultPolicy) ?? 'ask',
      denylist: await _settings.readDenylist(),
      securityProfile: await _settings.readSecurityProfile(),
      limits: await _settings.limits(),
      pinnedModels: await _settings.readPinnedModels(),
      stepsDisplay: await _settings.readStepsDisplay(),
      catalog: _catalog.state,
    );
  }

  @override
  Stream<ModelCatalogState> watchCatalog() => _catalog.watch();

  @override
  Stream<void> get settingsChanges => _settings.changes;

  @override
  Stream<List<String>> watchPinnedModels() => _settings
      .watch(SettingsRepository.keyPinnedModels)
      .asyncMap((_) => _settings.readPinnedModels());

  @override
  Future<void> writeSetting(
    String key,
    String? value, {
    ActionOrigin? origin,
  }) => writeSettings({key: value}, origin: origin);

  @override
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  }) async {
    if (values.isEmpty) return;
    final previous = <String, String?>{
      for (final key in values.keys) key: await _settings.read(key),
    };
    // Все ключи одного действия фиксируются вместе: половина выбора модели
    // после сбоя выглядела бы как случайная настройка.
    await _settings.transaction(() async {
      for (final entry in values.entries) {
        await _settings.write(entry.key, entry.value);
      }
    });
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsKeysTarget(values.keys),
      previous: {'values': previous},
      origin: origin,
    );
  }

  @override
  Future<void> saveStepsDisplay(
    StepsDisplay value, {
    ActionOrigin? origin,
  }) async {
    final previous = await _settings.readStepsDisplay();
    await _settings.saveStepsDisplay(value);
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsStepsTarget,
      previous: {
        'group': previous.group,
        'expandWhileActive': previous.expandWhileActive,
        'thoughts': previous.thoughts.name,
        'tools': previous.tools.name,
      },
      origin: origin,
    );
  }

  @override
  Future<void> savePinnedModels(
    List<String> ids, {
    ActionOrigin? origin,
  }) async {
    final previous = await _settings.readPinnedModels();
    await _settings.savePinnedModels(ids);
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsPinnedTarget,
      previous: {'value': previous},
      origin: origin,
    );
  }

  @override
  Future<void> saveDenylist(
    List<String> patterns, {
    ActionOrigin? origin,
  }) async {
    final previous = await _settings.readDenylist();
    await _settings.saveDenylist(patterns);
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsDenylistTarget,
      previous: {'value': previous},
      origin: origin,
    );
  }

  @override
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  }) async {
    final previous = (await _settings.readSecurityProfile()).encode();
    await _settings.saveSecurityProfile(profile);
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsSecurityTarget,
      previous: {'value': previous},
      origin: origin,
    );
  }

  @override
  Future<void> saveLimits(AppLimits limits, {ActionOrigin? origin}) async {
    final previous = (await _settings.limits()).toMap();
    await _settings.saveLimits(limits);
    await _undo?.recordSettingChange(
      targetId: ActionUndoService.settingsLimitsTarget,
      previous: {'value': previous},
      origin: origin,
    );
  }

  @override
  Future<void> refreshModels() => _catalog.refresh();

  @override
  Future<void> rememberModels(List<String> ids) => _catalog.remember(ids);

  @override
  Future<List<LlmProviderStatus>> providerStatuses() =>
      _registry.configStatuses();

  @override
  Future<LlmProviderStatus> checkProvider(String providerId) async {
    final status = await _catalog.checkProvider(providerId);
    if (status == null) {
      throw LlmFailure('Unknown AI provider: $providerId');
    }
    return status;
  }

  @override
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl) async {
    final descriptor = _descriptorOf(providerId);
    await _providers.saveBaseUrl(descriptor, baseUrl);
    await _catalog.loadProviderConfigs(shared: true);
    await _runtime.restartProvider(providerId);
  }

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    final descriptor = _descriptorOf(providerId);
    final previous = (await _providers.read(descriptor)).apiKey;
    await _providers.saveApiKey(descriptor, key);
    final status = await _catalog.checkProvider(providerId);
    if (descriptor.requiresApiKey &&
        (status == null || !status.apiKeySet || status.error != null)) {
      await _restoreKey(descriptor, previous);
      await _catalog.loadProviderConfigs(shared: true);
      throw LlmFailure(status?.error ?? 'The API key was rejected');
    }
    await _catalog.loadProviderConfigs(shared: true);
    await _runtime.restartProvider(providerId);
    return status ?? await _providers.readStatus(descriptor);
  }

  @override
  Future<void> deleteProviderApiKey(String providerId) async {
    final descriptor = _descriptorOf(providerId);
    await _providers.deleteApiKey(descriptor);
    await _catalog.loadProviderConfigs(shared: true);
    await _runtime.restartProvider(providerId);
  }

  @override
  Future<void> setProviderEnabled(String providerId, bool enabled) async {
    final descriptor = _descriptorOf(providerId);
    await _providers.setEnabled(descriptor, enabled);
    await _catalog.loadProviderConfigs(shared: true);
    await _runtime.restartProvider(providerId);
  }

  LlmProviderDescriptor _descriptorOf(String providerId) {
    final descriptor = _registry.descriptorById(providerId);
    if (descriptor == null) {
      throw LlmFailure('Unknown AI provider: $providerId');
    }
    return descriptor;
  }

  /// Возвращает прежний ключ после отказа сервиса. Пустой ключ удаляется.
  Future<void> _restoreKey(
    LlmProviderDescriptor descriptor,
    String? previous,
  ) async {
    if (previous == null || previous.isEmpty) {
      await _providers.deleteApiKey(descriptor);
    } else {
      await _providers.saveApiKey(descriptor, previous);
    }
  }
}
