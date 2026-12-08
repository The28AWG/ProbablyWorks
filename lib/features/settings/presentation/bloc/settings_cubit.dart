import 'dart:async';
import 'dart:convert';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:probably_works/app/locale/locale_controller.dart';
import 'package:probably_works/app/theme/theme_controller.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

class SettingsState extends Equatable {
  const SettingsState({
    this.catalog = const ModelCatalogState(),
    this.runtime = const ModelRuntimeState(),
    this.defaultModel = '',
    this.titleModel = '',
    this.memoryModel = '',
    this.dictationModel = '',
    this.subagentModel = '',
    this.fallbackModel = '',
    this.autoModelSelection = false,
    this.autoModelCheap = '',
    this.autoModelStrong = '',
    this.autoModelThreshold = SettingsRepository.autoModelDefaultThreshold,
    this.autoModelDecide = '',
    this.autoModelDecideMode = AutoModelDecideMode.off,
    this.defaultReasoning = ReasoningPreference.auto,
    this.memoryReasoning = ReasoningPreference.auto,
    this.dictationReasoning = ReasoningPreference.auto,
    this.subagentReasoning = ReasoningPreference.auto,
    this.fallbackReasoning = ReasoningPreference.auto,
    this.language = 'system',
    this.themeMode = ThemeMode.system,
    this.defaultPolicy = PolicyMode.ask,
    this.denylist = '',
    this.securityProfile = const SecurityProfile(),
    this.limitsJson = '',
    this.limitsError = false,
    this.pinnedModels = const [],
    this.stepsDisplay = StepsDisplay.defaults,
    this.saved = 0,
    this.savedAgent = false,
    this.providerErrors = const {},
    this.providerLoading = const {},
  });

  /// Каталог моделей: список, статус загрузки, дескрипторы провайдеров
  /// и их статусы.
  final ModelCatalogState catalog;

  /// Состояние загрузки моделей и возможности управления.
  final ModelRuntimeState runtime;

  /// Ошибки сохранения и проверки по id провайдера.
  final Map<String, String> providerErrors;

  /// Провайдеры, для которых идёт сохранение или проверка.
  final Set<String> providerLoading;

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

  /// Модель с Decisions API для уточнения маршрута.
  final String autoModelDecide;

  /// Когда вызывать decide-модель.
  final AutoModelDecideMode autoModelDecideMode;
  final ReasoningPreference defaultReasoning;
  final ReasoningPreference memoryReasoning;
  final ReasoningPreference dictationReasoning;
  final ReasoningPreference subagentReasoning;
  final ReasoningPreference fallbackReasoning;
  final String language;

  /// Тема: системная, светлая или тёмная.
  final ThemeMode themeMode;
  final PolicyMode defaultPolicy;
  final String denylist;

  /// Уровни категорий, команд и аргументов. Встроенный профиль, пока настройка не записана.
  final SecurityProfile securityProfile;
  final String limitsJson;
  final bool limitsError;

  /// Закреплённые id моделей (порядок — порядок добавления).
  final List<String> pinnedModels;

  /// Поведение журнала шагов в чате по умолчанию.
  final StepsDisplay stepsDisplay;

  /// Увеличивается при каждом сохранении: страница показывает снекбар по изменению.
  final int saved;

  /// Сохранение относится к настройкам агента, которые попадают в журнал undo.
  ///
  /// Для них плашку «Сохранено» не показываем: она перекрыла бы «Отменить».
  final bool savedAgent;

