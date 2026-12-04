/// Диалог выбора и загрузки потоковой модели.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_model_labels.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_status.dart';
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
    return BlocBuilder<DictationCubit, DictationState>(
      builder: (context, state) {
        final cubit = context.read<DictationCubit>();
        return AlertDialog(
          title: Text(
            l10n.dictationMissingTitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          content: SizedBox(width: 460, child: _content(state, cubit, l10n)),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(
                l10n.commonClose,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (state.hasStreamingModel)
              FilledButton(
                onPressed: () => _start(context, cubit),
                child: Text(
                  l10n.dictationStart,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        );
      },
    );
  }

  /// Закрывает диалог и запускает диктовку с уже установленной моделью.
  void _start(BuildContext context, DictationCubit cubit) {
    Navigator.of(context).pop();
    unawaited(cubit.start());
  }

  Widget _content(
    DictationState state,
    DictationCubit cubit,
    AppLocalizations l10n,
  ) {
    final catalog = state.catalog;
    if (catalog == null) {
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
    if (models.isEmpty) {
      return Text(l10n.dictationNoStreamingModels);
    }
    final selected = _selected(models, catalog.selectedId);
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(l10n.dictationMissingMessage),
          const SizedBox(height: AppSpacing.md),
          AppChoiceGroup<String>(
            options: [
              for (final model in models)
                AppChoiceOption(
                  value: model.id,
                  title: dictationModelOptionTitle(model),
                  subtitle: dictationModelHint(l10n, model),
                ),
            ],
            selected: selected.id,
            onChanged: cubit.selectModel,
          ),
          const SizedBox(height: AppSpacing.md),
          DictationModelStatus(
            model: selected,
            showDelete: false,
            actions: DictationModelActions(
              onInstall: () => cubit.installModel(selected.id),
              onCancel: () => cubit.cancelInstall(selected.id),
              // Удаление доступно только в настройках: здесь модели ещё нет,
              // а лишняя кнопка мешает первому запуску.
              // ignore: no-empty-block, кнопка скрыта showDelete
              onDelete: () {},
            ),
          ),
        ],
      ),
    );
  }

  static SpeechModelInfo _selected(
    List<SpeechModelInfo> models,
    String? selectedId,
  ) {
    for (final model in models) {
      if (model.id == selectedId) return model;
    }
    return models.first;
  }
}
