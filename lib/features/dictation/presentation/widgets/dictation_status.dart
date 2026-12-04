/// Строка состояния диктовки над полем ввода.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Показывает промежуточный текст и позволяет отменить запись.
class DictationStatus extends StatelessWidget {
  const DictationStatus({super.key});

  @override
  Widget build(BuildContext context) {
    final cubit = DictationScope.maybeOf(context);
    if (cubit == null) return const SizedBox.shrink();
    return BlocProvider.value(
      value: cubit,
      child: BlocBuilder<DictationCubit, DictationState>(
        builder: (context, state) {
          if (!state.busy) return const SizedBox.shrink();
          final l10n = AppLocalizations.of(context);
          final scheme = Theme.of(context).colorScheme;
          final partial = state.partialText.trim();
          return Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Row(
              children: [
                Icon(
                  state.recording ? Icons.mic : Icons.graphic_eq,
                  size: 16,
                  color: scheme.primary,
                ),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    partial.isEmpty
                        ? (state.recording
                              ? l10n.dictationListening
                              : l10n.dictationPreparing)
                        : partial,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                IconButton(
                  tooltip: l10n.dictationCancel,
                  visualDensity: VisualDensity.compact,
                  onPressed: () => unawaited(cubit.cancel()),
                  icon: const Icon(Icons.close, size: 18),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
