/// Диалог выбора модели диктовки из композера.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_model_labels.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_catalog_error.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_status.dart';
import 'package:probably_works/features/dictation/presentation/widgets/hugging_face_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';

/// Показывает выбор модели, когда диктовке нечем распознавать звук.
Future<void> showDictationModelDialog(
  BuildContext context,
  DictationCubit cubit,
) async {
  unawaited(cubit.refreshCatalog());
  await showDialog<void>(
    context: context,
    builder: (_) =>
        BlocProvider.value(value: cubit, child: const _DictationModelDialog()),
  );
}

class _DictationModelDialog extends StatelessWidget {
  const _DictationModelDialog();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final canStart = context.select<DictationCubit, bool>((cubit) {
      final state = cubit.state;
      return state.catalog?.supported == true &&
          state.hasStreamingModel &&
          !state.busy;
    });
    final media = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final compact = media.width < AppLayout.formMaxWidth;
    final inset = compact ? AppSpacing.md : AppSpacing.xxl;
    final horizontal = compact ? AppSpacing.lg : AppSpacing.xl;
    final maxHeight = math.min(
      AppLayout.dialogMaxHeight,
      math.max(0.0, media.height - keyboard - inset * 2),
    );
    // На маленьком экране заголовок и кнопки могут не поместиться над
    // клавиатурой: тогда прокручиваем диалог целиком.
    final wholeScroll = media.height < AppLayout.dialogMaxHeight;
    final title = Padding(
      padding: EdgeInsets.fromLTRB(
        horizontal,
        AppSpacing.lg,
        horizontal,
        AppSpacing.sm,
      ),
      child: Text(
        l10n.dictationMissingTitle,
        style: Theme.of(context).textTheme.titleLarge,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
    final actions = Padding(
      padding: EdgeInsets.fromLTRB(
        horizontal,
        AppSpacing.sm,
        horizontal,
        AppSpacing.lg,
      ),
      child: OverflowBar(
        alignment: MainAxisAlignment.end,
        overflowAlignment: OverflowBarAlignment.end,
        spacing: AppSpacing.sm,
        overflowSpacing: AppSpacing.sm,
        children: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(
              l10n.commonClose,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (canStart)
            FilledButton(
              onPressed: () => _start(context),
              child: Text(
                l10n.dictationStart,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
    final content = BlocBuilder<DictationCubit, DictationState>(
      builder: (context, state) {
        final cubit = context.read<DictationCubit>();
        final catalog = state.catalog;
        if (catalog == null) {
          if (state.catalogError case final error?) {
            return DictationCatalogError(
              message: error,
              retry: cubit.refreshCatalog,
            );
          }
          return const Padding(
            padding: EdgeInsets.all(AppSpacing.lg),
            child: Center(child: CircularProgressIndicator()),
          );
        }
        if (!catalog.supported) {
          return AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: l10n.dictationUnsupported,
          );
        }
        final models = [
          for (final model in catalog.models)
            if (model.kind == SpeechModelKind.streaming) model,
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (state.catalogError case final error?)
              DictationCatalogError(
                message: error,
                retry: cubit.refreshCatalog,
              ),
            if (state.modelActionError case final error?)
              DictationCatalogError(message: error),
            Text(l10n.dictationMissingMessage),
            const SizedBox(height: AppSpacing.md),
            if (models.isEmpty)
              Text(l10n.dictationNoStreamingModels)
            else
              for (final model in models) ...[
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHigh,
                    borderRadius: AppRadius.mdAll,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          dictationModelOptionTitle(model),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        Text(
                          dictationModelHint(l10n, model),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        if (model.installed &&
                            model.id != state.streamingModel?.id)
                          Align(
                            alignment: AlignmentDirectional.centerStart,
                            child: TextButton(
                              onPressed: () =>
                                  unawaited(cubit.selectModel(model.id)),
                              child: Text(l10n.dictationUseModel),
                            ),
                          ),
                        const SizedBox(height: AppSpacing.sm),
                        DictationModelStatus(
                          model: model,
                          showDelete: false,
                          supportsModelManifests:
                              catalog.supportsModelManifests,
                          actions: DictationModelActions(
                            onDownload: () =>
                                unawaited(cubit.installModel(model.id)),
                            onCancelDownload: () =>
                                unawaited(cubit.cancelInstall(model.id)),
                            onValidate: () =>
                                unawaited(cubit.validateModel(model.id)),
                            // ignore: no-empty-block, удаление есть в настройках
                            onDelete: () {},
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
                ),
                const SizedBox(height: AppSpacing.sm),
              ],
            if (catalog.supportsModelManifests)
              OutlinedButton.icon(
                onPressed: () =>
                    unawaited(showHuggingFaceModelDialog(context, cubit)),
                icon: const Icon(Icons.add, size: 18),
                label: Text(l10n.dictationAddFromHuggingFace),
              ),
          ],
        );
      },
    );
    final body = wholeScroll
        ? SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                title,
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontal,
                    0,
                    horizontal,
                    AppSpacing.md,
                  ),
                  child: content,
                ),
                actions,
              ],
            ),
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              title,
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(
                    horizontal,
                    0,
                    horizontal,
                    AppSpacing.md,
                  ),
                  child: content,
                ),
              ),
              actions,
            ],
          );
    return Dialog(
      insetPadding: EdgeInsets.all(inset),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: AppLayout.modelPickerWidth,
          maxHeight: maxHeight,
        ),
        child: SizedBox(width: double.infinity, child: body),
      ),
    );
  }

  void _start(BuildContext context) {
    final cubit = context.read<DictationCubit>();
    Navigator.of(context).pop();
    unawaited(cubit.start());
  }
}
