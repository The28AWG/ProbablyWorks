/// Строка состояния диктовки над полем ввода.
library;

import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_debug_event.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Показывает промежуточный текст, отладочную ленту и позволяет отменить
/// запись.
class DictationStatus extends StatefulWidget {
  const DictationStatus({super.key});

  @override
  State<DictationStatus> createState() => _DictationStatusState();
}

class _DictationStatusState extends State<DictationStatus> {
  var _debugOpen = false;

  @override
  Widget build(BuildContext context) {
    final cubit = DictationScope.maybeOf(context);
    if (cubit == null) return const SizedBox.shrink();
    return BlocProvider.value(
      value: cubit,
      child: BlocBuilder<DictationCubit, DictationState>(
        builder: (context, state) {
          final hasDebug = state.debugEnabled && state.debugEvents.isNotEmpty;
          if (!state.busy && !hasDebug) return const SizedBox.shrink();
          final l10n = AppLocalizations.of(context);
          final scheme = Theme.of(context).colorScheme;
          final partial = state.partialText.trim();
          final processing = state.processingBlock;
          final label = partial.isNotEmpty
              ? partial
              : processing
              ? l10n.dictationModelProcessing
              : state.recording
              ? l10n.dictationListening
              : state.busy
              ? state.smartEditingActive
                    ? l10n.dictationEditProcessing
                    : l10n.dictationPreparing
              : l10n.dictationDebugTitle;
          final modelLine = processing
              ? [
                  if (partial.isNotEmpty) l10n.dictationModelProcessing,
                  if (state.processingText.isNotEmpty)
                    l10n.dictationModelCurrent(state.processingText),
                  if (state.pendingBlocks > 1)
                    l10n.dictationModelQueue(state.pendingBlocks - 1),
                ].join(' · ')
              : '';
          return Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      processing
                          ? Icons.auto_awesome
                          : state.recording
                          ? Icons.mic
                          : Icons.graphic_eq,
                      size: 16,
                      color: scheme.primary,
                    ),
                    const SizedBox(width: AppSpacing.xs),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            label,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.bodySmall
                                ?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                          if (modelLine.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              modelLine,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall
                                  ?.copyWith(color: scheme.primary),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (processing)
                      IconButton(
                        tooltip: l10n.dictationModelInterrupt,
                        visualDensity: VisualDensity.compact,
                        onPressed: () => _interrupt(context, cubit, l10n),
                        icon: const Icon(Icons.pan_tool_outlined, size: 18),
                      ),
                    if (state.debugEnabled)
                      IconButton(
                        tooltip: l10n.dictationDebugToggle,
                        visualDensity: VisualDensity.compact,
                        onPressed: () =>
                            setState(() => _debugOpen = !_debugOpen),
                        icon: Icon(
                          _debugOpen
                              ? Icons.bug_report
                              : Icons.bug_report_outlined,
                          size: 18,
                        ),
                      ),
                    if (state.busy)
                      IconButton(
                        tooltip: l10n.dictationCancel,
                        visualDensity: VisualDensity.compact,
                        onPressed: () => unawaited(cubit.cancel()),
                        icon: const Icon(Icons.close, size: 18),
                      ),
                  ],
                ),
                if (_debugOpen && state.debugEnabled)
                  _DebugPanel(
                    events: state.debugEvents,
                    onCopy: () => _copy(context, state.debugEvents, l10n),
                    onClear: cubit.clearDebugEvents,
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  void _interrupt(
    BuildContext context,
    DictationCubit cubit,
    AppLocalizations l10n,
  ) {
    cubit.cancelPendingEdits();
    AppSnackBar.show(context, l10n.dictationModelInterrupted);
  }

  Future<void> _copy(
    BuildContext context,
    List<DictationDebugEvent> events,
    AppLocalizations l10n,
  ) async {
    await Clipboard.setData(
      ClipboardData(text: events.map((event) => event.line).join('\n')),
    );
    if (!context.mounted) return;
    AppSnackBar.show(context, l10n.dictationDebugCopied);
  }
}

/// Раскрывающаяся лента последних событий диктовки.
class _DebugPanel extends StatelessWidget {
  const _DebugPanel({
    required this.events,
    required this.onCopy,
    required this.onClear,
  });

  final List<DictationDebugEvent> events;
  final VoidCallback onCopy;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final newest = events.reversed.toList(growable: false);
    return Container(
      margin: const EdgeInsets.only(top: AppSpacing.xs),
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: AppRadius.smAll,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.dictationDebugTitle,
                  style: theme.textTheme.labelMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: l10n.dictationDebugCopy,
                visualDensity: VisualDensity.compact,
                onPressed: events.isEmpty ? null : onCopy,
                icon: const Icon(Icons.copy, size: 16),
              ),
              IconButton(
                tooltip: l10n.dictationDebugClear,
                visualDensity: VisualDensity.compact,
                onPressed: events.isEmpty ? null : onClear,
                icon: const Icon(Icons.delete_outline, size: 16),
              ),
            ],
          ),
          if (newest.isEmpty)
            Text(
              l10n.dictationDebugEmpty,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            )
          else
            SizedBox(
              height: 120,
              child: ListView.builder(
                itemCount: newest.length,
                itemBuilder: (context, index) => Text(
                  newest[index].line,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
