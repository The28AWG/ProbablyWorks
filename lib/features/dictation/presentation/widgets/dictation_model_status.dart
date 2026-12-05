/// Карточка состояния модели диктовки.
library;

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/util/byte_size.dart';

/// Действия над моделью.
class DictationModelActions {
  const DictationModelActions({
    required this.onDownload,
    required this.onCancelDownload,
    required this.onValidate,
    required this.onDelete,
    required this.onEdit,
  });

  final VoidCallback onDownload;
  final VoidCallback onCancelDownload;
  final VoidCallback onValidate;
  final VoidCallback onDelete;
  final VoidCallback onEdit;
}

/// Показывает файлы, прогресс, проверку и ошибки одной модели.
class DictationModelStatus extends StatelessWidget {
  const DictationModelStatus({
    required this.model,
    required this.actions,
    this.showDelete = true,
    this.showEdit = true,
    this.supportsModelManifests = true,
    super.key,
  });

  final SpeechModelInfo model;
  final DictationModelActions actions;

  /// В диалоге первой установки удаление не предлагается.
  final bool showDelete;

  /// Показывать ли редактор в этом контексте, если его поддерживает хост.
  final bool showEdit;

  /// Старый каталог допускает действия по id, но не правку и проверку.
  final bool supportsModelManifests;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final progress = model.progress;
    final size = formatByteSize(model.sizeBytes);
    final busy = model.installing || model.validating;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              _icon,
              size: 20,
              color: model.installed ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    dictationStatusLabel(l10n, model),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  Text(
                    model.hasManifest && model.manifest.sourceRepo.isNotEmpty
                        ? '$size · ${model.manifest.sourceRepo}'
                        : size,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            if (model.installing)
              TextButton(
                onPressed: actions.onCancelDownload,
                child: Text(
                  l10n.dictationCancelDownload,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              )
            else if (model.status == SpeechModelStatus.missing ||
                (model.status == SpeechModelStatus.error &&
                    !model.filesComplete))
              FilledButton.icon(
                onPressed: model.canDownload ? actions.onDownload : null,
                icon: const Icon(Icons.download_outlined, size: 18),
                label: Text(
                  l10n.dictationDownload,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              )
            else if (supportsModelManifests && model.canValidate)
              FilledButton.icon(
                onPressed: actions.onValidate,
                icon: const Icon(Icons.fact_check_outlined, size: 18),
                label: Text(
                  l10n.dictationValidate,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            if (showEdit &&
                supportsModelManifests &&
                model.hasManifest &&
                !busy)
              IconButton(
                tooltip: l10n.dictationEditModel,
                onPressed: actions.onEdit,
                icon: const Icon(Icons.tune),
              ),
            if (showDelete && !busy)
              IconButton(
                tooltip: l10n.dictationDeleteModel,
                onPressed: actions.onDelete,
                icon: const Icon(Icons.delete_outline),
              ),
          ],
        ),
        if (progress != null) ...[
          const SizedBox(height: AppSpacing.sm),
          ClipRRect(
            borderRadius: AppRadius.smAll,
            child: LinearProgressIndicator(value: progress),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            l10n.dictationProgress((progress * 100).round()),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (model.status == SpeechModelStatus.validating) ...[
          const SizedBox(height: AppSpacing.sm),
          ClipRRect(
            borderRadius: AppRadius.smAll,
            child: const LinearProgressIndicator(),
          ),
        ],
        if (model.error case final error?) ...[
          const SizedBox(height: AppSpacing.sm),
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationModelFailed(error),
          ),
        ],
        if (model.validationError case final error?) ...[
          const SizedBox(height: AppSpacing.sm),
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationValidationFailed(error),
          ),
        ],
      ],
    );
  }

  IconData get _icon => switch (model.status) {
    SpeechModelStatus.ready => Icons.check_circle_outline,
    SpeechModelStatus.downloading => Icons.downloading,
    SpeechModelStatus.validating => Icons.fact_check_outlined,
    SpeechModelStatus.error => Icons.error_outline,
    SpeechModelStatus.downloaded => Icons.rule,
    SpeechModelStatus.missing => Icons.audio_file_outlined,
  };
}

/// Подпись состояния модели.
String dictationStatusLabel(AppLocalizations l10n, SpeechModelInfo model) =>
    switch (model.status) {
      SpeechModelStatus.missing => l10n.dictationModelMissingStatus,
      SpeechModelStatus.downloading => l10n.dictationModelDownloading,
      SpeechModelStatus.downloaded => l10n.dictationModelDownloaded,
      SpeechModelStatus.validating => l10n.dictationModelValidating,
      SpeechModelStatus.ready => l10n.dictationModelReady,
      SpeechModelStatus.error => l10n.dictationModelError,
    };
