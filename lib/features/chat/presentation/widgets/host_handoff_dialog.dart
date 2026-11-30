import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';

/// Диалог «Продолжить на другом хосте».
///
/// Сервер сначала проверяет папки, поэтому диалог не обещает перенос, который
/// всё равно отклонят: путь можно менять, а кнопка включается только когда
/// цель существует или пуста и не является связанным worktree.
class HostHandoffDialog extends StatefulWidget {
  const HostHandoffDialog({
    required this.sourceHostName,
    required this.targetHostName,
    required this.check,
    required this.transfer,
    super.key,
  });

  final String sourceHostName;
  final String targetHostName;

  /// Проверка пути. `null` — попросить сервер выбрать путь по умолчанию.
  final Future<HostHandoffPreview> Function(String? targetWorkspace) check;

  /// Выполняет перенос. Ошибки показывает диалог, а не закрывает его.
  final Future<HostHandoffResult> Function(String? targetWorkspace) transfer;

  @override
  State<HostHandoffDialog> createState() => _HostHandoffDialogState();
}

class _HostHandoffDialogState extends State<HostHandoffDialog> {
  final _workspace = TextEditingController();
  Timer? _debounce;
  HostHandoffPreview? _preview;
  String? _error;
  bool _checking = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_reload(null));
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _workspace.dispose();
    super.dispose();
  }

  void _onWorkspaceChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      unawaited(_reload(value.trim()));
    });
  }

  Future<void> _reload(String? targetWorkspace) async {
    setState(() {
      _checking = true;
      _error = null;
    });
    try {
      final preview = await widget.check(
        targetWorkspace == null || targetWorkspace.isEmpty
            ? null
            : targetWorkspace,
      );
      if (!mounted) return;
      setState(() {
        _preview = preview;
        _checking = false;
        if (_workspace.text.isEmpty && preview.targetWorkspace != null) {
          _workspace.text = preview.targetWorkspace!;
        }
      });
    } on AgentApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _preview = null;
        _error = _errorText(AppLocalizations.of(context), error);
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _preview = null;
        _error = AppLocalizations.of(context).hostHandoffFailed;
      });
    }
  }

  Future<void> _transfer() async {
    final preview = _preview;
    if (preview == null || !preview.canTransfer || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.transfer(
        _workspace.text.trim().isEmpty ? null : _workspace.text.trim(),
      );
      if (!mounted) return;
      Navigator.pop(context, result);
    } on AgentApiException catch (error) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = _errorText(AppLocalizations.of(context), error);
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = AppLocalizations.of(context).hostHandoffFailed;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final preview = _preview;
    final issue = preview?.issue;
    final warning = issue == null ? null : _issueText(l10n, issue);
    final canTransfer =
        !_busy &&
        !_checking &&
        preview != null &&
        preview.workspaceTransfer &&
        preview.canTransfer;
    return AlertDialog(
      title: Text(
        l10n.hostHandoffTitle(widget.targetHostName),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.hostHandoffBody(
                  widget.sourceHostName,
                  widget.targetHostName,
                ),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              AppTextField(
                controller: _workspace,
                label: l10n.hostHandoffWorkspace,
                hint: l10n.hostHandoffWorkspaceHint,
                helper: l10n.hostHandoffWorkspaceHelp,
                mono: true,
                enabled: !_busy,
                onChanged: _onWorkspaceChanged,
              ),
              const SizedBox(height: AppSpacing.md),
              if (_checking || _busy) ...[
                const LinearProgressIndicator(),
                const SizedBox(height: AppSpacing.md),
              ],
              if (preview != null && !_busy)
                Text(
                  l10n.hostHandoffCopyNote,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              if (warning != null) ...[
                const SizedBox(height: AppSpacing.md),
                AppBanner(
                  tone: AppTone.warning,
                  icon: Icons.warning_amber_outlined,
                  message: warning,
                  margin: EdgeInsets.zero,
                ),
              ],
              if (_error case final error?) ...[
                const SizedBox(height: AppSpacing.md),
                AppBanner(
                  tone: AppTone.danger,
                  icon: Icons.error_outline,
                  message: error,
                  margin: EdgeInsets.zero,
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(
          onPressed: canTransfer ? _transfer : null,
          child: Text(l10n.hostHandoffAction),
        ),
      ],
    );
  }

  static String _issueText(
    AppLocalizations l10n,
    HostHandoffIssue issue,
  ) => switch (issue) {
    HostHandoffIssue.sameHost => l10n.hostHandoffSameHost,
    HostHandoffIssue.sourceMissing => l10n.hostHandoffSourceMissing,
    HostHandoffIssue.sourceNotDirectory => l10n.hostHandoffSourceNotDirectory,
    HostHandoffIssue.targetNotDirectory => l10n.hostHandoffTargetNotDirectory,
    HostHandoffIssue.targetNotEmpty => l10n.hostHandoffTargetNotEmpty,
    HostHandoffIssue.targetUnsafe => l10n.hostHandoffTargetUnsafe,
    HostHandoffIssue.linkedWorktree => l10n.hostHandoffLinkedWorktree,
    HostHandoffIssue.unknown => l10n.hostHandoffFailed,
  };

  static String _errorText(AppLocalizations l10n, AgentApiException error) =>
      switch (error.code) {
        'workspace_target_not_empty' => l10n.hostHandoffTargetNotEmpty,
        'workspace_target_not_safe' => l10n.hostHandoffTargetUnsafe,
        'workspace_source_missing' => l10n.hostHandoffSourceMissing,
        'workspace_source_not_directory' => l10n.hostHandoffSourceNotDirectory,
        'workspace_target_not_directory' => l10n.hostHandoffTargetNotDirectory,
        'workspace_linked_worktree' => l10n.hostHandoffLinkedWorktree,
        'workspace_too_large' => l10n.hostHandoffTooLarge,
        'chat_running' => l10n.hostHandoffRunning,
        'chat_conflict' => l10n.hostHandoffConflict,
        'same_host' => l10n.hostHandoffSameHost,
        'not_supported' => l10n.hostHandoffUnsupported,
        _ => l10n.hostHandoffFailed,
      };
}