  SettingsState copyWith({
    ModelCatalogState? catalog,
    ModelRuntimeState? runtime,
    String? defaultModel,
    String? titleModel,
    String? memoryModel,
    String? dictationModel,
    String? subagentModel,
    String? fallbackModel,
    bool? autoModelSelection,
    String? autoModelCheap,
    String? autoModelStrong,
    int? autoModelThreshold,
    String? autoModelDecide,
    AutoModelDecideMode? autoModelDecideMode,
    ReasoningPreference? defaultReasoning,
    ReasoningPreference? memoryReasoning,
    ReasoningPreference? dictationReasoning,
    ReasoningPreference? subagentReasoning,
    ReasoningPreference? fallbackReasoning,
    String? language,
    ThemeMode? themeMode,
    PolicyMode? defaultPolicy,
    String? denylist,
    SecurityProfile? securityProfile,
    String? limitsJson,
    bool? limitsError,
    List<String>? pinnedModels,
    StepsDisplay? stepsDisplay,
    int? saved,
    bool? savedAgent,
    Map<String, String>? providerErrors,
    Set<String>? providerLoading,
  }) => SettingsState(
    catalog: catalog ?? this.catalog,
    runtime: runtime ?? this.runtime,
    defaultModel: defaultModel ?? this.defaultModel,
    titleModel: titleModel ?? this.titleModel,
    memoryModel: memoryModel ?? this.memoryModel,
    dictationModel: dictationModel ?? this.dictationModel,
    subagentModel: subagentModel ?? this.subagentModel,
    fallbackModel: fallbackModel ?? this.fallbackModel,
    autoModelSelection: autoModelSelection ?? this.autoModelSelection,
    autoModelCheap: autoModelCheap ?? this.autoModelCheap,
    autoModelStrong: autoModelStrong ?? this.autoModelStrong,
    autoModelThreshold: autoModelThreshold ?? this.autoModelThreshold,
    autoModelDecide: autoModelDecide ?? this.autoModelDecide,
    autoModelDecideMode: autoModelDecideMode ?? this.autoModelDecideMode,
    defaultReasoning: defaultReasoning ?? this.defaultReasoning,
    memoryReasoning: memoryReasoning ?? this.memoryReasoning,
    dictationReasoning: dictationReasoning ?? this.dictationReasoning,
    subagentReasoning: subagentReasoning ?? this.subagentReasoning,
    fallbackReasoning: fallbackReasoning ?? this.fallbackReasoning,
    language: language ?? this.language,
    themeMode: themeMode ?? this.themeMode,
    defaultPolicy: defaultPolicy ?? this.defaultPolicy,
    denylist: denylist ?? this.denylist,
    securityProfile: securityProfile ?? this.securityProfile,
    limitsJson: limitsJson ?? this.limitsJson,
    limitsError: limitsError ?? this.limitsError,
    pinnedModels: pinnedModels ?? this.pinnedModels,
    stepsDisplay: stepsDisplay ?? this.stepsDisplay,
    saved: saved ?? this.saved,
    savedAgent: savedAgent ?? this.savedAgent,
    providerErrors: providerErrors ?? this.providerErrors,
    providerLoading: providerLoading ?? this.providerLoading,
  );

  @override
  List<Object?> get props => [
    catalog,
    runtime,
    defaultModel,
    titleModel,
    memoryModel,
    dictationModel,
    subagentModel,
    fallbackModel,
    autoModelSelection,
    autoModelCheap,
    autoModelStrong,
    autoModelThreshold,
    autoModelDecide,
    autoModelDecideMode,
    defaultReasoning,
    memoryReasoning,
    dictationReasoning,
    subagentReasoning,
    fallbackReasoning,
    language,
    themeMode,
    defaultPolicy,
    denylist,
    securityProfile,
    limitsJson,
    limitsError,
    pinnedModels,
    stepsDisplay,
    saved,
    savedAgent,
    providerErrors,
    providerLoading,
  ];
}

class SettingsCubit extends Cubit<SettingsState> {
  SettingsCubit(this._settings, this._agentSettings, this._locale, this._theme)
    : super(const SettingsState());

  final ClientSettings _settings;
  final AgentSettingsApi _agentSettings;
  final LocaleController _locale;
  final ThemeController _theme;
  StreamSubscription<ModelCatalogState>? _catalogSub;
  StreamSubscription<ModelRuntimeState>? _runtimeSub;
  StreamSubscription<List<String>>? _pinsSub;
  StreamSubscription<void>? _settingsSub;

  /// Одно действие пользователя может записать несколько ключей (например,
  /// журнал шагов). Схлопываем их в одно перечитывание.
  Timer? _settingsDebounce;

  /// Источник runtime: страница передаёт его в выбор модели и карточку
  /// провайдера.
  ModelRuntimeSource get modelRuntime => _agentSettings.modelRuntime;

  @override
  Future<void> close() async {
    _settingsDebounce?.cancel();
    await _settingsSub?.cancel();
    await _catalogSub?.cancel();
    await _runtimeSub?.cancel();
    await _pinsSub?.cancel();
    return super.close();
  }

