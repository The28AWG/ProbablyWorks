/// Раздел настроек локальной диктовки.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_model_labels.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_catalog_error.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_status.dart';
import 'package:probably_works/features/dictation/presentation/widgets/hugging_face_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';

/// Модели диктовки и состояние микрофона.
///
/// Файлы моделей принадлежат хосту агента, а микрофон — текущему устройству.
/// Раздел показывает обе стороны и доступен даже без активного чата.
class SpeechSettingsSection extends StatelessWidget {
  const SpeechSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final cubit = DictationScope.maybeOf(context);
    if (cubit == null) return const SizedBox.shrink();
    return BlocProvider.value(
      value: cubit,
      child: BlocBuilder<DictationCubit, DictationState>(
        builder: (context, state) => _buildSection(context, cubit, state),
      ),
    );
  }

  Widget _buildSection(
    BuildContext context,
    DictationCubit cubit,
    DictationState state,
  ) {
    final l10n = AppLocalizations.of(context);
    final catalog = state.catalog;
    return AppSection(
      title: l10n.dictationTitle,
      description: l10n.dictationDescription,
      children: [
        _MicrophoneStatus(state: state, cubit: cubit),
        if (state.catalog?.supportsDictationEditing ?? false)
          _DictationSwitch(
            title: l10n.dictationSmartTitle,
            hint: l10n.dictationSmartHint,
            value: state.smartEditing,
            onChanged: (value) => unawaited(cubit.setSmartEditing(value)),
          ),
        _DictationSwitch(
          title: l10n.dictationDebugTitle,
          hint: l10n.dictationDebugHint,
          value: state.debugEnabled,
          onChanged: (value) => unawaited(cubit.setDebugEnabled(value)),
        ),
        if (state.catalogError case final error?)
          DictationCatalogError(message: error, retry: cubit.refreshCatalog),
        if (state.modelActionError case final error?)
          DictationCatalogError(message: error),
        if (catalog?.supportsModelManifests ?? false)
          OutlinedButton.icon(
            onPressed: () =>
                unawaited(showHuggingFaceModelDialog(context, cubit)),
            icon: const Icon(Icons.add, size: 18),
            label: Text(
              l10n.dictationAddFromHuggingFace,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        if (catalog == null) ...[
          if (state.catalogError == null)
            const Padding(
              padding: EdgeInsets.all(AppSpacing.lg),
              child: Center(child: CircularProgressIndicator()),
            ),
        ] else if (!catalog.supported)
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationUnsupported,
          )
        else if (catalog.models.isEmpty)
          AppEmptyState(
            icon: Icons.record_voice_over_outlined,
            title: l10n.dictationNoModelsTitle,
            message: catalog.supportsModelManifests
                ? l10n.dictationNoModelsMessage
                : null,
          )
        else
          for (final model in catalog.models) ...[
            _SpeechModelCard(
              model: model,
              selected: model.id == catalog.selectedId,
              supportsModelManifests: catalog.supportsModelManifests,
              cubit: cubit,
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
      ],
    );
  }
}

/// Переключатель настройки диктовки с заголовком и пояснением.
class _DictationSwitch extends StatelessWidget {
  const _DictationSwitch({
    required this.title,
    required this.hint,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String hint;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: theme.textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  hint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _SpeechModelCard extends StatelessWidget {
  const _SpeechModelCard({
    required this.model,
    required this.selected,
    required this.supportsModelManifests,
    required this.cubit,
  });

  final SpeechModelInfo model;
  final bool selected;
  final bool supportsModelManifests;
  final DictationCubit cubit;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final languages = model.languages.isEmpty
        ? l10n.dictationLanguageAuto
        : model.languages.join(', ');
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: AppRadius.mdAll,
        border: Border.all(
          color: selected ? scheme.primary : Colors.transparent,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        model.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall,
                      ),
                      Text(
                        model.hasManifest
                            ? '${speechFamilyLabel(l10n, model.manifest.family)} · $languages'
                            : languages,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (selected)
                  Padding(
                    padding: const EdgeInsets.only(left: AppSpacing.sm),
                    child: Icon(
                      Icons.check_circle,
                      color: scheme.primary,
                      size: 20,
                    ),
                  )
                else if (model.installed &&
                    model.kind == SpeechModelKind.streaming)
                  TextButton(
                    onPressed: () => unawaited(cubit.selectModel(model.id)),
                    child: Text(l10n.dictationUseModel),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            DictationModelStatus(
              model: model,
              supportsModelManifests: supportsModelManifests,
              actions: DictationModelActions(
                onDownload: () => unawaited(cubit.installModel(model.id)),
                onCancelDownload: () =>
                    unawaited(cubit.cancelInstall(model.id)),
                onValidate: () => unawaited(cubit.validateModel(model.id)),
                onDelete: () => unawaited(_delete(context, cubit, model)),
                onEdit: () => unawaited(
                  showHuggingFaceModelDialog(
                    context,
                    cubit,
                    manifest: model.manifest,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _delete(
    BuildContext context,
    DictationCubit cubit,
    SpeechModelInfo model,
  ) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.dictationDeleteTitle(model.title),
      message: l10n.dictationDeleteMessage,
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.commonDelete,
      destructive: true,
    );
    if (confirmed) await cubit.removeModel(model.id);
  }
}

class _MicrophoneStatus extends StatelessWidget {
  const _MicrophoneStatus({required this.state, required this.cubit});

  final DictationState state;
  final DictationCubit cubit;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final microphone = state.microphone;
    if (microphone.checking) {
      return const LinearProgressIndicator();
    }
    if (!microphone.permission) {
      return AppBanner(
        margin: EdgeInsets.zero,
        tone: AppTone.warning,
        icon: Icons.mic_off_outlined,
        message: l10n.dictationPermissionDenied,
        action: TextButton(
          onPressed: () => unawaited(cubit.requestMicrophone()),
          child: Text(
            l10n.dictationAllowMicrophone,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    if (microphone.devices.isEmpty) {
      return AppBanner(
        margin: EdgeInsets.zero,
        tone: AppTone.warning,
        icon: Icons.mic_off_outlined,
        message: l10n.dictationMicrophoneMissing,
        action: TextButton(
          onPressed: () => unawaited(cubit.refreshMicrophone()),
          child: Text(
            l10n.dictationRefreshMicrophone,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    return Text(
      l10n.dictationMicrophoneReady(
        microphone.preferredLabel ?? l10n.dictationMicrophoneUnknown,
      ),
      style: Theme.of(context).textTheme.bodySmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    );
  }
}
