import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/locale/locale_controller.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/theme/theme_controller.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/dictation/presentation/widgets/speech_settings_section.dart';
import 'package:probably_works/features/models/presentation/model_format.dart';
import 'package:probably_works/features/models/presentation/widgets/model_picker_dialog.dart';
import 'package:probably_works/features/settings/presentation/bloc/settings_cubit.dart';
import 'package:probably_works/features/settings/presentation/settings_navigation.dart';
import 'package:probably_works/features/settings/presentation/widgets/agent_profiles_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/attachment_limit_fields.dart';
import 'package:probably_works/features/settings/presentation/widgets/attention_digest_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/data_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/device_push_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/host_browser_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/keybindings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/local_models_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/mcp_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/model_setting_field.dart';
import 'package:probably_works/features/settings/presentation/widgets/notification_pause_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/plugin_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/provider_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/push_notifications_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/recent_chats_settings_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/security_audit_section.dart';
import 'package:probably_works/features/settings/presentation/widgets/security_profile_editor.dart';
import 'package:probably_works/features/settings/presentation/widgets/settings_form_row.dart';
import 'package:probably_works/features/settings/presentation/widgets/trusted_devices_section.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_shell.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';

@RoutePage(deferredLoading: true)
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    @PathParam('group') required this.initialGroup,
    super.key,
  });

  /// Начальная группа настроек (например, `safety` при переходе из проекта).
  final String initialGroup;

  @override
  Widget build(BuildContext context) => BlocProvider(
    create: (_) => SettingsCubit(
      getIt<ClientSettings>(),
      ProfileScope.maybeOf(context)?.settingsApi ?? getIt<AgentSettingsApi>(),
      getIt<LocaleController>(),
      getIt<ThemeController>(),
    )..load(),
    child: _SettingsView(initialGroup: initialGroup),
  );
}

/// Группы настроек. На широком экране выбирается одна группа слева, на узком — все группы списком.
enum _Group {
  account,
  agents,
  models,
  interface,
  safety,
  plugins,
  mcp,
  data,
  advanced,
}

class _SettingsView extends StatefulWidget {
  const _SettingsView({required this.initialGroup});

  final String initialGroup;

  @override
  State<_SettingsView> createState() => _SettingsViewState();
}