  Future<void> load() async {
    // Локальные настройки доступны и без сервера: язык и тема не зависят от API.
    final language =
        await _settings.read(ClientSettingsKeys.language) ?? 'system';
    final themeMode = ThemeController.modeFrom(
      await _settings.read(ClientSettingsKeys.themeMode),
    );
    if (isClosed) return;
    emit(state.copyWith(language: language, themeMode: themeMode));

    // Изменения из другого окна: перечитываем снимок, но не создаём
    // повторную подписку при каждом обновлении.
    if (_settingsSub == null) {
      final source = _agentSettings;
      if (source is SettingsChangeSource) {
        _settingsSub = source.settingsChanges.listen(_onSettingsChanged);
      }
    }

    final AgentSettingsSnapshot snapshot;
    try {
      snapshot = await _agentSettings.load();
    } on Object {
      // Сервер offline: страница настроек остаётся доступной для профилей
      // и локальных настроек. Удалённые разделы не загружаем.
      return;
    }
    if (isClosed) return;
    emit(
      state.copyWith(
        defaultModel: snapshot.defaultModel,
        titleModel: snapshot.titleModel,
        memoryModel: snapshot.memoryModel,
        dictationModel: snapshot.dictationModel,
        subagentModel: snapshot.subagentModel,
        fallbackModel: snapshot.fallbackModel,
        autoModelSelection: snapshot.autoModelSelection,
        autoModelCheap: snapshot.autoModelCheap,
        autoModelStrong: snapshot.autoModelStrong,
        autoModelThreshold: snapshot.autoModelThreshold,
        autoModelDecide: snapshot.autoModelDecide,
        autoModelDecideMode: snapshot.autoModelDecideMode,
        defaultReasoning: snapshot.defaultReasoning,
        memoryReasoning: snapshot.memoryReasoning,
        dictationReasoning: snapshot.dictationReasoning,
        subagentReasoning: snapshot.subagentReasoning,
        fallbackReasoning: snapshot.fallbackReasoning,
        defaultPolicy: PolicyMode.values.byName(snapshot.defaultPolicy),
        denylist: snapshot.denylist.join('\n'),
        securityProfile: snapshot.securityProfile,
        limitsJson: const JsonEncoder.withIndent('  ')
            .convert(snapshot.limits.toMap()),
        pinnedModels: snapshot.pinnedModels,
        stepsDisplay: snapshot.stepsDisplay,
        catalog: snapshot.catalog,
        runtime: _agentSettings.modelRuntime.runtime,
        language: language,
        themeMode: themeMode,
      ),
    );
    try {
      await _agentSettings.rememberModels([
        snapshot.defaultModel,
        snapshot.titleModel,
        snapshot.memoryModel,
        snapshot.dictationModel,
        snapshot.subagentModel,
        snapshot.fallbackModel,
        snapshot.autoModelCheap,
        snapshot.autoModelStrong,
        snapshot.autoModelDecide,
        ...snapshot.pinnedModels,
      ]);
    } on Object {
      // Кэш моделей — не критичная часть страницы.
    }
    // Кубок могли закрыть, пока читали настройки: подписки после close никто
    // не отменит, а их события придут в закрытый эмиттер.
    if (isClosed) return;
    await _catalogSub?.cancel();
    _catalogSub = _agentSettings.watchCatalog().listen((catalog) {
      if (isClosed) return;
      emit(state.copyWith(catalog: catalog));
    });
    await _runtimeSub?.cancel();
    _runtimeSub = _agentSettings.modelRuntime.watchRuntime().listen((runtime) {
      if (isClosed) return;
      emit(state.copyWith(runtime: runtime));
    });
    await _pinsSub?.cancel();
    _pinsSub = _agentSettings.watchPinnedModels().listen((pinned) {
      if (isClosed) return;
      emit(state.copyWith(pinnedModels: pinned));
    });
    if (!snapshot.catalog.loaded && snapshot.catalog.hasEnabledProvider) {
      await refreshModels();
    }
  }

  /// Настройки изменились — перечитываем снимок с небольшой задержкой, чтобы
  /// несколько ключей одного действия дали одно обновление.
  void _onSettingsChanged(void _) {
    if (isClosed) return;
    _settingsDebounce?.cancel();
    _settingsDebounce = Timer(const Duration(milliseconds: 250), () {
      if (!isClosed) unawaited(load());
    });
  }

