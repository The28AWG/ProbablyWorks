/// Строка состояния модели диктовки.
library;

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/util/byte_size.dart';

/// Действия над моделью.
class DictationModelActions {
  const DictationModelActions({
    required this.onInstall,
    required this.onCancel,
    required this.onDelete,
  });

  final VoidCallback onInstall;
  final VoidCallback onCancel;
  final VoidCallback onDelete;
}

/// Состояние одной модели: размер, прогресс, ошибка и действия.
class DictationModelStatus extends StatelessWidget {
  const DictationModelStatus({
    required this.model,
    required this.actions,
    this.showDelete = true,
    super.key,
  });

  final SpeechModelInfo model;
  final DictationModelActions actions;

  /// В диалоге первой установки удаление не предлагается.
  final bool showDelete;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final installed = model.installed;
    final progress = model.progress;
    final status = installed
        ? l10n.dictationModelInstalled(formatByteSize(model.sizeBytes))
        : l10n.dictationModelNotInstalled(formatByteSize(model.sizeBytes));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Icon(
              installed
                  ? Icons.check_circle_outline
                  : model.installing
                  ? Icons.downloading
                  : Icons.audio_file_outlined,
              size: 20,
              color: installed ? scheme.primary : scheme.onSurfaceVariant,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                status,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            if (model.installing)
              TextButton(
                onPressed: actions.onCancel,
                child: Text(
                  l10n.dictationCancelDownload,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              )
            else if (!installed)
              FilledButton.icon(
                onPressed: actions.onInstall,
                icon: const Icon(Icons.download_outlined, size: 18),
                label: Text(
                  l10n.dictationDownload,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              )
            else if (showDelete)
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
        if (model.error case final error?) ...[
          const SizedBox(height: AppSpacing.sm),
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationModelFailed(error),
          ),
        ],
      ],
    );
  }
}
