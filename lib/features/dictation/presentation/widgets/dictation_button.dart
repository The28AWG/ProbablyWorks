/// Кнопка микрофона в композере.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/chat/presentation/widgets/mention_text_controller.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/dictation_text.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Микрофон рядом с полем ввода.
///
/// Запись идёт потоком в агент, промежуточный текст виден в
/// [DictationStatus]. Первое нажатие без модели открывает выбор модели.
class DictationButton extends StatelessWidget {
  const DictationButton({required this.controller, super.key});

  final TextEditingController controller;

  @override
  Widget build(BuildContext context) {
    final cubit = DictationScope.maybeOf(context);
    if (cubit == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: AppSpacing.xs),
      child: BlocProvider.value(
        value: cubit,
        child: BlocConsumer<DictationCubit, DictationState>(
          listenWhen: (previous, next) =>
              previous.completedText != next.completedText ||
              previous.problem != next.problem ||
              previous.errorDetail != next.errorDetail,
          listener: (context, state) => _onState(context, cubit, state),
          builder: (context, state) => _buildButton(context, cubit, state),
        ),
      ),
    );
  }

  void _onState(
    BuildContext context,
    DictationCubit cubit,
    DictationState state,
  ) {
    final completion = cubit.takeCompletion();
    if (completion != null) {
      if (completion.replaceDraft) {
        final target = controller;
        if (target is MentionTextController) {
          // После правки старые диапазоны упоминаний недействительны.
          target.resetDraft(completion.text, const []);
        } else {
          replaceDictatedDraft(target, completion.text);
        }
      } else {
        insertDictatedText(controller, completion.text);
      }
    }
    final problem = state.problem;
    if (problem == null) return;
    final l10n = AppLocalizations.of(context);
    if (problem == DictationProblem.modelMissing ||
        problem == DictationProblem.streamingModelRequired) {
      cubit.dismissProblem();
      unawaited(showDictationModelDialog(context, cubit));
      return;
    }
    AppSnackBar.show(
      context,
      _problemMessage(l10n, problem, state.errorDetail),
    );
    cubit.dismissProblem();
  }

  Widget _buildButton(
    BuildContext context,
    DictationCubit cubit,
    DictationState state,
  ) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final unsupported = state.catalog?.supported == false;
    final tooltip = switch (state.phase) {
      DictationPhase.recording => l10n.dictationStop,
      DictationPhase.connecting ||
      DictationPhase.finishing => l10n.dictationTranscribing,
      DictationPhase.idle =>
        unsupported ? l10n.dictationUnsupported : l10n.dictationButton,
    };
    final icon = switch (state.phase) {
      DictationPhase.recording => Icon(
        Icons.stop_circle_outlined,
        color: scheme.primary,
      ),
      DictationPhase.connecting || DictationPhase.finishing => SizedBox.square(
        dimension: 18,
        child: CircularProgressIndicator(strokeWidth: 2, color: scheme.primary),
      ),
      DictationPhase.idle => const Icon(Icons.mic_none),
    };
    final onPressed = switch (state.phase) {
      DictationPhase.idle when unsupported => null,
      DictationPhase.idle => () => unawaited(
        cubit.start(draft: controller.text),
      ),
      DictationPhase.recording => () => unawaited(cubit.finish()),
      DictationPhase.connecting || DictationPhase.finishing => null,
    };
    return IconButton(
      key: const ValueKey('dictation'),
      visualDensity: VisualDensity.compact,
      tooltip: tooltip,
      onPressed: onPressed,
      icon: icon,
    );
  }

  String _problemMessage(
    AppLocalizations l10n,
    DictationProblem problem,
    String? detail,
  ) => switch (problem) {
    DictationProblem.permissionDenied => l10n.dictationPermissionDenied,
    DictationProblem.microphoneMissing => l10n.dictationMicrophoneMissing,
    DictationProblem.microphoneLost => l10n.dictationMicrophoneLost,
    DictationProblem.modelMissing => l10n.dictationModelMissing,
    DictationProblem.streamingModelRequired =>
      l10n.dictationStreamingModelRequired,
    DictationProblem.unsupported =>
      detail == null
          ? l10n.dictationUnsupported
          : '${l10n.dictationUnsupported} $detail',
    DictationProblem.emptySpeech => l10n.dictationEmptySpeech,
    DictationProblem.editFailed => l10n.dictationEditFailed,
    DictationProblem.editTooLarge => l10n.dictationEditTooLarge,
    DictationProblem.failed => l10n.dictationFailed(detail ?? ''),
  };
}