  /// Обновляет список моделей из всех провайдеров. Загрузка и ошибка приходят
  /// в состоянии каталога.
  Future<void> refreshModels() async {
    try {
      await _agentSettings.refreshModels();
    } on Object {
      // Ошибка уже в state.catalog.error; повтор запланирован каталогом.
    }
  }

  /// Проверяет доступность провайдера и обновляет его статус в каталоге.
  /// После проверки обновляется и список моделей: сервер мог включиться.
  Future<void> checkProvider(String providerId) async {
    await _changeProvider(providerId, () => Future<void>.value(), save: false);
    await refreshModels();
  }

  /// Сохраняет адрес сервера и перезагружает каталог.
  Future<void> saveProviderBaseUrl(String providerId, String baseUrl) =>
      _changeProvider(
        providerId,
        () => _agentSettings.saveProviderBaseUrl(providerId, baseUrl),
      );

  /// Сохраняет ключ. Провайдер с обязательным ключом сам откатывает
  /// нерабочее значение. Возвращает true, если ключ принят.
  Future<bool> saveProviderApiKey(String providerId, String key) async {
    _setProviderLoading(providerId, true);
    _clearProviderError(providerId);
    try {
      final status = await _agentSettings.saveProviderApiKey(providerId, key);
      _putProviderStatus(status);
      await refreshModels();
      emit(state.copyWith(saved: state.saved + 1, savedAgent: false));
      return true;
    } on Object catch (error) {
      _setProviderError(providerId, _messageOf(error));
      // Ключ мог быть откатан адаптером: забираем актуальные настройки,
      // чтобы маска не показывала отклонённое значение.
      await _refreshProviderConfigs();
      return false;
    } finally {
      _setProviderLoading(providerId, false);
    }
  }

  /// Удаляет ключ провайдера. Адрес и модели остаются.
  Future<void> deleteProviderApiKey(String providerId) => _changeProvider(
    providerId,
    () => _agentSettings.deleteProviderApiKey(providerId),
  );

  /// Включает или выключает провайдера.
  Future<void> setProviderEnabled(String providerId, bool enabled) =>
      _changeProvider(
        providerId,
        () => _agentSettings.setProviderEnabled(providerId, enabled),
      );

  /// Общая обёртка изменения настроек провайдера: сохранение, проверка
  /// и обновление каталога. Ошибка остаётся в карточке провайдера.
  Future<void> _changeProvider(
    String providerId,
    Future<void> Function() action, {
    bool save = true,
  }) async {
    _setProviderLoading(providerId, true);
    _clearProviderError(providerId);
    try {
      await action();
      final status = await _agentSettings.checkProvider(providerId);
      _putProviderStatus(status);
      if (save) {
        await refreshModels();
        emit(state.copyWith(saved: state.saved + 1, savedAgent: false));
      }
    } on Object catch (error) {
      _setProviderError(providerId, _messageOf(error));
    } finally {
      _setProviderLoading(providerId, false);
    }
  }

  /// Загружает модель из карточки провайдера. Ошибка остаётся в
  /// `providerErrors` и показывается тем же баннером, что и ошибка проверки.
  Future<void> loadModel(String modelId) =>
      _changeRuntime(modelId, (runtime) => runtime.loadModel(modelId));

  /// Выгружает модель из карточки провайдера.
  Future<void> unloadModel(String modelId) =>
      _changeRuntime(modelId, (runtime) => runtime.unloadModel(modelId));

  Future<void> _changeRuntime(
    String modelId,
    Future<void> Function(ModelRuntimeSource runtime) action,
  ) async {
    final providerId = state.catalog.descriptorOf(modelId)?.id;
    if (providerId == null) return;
    _setProviderLoading(providerId, true);
    _clearProviderError(providerId);
    try {
      await action(_agentSettings.modelRuntime);
    } on Object catch (error) {
      _setProviderError(providerId, _messageOf(error));
    } finally {
      _setProviderLoading(providerId, false);
    }
  }

  void _putProviderStatus(LlmProviderStatus status) {
    final merged = mergeProviderStatus(
      state.catalog.providerStatuses[status.id],
      status,
    );
    emit(
      state.copyWith(
        catalog: state.catalog.copyWith(
          providerStatuses: {
            ...state.catalog.providerStatuses,
            merged.id: merged,
          },
        ),
      ),
    );
  }

