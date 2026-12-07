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
class DictationButton extends StatefulWidget {
  const DictationButton({required this.controller, this.chatId, super.key});

  final TextEditingController controller;

  /// Чат, чьё поле редактируется. Смена чата отменяет диктовку: результат
  /// редактора относится к прежнему черновику.
  final String? chatId;

  @override
  State<DictationButton> createState() => _DictationButtonState();
}

class _DictationButtonState extends State<DictationButton> {
  DictationCubit? _cubit;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cubit = DictationScope.maybeOf(context);
  }

  @override
  void didUpdateWidget(DictationButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.chatId != widget.chatId) {
      // Контроллер мог остаться прежним, а текст — тем же (пустой черновик
      // нового чата). Явно сообщаем кубиту новый target, чтобы он отменил
      // диктовку, а не применил её к чужому чату.
      _onControllerChanged();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  /// Сообщает кубиту о правке поля, пришедшей не от диктовки.
  ///
  /// Слушатель срабатывает и на смену выделения, но [DictationCubit.syncDraft]
  /// сравнивает текст: лишние вызовы ничего не делают. Так чужая правка по
  /// CRDT или ручной ввод становятся новой базой умной диктовки, а устаревший
  /// ответ модели не затирает их.
  void _onControllerChanged() =>
      _cubit?.syncDraft(widget.controller.text, target: widget.chatId);

  @override
  Widget build(BuildContext context) {
    final cubit = _cubit;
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
    final completion = cubit.takeCompletion(target: widget.chatId);
    if (completion != null) {
      final controller = widget.controller;
      if (completion.replaceDraft) {
        if (controller is MentionTextController) {
          // После правки старые диапазоны упоминаний недействительны.
          controller.resetDraft(completion.text, const []);
        } else {
          replaceDictatedDraft(controller, completion.text);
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
        cubit.start(draft: widget.controller.text, target: widget.chatId),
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