class _SettingsViewState extends State<_SettingsView> {
  final _denylist = TextEditingController();
  final _limits = TextEditingController();
  final _attachPerMessage = TextEditingController();
  final _attachMaxBytes = TextEditingController();
  final _attachInlineChars = TextEditingController();
  String? _attachError;
  bool _initialized = false;
  var _group = _Group.account;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialGroup;
    settingsRequestedGroup.value = null;
    _group = _groupFromName(initial) ?? _Group.account;
    settingsRequestedGroup.addListener(_onRequestedGroup);
    final requested = settingsRequestedGroup.value;
    if (requested != null) {
      final next = _groupFromName(requested);
      if (next != null) _group = next;
      settingsRequestedGroup.value = null;
    }
  }

  void _onRequestedGroup() {
    final requested = settingsRequestedGroup.value;
    if (requested == null) return;
    final next = _groupFromName(requested);
    settingsRequestedGroup.value = null;
    if (next != null) _selectGroup(context, next);
  }

  /// Показывает «Сохранено», только когда плашку undo не покажут.
  ///
  /// Оба уведомления делят один `ScaffoldMessenger`: второй вызов скрыл бы
  /// «Отменить». Изменения агента и так подтверждает плашка журнала.
  void _onSaved(BuildContext context, SettingsState state) {
    final Object source =
        ProfileScope.maybeOf(context)?.agentApi ?? getIt<AgentApi>();
    final undoApi = source is UndoApi ? source : null;
    if (state.savedAgent && (undoApi?.supportsUndo ?? false)) return;
    AppSnackBar.show(context, AppLocalizations.of(context).settingsSaved);
  }

  @override
  void didUpdateWidget(covariant _SettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = _groupFromName(widget.initialGroup);
    if (next != null && next != _group) {
      _group = next;
    }
  }

  @override
  void dispose() {
    settingsRequestedGroup.removeListener(_onRequestedGroup);
    _denylist.dispose();
    _limits.dispose();
    _attachPerMessage.dispose();
    _attachMaxBytes.dispose();
    _attachInlineChars.dispose();
    super.dispose();
  }

  static _Group? _groupFromName(String? name) => switch (name) {
    'account' => _Group.account,
    'agents' => _Group.agents,
    'models' => _Group.models,
    'interface' => _Group.interface,
    'safety' => _Group.safety,
    'plugins' => _Group.plugins,
    'mcp' => _Group.mcp,
    'data' => _Group.data,
    'advanced' => _Group.advanced,
    _ => null,
  };

  /// Переключает группу и обновляет query-параметр маршрута, чтобы
  /// выбранный раздел сохранялся при перезагрузке страницы.
  void _selectGroup(BuildContext _, _Group group) {
    if (group != _group) setState(() => _group = group);
    _syncGroupRoute(group);
  }

  /// Обновляет путь настроек. Не трогает маршрут, если там уже эта группа.
  void _syncGroupRoute(_Group group) {
    if (widget.initialGroup == group.name) return;
    unawaited(
      AutoTabsRouter.of(context)
          .navigate(SettingsRoute(initialGroup: group.name)),
    );
  }

  void _saveAttachLimits(SettingsCubit cubit, AppLocalizations l10n) {
    final perMessage = int.tryParse(_attachPerMessage.text.trim());
    final maxBytes = int.tryParse(_attachMaxBytes.text.trim());
    final inlineChars = int.tryParse(_attachInlineChars.text.trim());
    if (perMessage == null ||
        perMessage <= 0 ||
        maxBytes == null ||
        maxBytes <= 0 ||
        inlineChars == null ||
        inlineChars <= 0) {
      setState(() => _attachError = l10n.settingsAttachInvalid);
      return;
    }
    setState(() => _attachError = null);
    cubit.saveAttachLimits(
      perMessage: perMessage,
      maxBytes: maxBytes,
      inlineChars: inlineChars,
    );
  }

  /// Закрепления в настройках: тот же диалог, что в композере, с кнопками закрепления.
  void _managePins(
    SettingsState state,
    SettingsCubit cubit,
    ModelCatalogSource source,
  ) {
    unawaited(
      showModelPickerDialog(
        context,
        catalog: source,
        pinned: state.pinnedModels,
        currentId: null,
        onTogglePin: (id) => unawaited(cubit.togglePin(id)),
        // Все модели можно закрепить, в том числе без tool calling: закрепление не выбирает модель.
        requireTools: false,
        managePins: true,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scope = ProfileScope.maybeOf(context);
    final source = scope?.chatApi.models ?? getIt<ChatApi>().models;
    final dataApi = scope?.dataApi ?? getIt<DataApi>();
    final mcpApi = scope?.mcpApi ?? getIt<McpApi>();
    final pluginApi = scope?.pluginApi ?? getIt<PluginApi>();
    final agentApi = scope?.agentApi ?? getIt<AgentApi>();
    final securityAuditApi =
        scope?.securityAuditApi ?? getIt<SecurityAuditApi>();
    final pushApi = scope?.pushApi ?? getIt<PushApi>();
    // Приводим к Object, чтобы проверить необязательные возможности адаптера:
    // сам PushApi их не объявляет, а разные профили реализуют разный набор.
    final Object pushSource = pushApi;
    final devicePushApi = pushSource is DevicePushApi ? pushSource : null;
    final clientDevicesApi = pushSource is ClientDevicesApi ? pushSource : null;
    final deviceTrustApi = pushSource is DeviceTrustApi ? pushSource : null;
    // Пауза и входящие живут на одном адаптере чата: так раздел настроек не
    // делает отдельный HTTP-клиент и видит те же события, что и список чатов.
    final Object attentionSource = scope?.chatApi ?? getIt<ChatApi>();
    final attentionApi = attentionSource is AttentionApi
        ? attentionSource
        : null;
    final pauseApi = attentionSource is AttentionPauseApi
        ? attentionSource
        : null;
    final settingsApi = scope?.settingsApi ?? getIt<AgentSettingsApi>();
    return BlocConsumer<SettingsCubit, SettingsState>(
      listenWhen: (previous, current) => current.saved != previous.saved,
      listener: _onSaved,
      builder: (context, state) {
        if (!_initialized && state.limitsJson.isNotEmpty) {
          _denylist.text = state.denylist;
          _limits.text = state.limitsJson;
          final limits = AppLimits.parse(state.limitsJson);
          _attachPerMessage.text = '${limits.attachmentsPerMessage}';
          _attachMaxBytes.text = '${limits.attachmentMaxBytes}';
          _attachInlineChars.text = '${limits.attachmentInlineChars}';
          _initialized = true;
        }
        final cubit = context.read<SettingsCubit>();
        final titles = <_Group, (String, String)>{
          _Group.account: (
            l10n.settingsGroupAccount,
            l10n.settingsGroupAccountHint,
          ),
          _Group.agents: (
            l10n.settingsGroupAgents,
            l10n.settingsGroupAgentsHint,
          ),
          _Group.models: (
            l10n.settingsGroupModels,
            l10n.settingsGroupModelsHint,
          ),
          _Group.interface: (
            l10n.settingsGroupInterface,
            l10n.settingsGroupInterfaceHint,
          ),
          _Group.safety: (
            l10n.settingsGroupSafety,
            l10n.settingsGroupSafetyHint,
          ),
          _Group.plugins: (
            l10n.settingsGroupPlugins,
            l10n.settingsGroupPluginsHint,
          ),
          _Group.mcp: (l10n.settingsGroupMcp, l10n.settingsGroupMcpHint),
          _Group.data: (l10n.settingsGroupData, l10n.settingsGroupDataHint),
          _Group.advanced: (
            l10n.settingsGroupAdvanced,
            l10n.settingsGroupAdvancedHint,
          ),
        };
        return BackendStatusBuilder(
          builder: (context, status) {
            final offline = status == AgentStatus.offline;
            final available = offline
                ? const [
                    _Group.agents,
                    _Group.interface,
                    _Group.data,
                    _Group.advanced,
                  ]
                : _Group.values;
            final selectedGroup = available.contains(_group)
                ? _group
                : _Group.agents;
            if (offline && widget.initialGroup != selectedGroup.name) {
              // Например, открыли settings/account, а сервер уже offline:
              // переключаем маршрут на доступную секцию.
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) _syncGroupRoute(selectedGroup);
              });
            }
            // Секции строим только для нужной группы: на широком экране
            // открыта одна, а не все сразу. В компактной раскладке группы
            // идут подряд, но каждая собирается в момент показа.
            List<Widget> sectionsFor(_Group group) => switch (group) {
              _Group.account => _accountSections(state, cubit, l10n, source),
              _Group.agents => const [AgentProfilesSection()],
              _Group.models => _modelSections(settingsApi, source),
              _Group.interface => _interfaceSections(
                state,
                cubit,
                l10n,
                pushApi,
                devicePushApi,
                clientDevicesApi,
                deviceTrustApi,
                attentionApi,
                pauseApi,
                offline: offline,
              ),
              _Group.safety => _safetySections(
                state,
                cubit,
                l10n,
                securityAuditApi,
              ),
              _Group.plugins => _pluginSections(pluginApi, agentApi),
              _Group.mcp => _mcpSections(mcpApi),
              _Group.data => _dataSections(dataApi, offline: offline),
              _Group.advanced => _advancedSections(
                context,
                state,
                cubit,
                l10n,
                offline: offline,
              ),
            };
            return AppScaffold(
              appBar: AppBar(
                leading: context.workspaceLayout == .compact
                    ? const WorkspaceLeadingButton()
                    : null,
                title: Text(
                  l10n.settingsTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              body: LayoutBuilder(
                builder: (context, constraints) {
                  final wide = constraints.maxWidth >= AppBreakpoints.medium;
                  if (wide) {
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 240,
                          child: ListView(
                            padding: const EdgeInsets.all(AppSpacing.md),
                            children: [
                              for (final group in available)
                                _GroupTile(
                                  icon: _groupIcon(group),
                                  title: titles[group]!.$1,
                                  selected: group == selectedGroup,
                                  onTap: () => _selectGroup(context, group),
                                ),
                            ],
                          ),
                        ),
                        const VerticalDivider(width: 1),
                        Expanded(
                          child: ListView(
                            padding: const EdgeInsets.all(AppSpacing.xl),
                            children: [
                              Center(
                                child: ConstrainedBox(
                                  constraints: const BoxConstraints(
                                    maxWidth: AppLayout.pageMaxWidth,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      _GroupHeader(
                                        title: titles[selectedGroup]!.$1,
                                        hint: titles[selectedGroup]!.$2,
                                      ),
                                      const SizedBox(height: AppSpacing.xl),
                                      for (final section in sectionsFor(
                                        selectedGroup,
                                      )) ...[
                                        section,
                                        const SizedBox(height: AppSpacing.xl),
                                      ],
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    );
                  }
                  return ListView(
                    padding: const EdgeInsets.all(AppSpacing.lg),
                    children: [
                      Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxWidth: AppLayout.pageMaxWidth,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final group in available) ...[
                                _GroupHeader(
                                  title: titles[group]!.$1,
                                  hint: titles[group]!.$2,
                                ),
                                const SizedBox(height: AppSpacing.lg),
                                for (final section in sectionsFor(group)) ...[
                                  section,
                                  const SizedBox(height: AppSpacing.xl),
                                ],
                                const SizedBox(height: AppSpacing.lg),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                },
              ),
            );
          },
        );
      },
    );
  }

  /// Локальные модели: файлы среды выполнения, отдельно от провайдера.
  List<Widget> _modelSections(AgentSettingsApi settings, ModelStore source) => [
    LocalModelsSection(source: settings.localModels, runtime: source),
  ];

  List<Widget> _accountSections(
    SettingsState state,
    SettingsCubit cubit,
    AppLocalizations l10n,
    ModelCatalogSource source,
  ) {
    final scheme = Theme.of(context).colorScheme;
    final catalog = state.catalog;
    return [
      for (final descriptor in catalog.providers)
        ProviderSection(
          descriptor: descriptor,
          status:
              catalog.providerStatuses[descriptor.id] ??
              LlmProviderStatus(id: descriptor.id),
          runtime: state.runtime,
          modelNames: {
            for (final model in catalog.models)
              if (catalog.descriptorOf(model.id)?.id == descriptor.id)
                model.id: model.name,
          },
          loading: state.providerLoading.contains(descriptor.id),
          error: state.providerErrors[descriptor.id],
          modelCount: catalog.modelCountOf(descriptor.id),
          onLoadModel: cubit.loadModel,
          onUnloadModel: cubit.unloadModel,
          onCheck: () => cubit.checkProvider(descriptor.id),
          onEnabledChanged: (enabled) =>
              cubit.setProviderEnabled(descriptor.id, enabled),
          onBaseUrlSaved: (url) =>
              cubit.saveProviderBaseUrl(descriptor.id, url),
          onApiKeySaved: (key) => cubit.saveProviderApiKey(descriptor.id, key),
          onApiKeyDeleted: () => cubit.deleteProviderApiKey(descriptor.id),
        ),
      AppSection(
        title: l10n.settingsDefaultModel,
        children: [
          ModelSettingField(
            modelId: state.defaultModel,
            reasoning: state.defaultReasoning,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            onSelected: (selection) =>
                cubit.saveDefaultModel(selection.model.id, selection.reasoning),
            onReasoningSelected: (reasoning) =>
                cubit.saveDefaultModel(state.defaultModel, reasoning),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsTitleModel,
        children: [
          // Заголовки чатов работают с любой моделью, поэтому tool calling здесь не требуем.
          ModelSettingField(
            modelId: state.titleModel,
            reasoning: ReasoningPreference.auto,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            requireTools: false,
            showReasoning: false,
            onSelected: (selection) => cubit.saveTitleModel(selection.model.id),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsMemoryModel,
        description: l10n.settingsMemoryModelHint,
        children: [
          ModelSettingField(
            modelId: state.memoryModel,
            reasoning: state.memoryReasoning,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            onSelected: (selection) =>
                cubit.saveMemoryModel(selection.model.id, selection.reasoning),
            onReasoningSelected: (reasoning) =>
                cubit.saveMemoryModel(state.memoryModel, reasoning),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsDictationModel,
        description: l10n.settingsDictationModelHint,
        children: [
          ModelSettingField(
            modelId: state.dictationModel,
            reasoning: state.dictationReasoning,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            onSelected: (selection) => cubit.saveDictationModel(
              selection.model.id,
              selection.reasoning,
            ),
            onReasoningSelected: (reasoning) =>
                cubit.saveDictationModel(state.dictationModel, reasoning),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsSubagentModel,
        description: l10n.settingsSubagentModelHint,
        children: [
          ModelSettingField(
            modelId: state.subagentModel,
            reasoning: state.subagentReasoning,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            onSelected: (selection) => cubit.saveSubagentModel(
              selection.model.id,
              selection.reasoning,
            ),
            onReasoningSelected: (reasoning) =>
                cubit.saveSubagentModel(state.subagentModel, reasoning),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsAutoModel,
        description: l10n.settingsAutoModelHint,
        children: [
          AppChoiceGroup<bool>(
            options: [
              AppChoiceOption(
                value: true,
                title: l10n.settingsAutoModelOn,
                subtitle: l10n.settingsAutoModelOnHint,
              ),
              AppChoiceOption(
                value: false,
                title: l10n.settingsAutoModelOff,
                subtitle: l10n.settingsAutoModelOffHint,
              ),
            ],
            selected: state.autoModelSelection,
            onChanged: cubit.saveAutoModelSelection,
          ),
        ],
      ),
      if (state.autoModelSelection) ...[
        AppSection(
          title: l10n.settingsAutoModelCheap,
          description: l10n.settingsAutoModelCheapHint,
          children: [
            ModelSettingField(
              modelId: state.autoModelCheap,
              reasoning: ReasoningPreference.auto,
              catalog: catalog,
              source: source,
              runtime: cubit.modelRuntime,
              pinned: state.pinnedModels,
              showReasoning: false,
              onSelected: (selection) =>
                  cubit.saveAutoModelCheap(selection.model.id),
            ),
          ],
        ),
        AppSection(
          title: l10n.settingsAutoModelStrong,
          description: l10n.settingsAutoModelStrongHint,
          children: [
            ModelSettingField(
              modelId: state.autoModelStrong,
              reasoning: ReasoningPreference.auto,
              catalog: catalog,
              source: source,
              runtime: cubit.modelRuntime,
              pinned: state.pinnedModels,
              showReasoning: false,
              onSelected: (selection) =>
                  cubit.saveAutoModelStrong(selection.model.id),
            ),
          ],
        ),
        AppSection(
          title: l10n.settingsAutoModelThreshold,
          description: l10n.settingsAutoModelThresholdHint,
          children: [
            AppChoiceGroup<int>(
              options: [
                AppChoiceOption(
                  value: SettingsRepository.autoModelMinThreshold,
                  title: l10n.settingsAutoModelThresholdStrong,
                  subtitle: l10n.settingsAutoModelThresholdStrongHint,
                ),
                AppChoiceOption(
                  value: SettingsRepository.autoModelDefaultThreshold,
                  title: l10n.settingsAutoModelThresholdBalanced,
                  subtitle: l10n.settingsAutoModelThresholdBalancedHint,
                ),
                AppChoiceOption(
                  value: SettingsRepository.autoModelMaxThreshold,
                  title: l10n.settingsAutoModelThresholdCheap,
                  subtitle: l10n.settingsAutoModelThresholdCheapHint,
                ),
              ],
              selected: state.autoModelThreshold
                  .clamp(
                    SettingsRepository.autoModelMinThreshold,
                    SettingsRepository.autoModelMaxThreshold,
                  )
                  .toInt(),
              onChanged: cubit.saveAutoModelThreshold,
            ),
          ],
        ),
        AppSection(
          title: l10n.settingsAutoModelDecideMode,
          description: l10n.settingsAutoModelDecideModeHint,
          children: [
            AppChoiceGroup<AutoModelDecideMode>(
              options: [
                AppChoiceOption(
                  value: AutoModelDecideMode.off,
                  title: l10n.settingsAutoModelDecideOff,
                  subtitle: l10n.settingsAutoModelDecideOffHint,
                ),
                AppChoiceOption(
                  value: AutoModelDecideMode.balanced,
                  title: l10n.settingsAutoModelDecideBalanced,
                  subtitle: l10n.settingsAutoModelDecideBalancedHint,
                ),
                AppChoiceOption(
                  value: AutoModelDecideMode.generous,
                  title: l10n.settingsAutoModelDecideGenerous,
                  subtitle: l10n.settingsAutoModelDecideGenerousHint,
                ),
              ],
              selected: state.autoModelDecideMode,
              onChanged: cubit.saveAutoModelDecideMode,
            ),
          ],
        ),
        if (state.autoModelDecideMode != AutoModelDecideMode.off)
          AppSection(
            title: l10n.settingsAutoModelDecide,
            description: l10n.settingsAutoModelDecideHint,
            children: [
              ModelSettingField(
                modelId: state.autoModelDecide,
                reasoning: ReasoningPreference.auto,
                catalog: catalog,
                source: source,
                runtime: cubit.modelRuntime,
                pinned: state.pinnedModels,
                requireTools: false,
                requireDecisions: true,
                showReasoning: false,
                onSelected: (selection) =>
                    cubit.saveAutoModelDecide(selection.model.id),
              ),
            ],
          ),
      ],
      AppSection(
        title: l10n.settingsFallbackModel,
        description: l10n.settingsFallbackModelHint,
        children: [
          ModelSettingField(
            modelId: state.fallbackModel,
            reasoning: state.fallbackReasoning,
            catalog: catalog,
            source: source,
            runtime: cubit.modelRuntime,
            pinned: state.pinnedModels,
            onSelected: (selection) => cubit.saveFallbackModel(
              selection.model.id,
              selection.reasoning,
            ),
            onReasoningSelected: (reasoning) =>
                cubit.saveFallbackModel(state.fallbackModel, reasoning),
          ),
        ],
      ),
      Row(
        children: [
          OutlinedButton.icon(
            icon: catalog.loading
                ? const SizedBox.square(
                    dimension: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            label: Text(
              l10n.settingsModelsRefresh,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            onPressed: catalog.loading ? null : cubit.refreshModels,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: catalog.error != null
                ? Text(
                    l10n.commonError(catalog.error!),
                    style: TextStyle(color: scheme.error),
                  )
                : Text(
                    catalog.syncedAt == null
                        ? l10n.modelsNeverSynced
                        : l10n.modelsSyncedAt(
                            formatModelSyncTime(catalog.syncedAt!),
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
          ),
        ],
      ),
      AppSection(
        title: l10n.settingsPinnedModels,
        description: l10n.settingsPinnedHint,
        trailing: IconButton(
          icon: const Icon(Icons.edit_outlined),
          tooltip: l10n.settingsPinnedManage,
          onPressed: () => _managePins(state, cubit, source),
        ),
        children: [
          if (state.pinnedModels.isEmpty)
            Text(
              l10n.settingsPinnedEmpty,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            )
          else
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: [
                for (final id in state.pinnedModels)
                  InputChip(
                    label: Text(
                      _modelName(id, catalog),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onDeleted: () => cubit.togglePin(id),
                  ),
              ],
            ),
        ],
      ),
    ];
  }

  List<Widget> _interfaceSections(
    SettingsState state,
    SettingsCubit cubit,
    AppLocalizations l10n,
    PushApi pushApi,
    DevicePushApi? devicePushApi,
    ClientDevicesApi? clientDevicesApi,
    DeviceTrustApi? deviceTrustApi,
    AttentionApi? attentionApi,
    AttentionPauseApi? pauseApi, {
    required bool offline,
  }) => [
    AppSection(
      title: l10n.settingsLanguage,
      children: [
        AppChoiceGroup<String>(
          options: [
            AppChoiceOption(
              value: 'system',
              title: l10n.settingsLanguageSystem,
              subtitle: l10n.settingsLanguageSystemHint,
              icon: Icon(Icons.phone_android_outlined),
            ),
            AppChoiceOption(
              value: 'en',
              title: 'English',
              subtitle: l10n.settingsLanguageEnglishHint,
              icon: Icon(Icons.translate),
            ),
            AppChoiceOption(
              value: 'ru',
              title: 'Русский',
              subtitle: l10n.settingsLanguageRussianHint,
              icon: Icon(Icons.translate),
            ),
          ],
          selected: state.language,
          onChanged: cubit.saveLanguage,
        ),
      ],
    ),
    AppSection(
      title: l10n.settingsTheme,
      description: l10n.settingsThemeHint,
      children: [
        AppChoiceGroup<ThemeMode>(
          options: [
            AppChoiceOption(
              value: ThemeMode.system,
              title: l10n.settingsThemeSystem,
              subtitle: l10n.settingsThemeSystemHint,
              icon: Icon(Icons.brightness_auto_outlined),
            ),
            AppChoiceOption(
              value: ThemeMode.light,
              title: l10n.settingsThemeLight,
              subtitle: l10n.settingsThemeLightHint,
              icon: Icon(Icons.light_mode_outlined),
            ),
            AppChoiceOption(
              value: ThemeMode.dark,
              title: l10n.settingsThemeDark,
              subtitle: l10n.settingsThemeDarkHint,
              icon: Icon(Icons.dark_mode_outlined),
            ),
          ],
          selected: state.themeMode,
          onChanged: cubit.saveThemeMode,
        ),
      ],
    ),
    const SpeechSettingsSection(),
    const RecentChatsSettingsSection(),
    const HostBrowserSettingsSection(),
    const AttentionDigestSettingsSection(),
    AppSection(
      title: l10n.settingsStepsGroup,
      description: l10n.settingsStepsGroupHint,
      children: [
        AppChoiceGroup<bool>(
          options: [
            AppChoiceOption(
              value: true,
              title: l10n.settingsStepsGroupOn,
              subtitle: l10n.settingsStepsGroupOnHint,
            ),
            AppChoiceOption(
              value: false,
              title: l10n.settingsStepsGroupOff,
              subtitle: l10n.settingsStepsGroupOffHint,
            ),
          ],
          selected: state.stepsDisplay.group,
          onChanged: (value) =>
              cubit.saveStepsDisplay(state.stepsDisplay.copyWith(group: value)),
        ),
      ],
    ),
    AppSection(
      title: l10n.settingsStepsExpandWhileActive,
      description: l10n.settingsStepsExpandWhileActiveHint,
      children: [
        AppChoiceGroup<bool>(
          options: [
            AppChoiceOption(
              value: true,
              title: l10n.settingsStepsExpandOn,
              subtitle: l10n.settingsStepsExpandOnHint,
            ),
            AppChoiceOption(
              value: false,
              title: l10n.settingsStepsExpandOff,
              subtitle: l10n.settingsStepsExpandOffHint,
            ),
          ],
          selected: state.stepsDisplay.expandWhileActive,
          onChanged: (value) => cubit.saveStepsDisplay(
            state.stepsDisplay.copyWith(expandWhileActive: value),
          ),
        ),
      ],
    ),
    AppSection(
      title: l10n.settingsStepsThoughts,
      description: l10n.settingsStepsThoughtsHint,
      children: [
        AppChoiceGroup<ThoughtsVisibility>(
          options: [
            AppChoiceOption(
              value: ThoughtsVisibility.current,
              title: l10n.settingsStepsThoughtsCurrent,
              subtitle: l10n.settingsStepsThoughtsCurrentHint,
            ),
            AppChoiceOption(
              value: ThoughtsVisibility.all,
              title: l10n.settingsStepsHide,
              subtitle: l10n.settingsStepsThoughtsHideHint,
            ),
            AppChoiceOption(
              value: ThoughtsVisibility.expanded,
              title: l10n.settingsStepsThoughtsAll,
              subtitle: l10n.settingsStepsThoughtsAllHint,
            ),
          ],
          selected: state.stepsDisplay.thoughts,
          onChanged: (value) => cubit.saveStepsDisplay(
            state.stepsDisplay.copyWith(thoughts: value),
          ),
        ),
      ],
    ),
    AppSection(
      title: l10n.settingsStepsTools,
      description: l10n.settingsStepsToolsHint,
      children: [
        AppChoiceGroup<ToolsVisibility>(
          options: [
            AppChoiceOption(
              value: ToolsVisibility.active,
              title: l10n.settingsStepsToolsActive,
              subtitle: l10n.settingsStepsToolsActiveHint,
            ),
            AppChoiceOption(
              value: ToolsVisibility.all,
              title: l10n.settingsStepsHide,
              subtitle: l10n.settingsStepsToolsHideHint,
            ),
            AppChoiceOption(
              value: ToolsVisibility.expanded,
              title: l10n.settingsStepsToolsAll,
              subtitle: l10n.settingsStepsToolsAllHint,
            ),
          ],
          selected: state.stepsDisplay.tools,
          onChanged: (value) =>
              cubit.saveStepsDisplay(state.stepsDisplay.copyWith(tools: value)),
        ),
      ],
    ),
    if (!offline) PushNotificationsSection(api: pushApi),
    if (!offline && devicePushApi != null && clientDevicesApi != null)
      DevicePushSettingsSection(
        deviceApi: devicePushApi,
        devicesApi: clientDevicesApi,
      ),
    if (!offline && deviceTrustApi != null && clientDevicesApi != null)
      TrustedDevicesSection(
        trustApi: deviceTrustApi,
        devicesApi: clientDevicesApi,
      ),
    if (!offline && attentionApi != null && pauseApi != null)
      NotificationPauseSection(attentionApi: attentionApi, pauseApi: pauseApi),
  ];

  Future<void> _resetSecurityProfile(
    SettingsCubit cubit,
    AppLocalizations l10n,
  ) async {
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.securityResetAllTitle,
      message: l10n.securityResetAllMessage,
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.securityResetAll,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    await cubit.saveSecurityProfile(const SecurityProfile());
  }

  List<Widget> _safetySections(
    SettingsState state,
    SettingsCubit cubit,
    AppLocalizations l10n,
    SecurityAuditApi securityAuditApi,
  ) => [
    AppSection(
      title: l10n.settingsDefaultPolicy,
      children: [
        AppChoiceGroup<PolicyMode>(
          options: [
            AppChoiceOption(
              value: PolicyMode.ask,
              title: l10n.policyAsk,
              subtitle: l10n.policyAskHint,
              icon: Icon(Icons.front_hand_outlined),
            ),
            AppChoiceOption(
              value: PolicyMode.yolo,
              title: l10n.policyYolo,
              subtitle: l10n.policyYoloHint,
              icon: Icon(Icons.bolt_outlined),
            ),
          ],
          selected: state.defaultPolicy,
          onChanged: cubit.saveDefaultPolicy,
        ),
      ],
    ),
    AppSection(
      title: l10n.securityProfileTitle,
      description: l10n.securityProfileHint,
      trailing: TextButton(
        onPressed: () => _resetSecurityProfile(cubit, l10n),
        child: Text(
          l10n.securityResetAll,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      children: [
        SecurityProfileEditor(
          profile: state.securityProfile,
          denylist: state.denylist,
          onChanged: cubit.saveSecurityProfile,
        ),
      ],
    ),
    SecurityAuditSection(api: securityAuditApi),
    AppCard(
      child: SettingsFormRow(
        title: l10n.settingsDenylist,
        description: l10n.settingsDenylistHint,
        action: FilledButton(
          onPressed: () => cubit.saveDenylist(_denylist.text),
          child: Text(
            l10n.commonSave,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        child: AppTextField(
          controller: _denylist,
          minLines: 3,
          maxLines: 8,
          mono: true,
        ),
      ),
    ),
  ];

  List<Widget> _pluginSections(PluginApi pluginApi, AgentApi agentApi) => [
    PluginSettingsSection(api: pluginApi, agentApi: agentApi),
  ];

  List<Widget> _mcpSections(McpApi api) => [McpSettingsSection(api: api)];

  List<Widget> _dataSections(DataApi api, {required bool offline}) => [
    DataSettingsSection(
      api: api,
      offline: offline,
      onReset: () => setState(() => _initialized = false),
    ),
  ];

  List<Widget> _advancedSections(
    BuildContext context,
    SettingsState state,
    SettingsCubit cubit,
    AppLocalizations l10n, {
    required bool offline,
  }) {
    final clientInfo = getIt<ClientInfo>();
    return [
      const KeybindingsSection(),
      if (!offline)
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SettingsFormRow(
                title: l10n.settingsAttachLimits,
                description: l10n.settingsAttachLimitsHint,
                action: FilledButton(
                  onPressed: () => _saveAttachLimits(cubit, l10n),
                  child: Text(
                    l10n.commonSave,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                child: AttachmentLimitFields(
                  perMessage: _attachPerMessage,
                  maxBytes: _attachMaxBytes,
                  inlineChars: _attachInlineChars,
                  error: _attachError,
                ),
              ),
              const Divider(height: AppSpacing.xl),
              SettingsFormRow(
                title: l10n.settingsLimits,
                description: l10n.settingsLimitsHelper,
                action: FilledButton(
                  onPressed: () => cubit.saveLimits(_limits.text),
                  child: Text(
                    l10n.commonSave,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                child: AppTextField(
                  controller: _limits,
                  minLines: 6,
                  maxLines: 16,
                  mono: true,
                  error: state.limitsError ? l10n.settingsLimitsInvalid : null,
                ),
              ),
            ],
          ),
        ),
      AppCard(
        child: SettingsFormRow(
          title: l10n.settingsLicensesTitle,
          description: l10n.settingsLicensesHint,
          action: FilledButton(
            onPressed: () => showLicensePage(
              context: context,
              applicationName: ClientInfo.appName,
              applicationVersion:
                  '${clientInfo.version}+${clientInfo.buildNumber}',
            ),
            child: Text(
              l10n.settingsLicensesOpen,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          child: Text('${clientInfo.version}+${clientInfo.buildNumber}'),
        ),
      ),
    ];
  }

  static IconData _groupIcon(_Group group) => switch (group) {
    _Group.account => Icons.key_outlined,
    _Group.agents => Icons.devices_other_outlined,
    _Group.models => Icons.memory,
    _Group.interface => Icons.translate,
    _Group.safety => Icons.shield_outlined,
    _Group.plugins => Icons.extension_outlined,
    _Group.mcp => Icons.cable_outlined,
    _Group.data => Icons.storage_outlined,
    _Group.advanced => Icons.tune,
  };
}

class _GroupHeader extends StatelessWidget {
  const _GroupHeader({required this.title, required this.hint});

  final String title;
  final String hint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: theme.textTheme.titleLarge,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          hint,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

class _GroupTile extends StatelessWidget {
  const _GroupTile({
    required this.icon,
    required this.title,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xs),
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: AppRadius.mdAll,
        child: InkWell(
          borderRadius: AppRadius.mdAll,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              children: [
                Icon(icon, size: 20),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Подпись закреплённой модели: недоступная или с недоступным провайдером
/// помечается `!`.
String _modelName(String id, ModelCatalogState catalog) {
  final status = catalog.statusOf(id);
  final problem =
      status == ModelStatus.unavailable ||
      status == ModelStatus.providerUnavailable ||
      status == ModelStatus.providerDisabled;
  return problem ? '! ${catalog.nameOf(id)}' : catalog.nameOf(id);
}