  void _setProviderLoading(String providerId, bool loading) {
    final next = {...state.providerLoading};
    if (loading) {
      next.add(providerId);
    } else {
      next.remove(providerId);
    }
    emit(state.copyWith(providerLoading: next));
  }

  void _setProviderError(String providerId, String message) {
    emit(
      state.copyWith(
        providerErrors: {...state.providerErrors, providerId: message},
      ),
    );
  }

  void _clearProviderError(String providerId) {
    if (!state.providerErrors.containsKey(providerId)) return;
    final next = {...state.providerErrors}..remove(providerId);
    emit(state.copyWith(providerErrors: next));
  }

  /// Перечитывает настройки провайдеров без сети и обновляет статусы,
  /// сохраняя уже полученные метаданные ключа.
  Future<void> _refreshProviderConfigs() async {
    try {
      final statuses = await _agentSettings.providerStatuses();
      final next = {...state.catalog.providerStatuses};
      for (final status in statuses) {
        next[status.id] = mergeProviderStatus(next[status.id], status);
      }
      emit(
        state.copyWith(catalog: state.catalog.copyWith(providerStatuses: next)),
      );
    } on Object {
      // Статус обновится при следующей загрузке настроек.
    }
  }

  Future<void> saveDefaultModel(
    String id,
    ReasoningPreference reasoning,
  ) async {
    await _agentSettings.writeSettings({
      SettingsRepository.keyDefaultModel: id,
      SettingsRepository.keyDefaultReasoning: reasoning.name,
    });
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        defaultModel: id,
        defaultReasoning: reasoning,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveTitleModel(String id) async {
    await _agentSettings.writeSetting(SettingsRepository.keyTitleModel, id);
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(titleModel: id, saved: state.saved + 1, savedAgent: true),
    );
  }

