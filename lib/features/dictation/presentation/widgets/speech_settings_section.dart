/// Раздел настроек локальной диктовки.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_model_labels.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_status.dart';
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
    final models = [
      if (catalog != null)
        for (final model in catalog.models)
          if (model.kind == SpeechModelKind.streaming) model,
    ];
    final selected = _selected(models, catalog?.selectedId);
    return AppSection(
      title: l10n.dictationTitle,
      description: l10n.dictationDescription,
      children: [
        _MicrophoneStatus(state: state, cubit: cubit),
        if (catalog == null)
          const Padding(
            padding: EdgeInsets.all(AppSpacing.lg),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (!catalog.supported)
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationUnsupported,
          )
        else ...[
          AppChoiceGroup<String>(
            options: [
              for (final model in models)
                AppChoiceOption(
                  value: model.id,
                  title: dictationModelOptionTitle(model),
                  subtitle: dictationModelHint(l10n, model),
                ),
            ],
            selected: selected?.id ?? catalog.selectedId ?? '',
            onChanged: cubit.selectModel,
          ),
          if (selected != null)
            DictationModelStatus(
              model: selected,
              actions: DictationModelActions(
                onInstall: () => unawaited(cubit.installModel(selected.id)),
                onCancel: () => unawaited(cubit.cancelInstall(selected.id)),
                onDelete: () => unawaited(_delete(context, cubit, selected)),
              ),
            ),
        ],
      ],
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

  static SpeechModelInfo? _selected(
    List<SpeechModelInfo> models,
    String? selectedId,
  ) {
    for (final model in models) {
      if (model.id == selectedId) return model;
    }
    return models.isEmpty ? null : models.first;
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
