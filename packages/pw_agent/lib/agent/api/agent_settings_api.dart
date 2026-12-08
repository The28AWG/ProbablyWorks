import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

/// Снимок настроек агента. Язык и тема сюда не входят: это настройки клиента.
final class AgentSettingsSnapshot {
  const AgentSettingsSnapshot({
    required this.defaultModel,
    required this.titleModel,
    required this.memoryModel,
    required this.dictationModel,
    required this.subagentModel,
    required this.fallbackModel,
    required this.defaultReasoning,
    this.autoModelSelection = false,
    this.autoModelCheap = '',
    this.autoModelStrong = '',
    this.autoModelThreshold = SettingsRepository.autoModelDefaultThreshold,
    this.autoModelDecide = '',
    this.autoModelDecideMode = AutoModelDecideMode.off,
    required this.memoryReasoning,
    required this.dictationReasoning,
    required this.subagentReasoning,
    required this.fallbackReasoning,
    required this.defaultPolicy,
    required this.denylist,
    required this.securityProfile,
    required this.limits,
    required this.pinnedModels,
    required this.stepsDisplay,
    required this.catalog,
  });

  final String defaultModel;
  final String titleModel;
  final String memoryModel;

  /// Модель редактора диктовки без рук. Пусто — служебная цепочка памяти.
  final String dictationModel;
  final String subagentModel;
  final String fallbackModel;

  /// Автоматический выбор модели по сложности задачи для чатов в режиме «Auto».
  final bool autoModelSelection;

  /// Дешёвая модель для рутины; пусто — модель по умолчанию.
  final String autoModelCheap;

  /// Сильная модель для сложных задач; пусто — автоматический выбор выключен.
  final String autoModelStrong;

  /// Порог сложности, при котором выбирается сильная модель.
  final int autoModelThreshold;

  /// Модель с Decisions API; пусто — без decide-вызова.
  final String autoModelDecide;

  /// Когда спрашивать decide-модель.
  final AutoModelDecideMode autoModelDecideMode;

  final ReasoningPreference defaultReasoning;
  final ReasoningPreference memoryReasoning;
  final ReasoningPreference dictationReasoning;
  final ReasoningPreference subagentReasoning;
  final ReasoningPreference fallbackReasoning;
  final String defaultPolicy;
  final List<String> denylist;
  final SecurityProfile securityProfile;
  final AppLimits limits;
  final List<String> pinnedModels;
  final StepsDisplay stepsDisplay;

  /// Каталог содержит дескрипторы провайдеров и их статусы. Отдельных
  /// полей под конкретного провайдера в снимке нет.
  final ModelCatalogState catalog;
}

/// Настройки провайдеров, общие для локального и удалённого агента.
///
/// Один интерфейс на всех провайдеров: новый провайдер не добавляет
/// методов в API, сервер и клиент. id приходит из
/// [LlmProviderDescriptor.id].
abstract interface class LlmProviderSettingsApi {
  /// Статусы без обращения к сети: включённость, адрес, наличие ключа.
  Future<List<LlmProviderStatus>> providerStatuses();

  /// Проверка одного провайдера с обращением к сервису.
  Future<LlmProviderStatus> checkProvider(String providerId);

  /// Сохраняет адрес сервера. Null или пустая строка — значение по умолчанию.
  Future<void> saveProviderBaseUrl(String providerId, String? baseUrl);

  /// Сохраняет ключ и возвращает статус после проверки.
  ///
  /// Провайдер с обязательным ключом не принимает нерабочий ключ: прежнее
  /// значение восстанавливается, наружу уходит [AppFailure].
  Future<LlmProviderStatus> saveProviderApiKey(String providerId, String key);

  /// Удаляет ключ. Адрес и остальные настройки сохраняются.
  Future<void> deleteProviderApiKey(String providerId);

  /// Включает или выключает провайдера.
  Future<void> setProviderEnabled(String providerId, bool enabled);
}

/// Настройки конкретного агента. Локальный адаптер пишет в БД и SecretStore,
/// удалённый — в API профиля.
abstract interface class AgentSettingsApi implements LlmProviderSettingsApi {
  Future<AgentSettingsSnapshot> load();
  Stream<ModelCatalogState> watchCatalog();

  /// Состояние моделей и управление загрузкой. Провайдеры без runtime
  /// возвращают пустое состояние.
  ModelRuntimeSource get modelRuntime;

  /// Файлы локальных моделей и их параметры. Не зависит от того, включён ли
  /// провайдер `llamadart`: средой можно управлять всегда.
  LocalModelsSource get localModels;
  Stream<List<String>> watchPinnedModels();

  /// Изменяющие методы принимают необязательный [origin] для журнала undo.
  /// Удалённый клиент его не передаёт: сервер подписывает действие своей
  /// сессией, а клиент не выбирает, с какого устройства он выглядит.
  Future<void> writeSetting(String key, String? value, {ActionOrigin? origin});

  /// Записывает несколько ключей как одно действие.
  ///
  /// Журнал undo хранит общий снимок, поэтому «Отменить» возвращает все
  /// значения сразу. Нужно выбору модели: её id и режим рассуждения — одна
  /// настройка для пользователя, и отмена половины выглядела бы поломкой.
  Future<void> writeSettings(
    Map<String, String?> values, {
    ActionOrigin? origin,
  });

  Future<void> saveStepsDisplay(StepsDisplay value, {ActionOrigin? origin});
  Future<void> savePinnedModels(List<String> ids, {ActionOrigin? origin});
  Future<void> saveDenylist(List<String> patterns, {ActionOrigin? origin});
  Future<void> saveSecurityProfile(
    SecurityProfile profile, {
    ActionOrigin? origin,
  });
  Future<void> saveLimits(AppLimits limits, {ActionOrigin? origin});

  Future<void> refreshModels();
  Future<void> rememberModels(List<String> ids);
}

/// Поток изменений настроек, в том числе сделанных другим клиентом.
abstract interface class SettingsChangeSource implements AgentSettingsApi {
  Stream<void> get settingsChanges;
}