  Future<void> saveMemoryModel(String id, ReasoningPreference reasoning) async {
    await _agentSettings.writeSettings({
      SettingsRepository.keyMemoryModel: id,
      SettingsRepository.keyMemoryReasoning: reasoning.name,
    });
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        memoryModel: id,
        memoryReasoning: reasoning,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveDictationModel(
    String id,
    ReasoningPreference reasoning,
  ) async {
    await _agentSettings.writeSettings({
      SettingsRepository.keyDictationModel: id,
      SettingsRepository.keyDictationReasoning: reasoning.name,
    });
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        dictationModel: id,
        dictationReasoning: reasoning,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveSubagentModel(
    String id,
    ReasoningPreference reasoning,
  ) async {
    await _agentSettings.writeSettings({
      SettingsRepository.keySubagentModel: id,
      SettingsRepository.keySubagentReasoning: reasoning.name,
    });
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        subagentModel: id,
        subagentReasoning: reasoning,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveFallbackModel(
    String id,
    ReasoningPreference reasoning,
  ) async {
    await _agentSettings.writeSettings({
      SettingsRepository.keyFallbackModel: id,
      SettingsRepository.keyFallbackReasoning: reasoning.name,
    });
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        fallbackModel: id,
        fallbackReasoning: reasoning,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelSelection(bool enabled) async {
    await _agentSettings.writeSetting(
      SettingsRepository.keyAutoModelSelection,
      enabled ? 'yes' : null,
    );
    emit(
      state.copyWith(
        autoModelSelection: enabled,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelCheap(String id) async {
    await _agentSettings.writeSetting(SettingsRepository.keyAutoModelCheap, id);
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        autoModelCheap: id,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelStrong(String id) async {
    await _agentSettings.writeSetting(
      SettingsRepository.keyAutoModelStrong,
      id,
    );
    await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        autoModelStrong: id,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelThreshold(int value) async {
    final threshold = value
        .clamp(
          SettingsRepository.autoModelMinThreshold,
          SettingsRepository.autoModelMaxThreshold,
        )
        .toInt();
    await _agentSettings.writeSetting(
      SettingsRepository.keyAutoModelThreshold,
      '$threshold',
    );
    emit(
      state.copyWith(
        autoModelThreshold: threshold,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelDecide(String id) async {
    await _agentSettings.writeSetting(
      SettingsRepository.keyAutoModelDecide,
      id,
    );
    if (id.isNotEmpty) await _agentSettings.rememberModels([id]);
    emit(
      state.copyWith(
        autoModelDecide: id,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveAutoModelDecideMode(AutoModelDecideMode mode) async {
    await _agentSettings.writeSetting(
      SettingsRepository.keyAutoModelDecideMode,
      mode.settingValue,
    );
    emit(
      state.copyWith(
        autoModelDecideMode: mode,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveLanguage(String code) async {
    await _settings.write(ClientSettingsKeys.language, code);
    _locale.apply(code);
    emit(
      state.copyWith(language: code, saved: state.saved + 1, savedAgent: false),
    );
  }

  Future<void> saveThemeMode(ThemeMode mode) async {
    await _settings.write(ClientSettingsKeys.themeMode, mode.name);
    _theme.apply(mode);
    emit(
      state.copyWith(
        themeMode: mode,
        saved: state.saved + 1,
        savedAgent: false,
      ),
    );
  }

  Future<void> saveDefaultPolicy(PolicyMode mode) async {
    await _agentSettings.writeSetting(
      SettingsRepository.keyDefaultPolicy,
      mode.name,
    );
    emit(
      state.copyWith(
        defaultPolicy: mode,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveStepsDisplay(StepsDisplay value) async {
    await _agentSettings.saveStepsDisplay(value);
    emit(
      state.copyWith(
        stepsDisplay: value,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> togglePin(String modelId) async {
    final pins = [...state.pinnedModels];
    if (!pins.remove(modelId)) pins.add(modelId);
    if (pins.contains(modelId)) await _agentSettings.rememberModels([modelId]);
    await _agentSettings.savePinnedModels(pins);
    emit(
      state.copyWith(
        pinnedModels: pins,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  /// Лимиты вложений меняют только свои поля; остальные лимиты сохраняются как есть.
  Future<void> saveAttachLimits({
    required int perMessage,
    required int maxBytes,
    required int inlineChars,
  }) async {
    final current = _parseLimits(state.limitsJson) ?? const AppLimits();
    final limits = current.copyWith(
      attachmentsPerMessage: perMessage,
      attachmentMaxBytes: maxBytes,
      attachmentInlineChars: inlineChars,
    );
    await _agentSettings.saveLimits(limits);
    emit(
      state.copyWith(
        limitsJson: const JsonEncoder.withIndent('  ').convert(limits.toMap()),
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  Future<void> saveDenylist(String text) async {
    final patterns = text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    await _agentSettings.saveDenylist(patterns);
    emit(
      state.copyWith(
        denylist: patterns.join('\n'),
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  /// Записывает уровни команд и увеличивает счётчик сохранения.
  Future<void> saveSecurityProfile(SecurityProfile profile) async {
    await _agentSettings.saveSecurityProfile(profile);
    emit(
      state.copyWith(
        securityProfile: profile,
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  /// Лимиты: JSON проверяется до сохранения. Жёсткие правила (Policy, host key) настройками не отключаются.
  Future<void> saveLimits(String text) async {
    final parsed = _parseLimits(text);
    if (parsed == null) {
      emit(state.copyWith(limitsError: true));
      return;
    }
    await _agentSettings.saveLimits(parsed);
    emit(
      state.copyWith(
        limitsError: false,
        limitsJson: const JsonEncoder.withIndent('  ').convert(parsed.toMap()),
        saved: state.saved + 1,
        savedAgent: true,
      ),
    );
  }

  AppLimits? _parseLimits(String text) {
    try {
      return AppLimits.parse(text);
    } on FormatException {
      return null;
    }
  }

  /// Возвращает клиентские предпочтения к значениям по умолчанию.
  ///
  /// Язык и тема применяются сразу. Ширину панели, горячие клавиши и
  /// видимость недавних чатов в памяти сбрасывает экран: у них свои владельцы
  /// состояния. Подключения к агентам и их токены не затрагиваются.
  Future<void> resetClientPreferences() async {
    for (final key in ClientSettingsKeys.interfacePreferences) {
      await _settings.write(key, null);
    }
    _locale.apply(null);
    _theme.apply(ThemeMode.system);
    emit(state.copyWith(language: 'system', themeMode: ThemeMode.system));
  }

  /// Перечитывает настройки после сброса на стороне агента.
  Future<void> reload() => load();

  static String _messageOf(Object error) =>
      error is AppFailure ? error.message : '$error';
}
