import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/agent_profile_presentation.dart';
import 'package:probably_works/app/profiles/profiles_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';

/// Список локального и удалённых агентов, добавление и редактирование.
class AgentProfilesSection extends StatelessWidget {
  const AgentProfilesSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return BlocBuilder<ProfilesCubit, ProfilesState>(
      builder: (context, state) => AppSection(
        title: l10n.settingsGroupAgents,
        description: l10n.settingsGroupAgentsHint,
        trailing: FilledButton.icon(
          onPressed: () => _edit(context),
          icon: const Icon(Icons.add),
          label: Text(l10n.agentProfilesAdd),
        ),
        children: [
          for (final profile in state.profiles)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _ProfileCard(
                profile: profile,
                status: state.statuses[profile.id],
                paired: state.paired[profile.id] ?? false,
                trustable: state.trustable[profile.id] ?? false,
                degraded: state.degraded[profile.id] ?? false,
                onEdit: profile.isLocal ? null : () => _edit(context, profile),
                onPair:
                    (state.trustable[profile.id] ?? false) &&
                        !(state.paired[profile.id] ?? false)
                    ? () => _pair(context, profile)
                    : null,
                onRecover: (state.trustable[profile.id] ?? false)
                    ? () => _recover(context, profile)
                    : null,
                onRemove: profile.isLocal
                    ? null
                    : () => context.read<ProfilesCubit>().removeRemote(
                        profile.id,
                      ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _edit(BuildContext context, [AgentProfile? profile]) async {
    final l10n = AppLocalizations.of(context);
    final name = TextEditingController(text: profile?.name ?? '');
    final url = TextEditingController(text: profile?.baseUri?.toString() ?? '');
    final token = TextEditingController();
    final pairingCode = TextEditingController();
    final cubit = context.read<ProfilesCubit>();
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          profile == null ? l10n.agentProfilesAdd : l10n.agentProfilesEdit,
        ),
        content: SizedBox(
          width: AppLayout.dialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: name,
                decoration: InputDecoration(labelText: l10n.agentProfilesName),
              ),
              const SizedBox(height: AppSpacing.sm),
              TextField(
                controller: url,
                decoration: InputDecoration(labelText: l10n.agentProfilesUrl),
              ),
              const SizedBox(height: AppSpacing.sm),
              TextField(
                controller: token,
                obscureText: true,
                decoration: InputDecoration(labelText: l10n.agentProfilesToken),
              ),
              if (profile == null) ...[
                const SizedBox(height: AppSpacing.sm),
                TextField(
                  controller: pairingCode,
                  autocorrect: false,
                  enableSuggestions: false,
                  textCapitalization: TextCapitalization.characters,
                  decoration: InputDecoration(
                    labelText: l10n.agentProfilesPairingCode,
                    helperText: l10n.agentProfilesPairingHint,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.agentProfilesCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.agentProfilesSave),
          ),
        ],
      ),
    );
    if (saved != true || !context.mounted) return;
    final uri = Uri.tryParse(url.text.trim());
    if (name.text.trim().isEmpty ||
        uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        (profile == null && token.text.trim().isEmpty)) {
      AppSnackBar.show(context, l10n.agentProfilesInvalid);
      return;
    }
    try {
      if (profile == null) {
        final added = await cubit.addRemote(
          name: name.text,
          baseUri: uri,
          token: token.text.trim(),
        );
        if (pairingCode.text.trim().isNotEmpty) {
          await cubit.pairDevice(added.id, pairingCode.text);
          if (context.mounted) {
            AppSnackBar.show(context, l10n.agentProfilesPaired);
          }
        }
      } else {
        await cubit.updateRemote(
          profile.id,
          name: name.text,
          baseUri: uri,
          token: token.text.trim().isEmpty ? null : token.text.trim(),
        );
      }
    } on Object catch (error) {
      if (context.mounted) {
        final raw = '$error';
        final message = raw.contains('pairing_code_invalid')
            ? l10n.agentProfilesPairingInvalid
            : raw.contains('device_not_trusted')
            ? l10n.agentProfilesPairingRequired
            : raw;
        AppSnackBar.show(context, message);
      }
    }
  }

  /// Запрашивает код сопряжения для уже добавленного профиля.
  ///
  /// Профиль может быть недоступен именно потому, что сервер требует
  /// доверенное устройство: рукопожатие отклоняется до ввода кода. Поэтому
  /// действие доступно и у офлайн-профиля.
  Future<void> _pair(BuildContext context, AgentProfile profile) async {
    final l10n = AppLocalizations.of(context);
    final code = TextEditingController();
    final cubit = context.read<ProfilesCubit>();
    final submitted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.agentProfilesPair),
        content: SizedBox(
          width: AppLayout.dialogWidth,
          child: TextField(
            controller: code,
            autofocus: true,
            autocorrect: false,
            enableSuggestions: false,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              labelText: l10n.agentProfilesPairingCode,
              helperText: l10n.agentProfilesPairingHint,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.agentProfilesCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.agentProfilesPair),
          ),
        ],
      ),
    );
    if (submitted != true || code.text.trim().isEmpty || !context.mounted) {
      return;
    }
    try {
      await cubit.pairDevice(profile.id, code.text);
      if (context.mounted) {
        AppSnackBar.show(context, l10n.agentProfilesPaired);
      }
    } on Object catch (error) {
      if (!context.mounted) return;
      final raw = '$error';
      final message = raw.contains('pairing_code_invalid')
          ? l10n.agentProfilesPairingInvalid
          : raw.contains('device_not_trusted')
          ? l10n.agentProfilesPairingRequired
          : raw;
      AppSnackBar.show(context, message);
    }
  }

  /// Снимает требование сопряжения одноразовым ключом восстановления.
  Future<void> _recover(BuildContext context, AgentProfile profile) async {
    final l10n = AppLocalizations.of(context);
    final key = TextEditingController();
    final cubit = context.read<ProfilesCubit>();
    final submitted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.agentProfilesRecover),
        content: SizedBox(
          width: AppLayout.dialogWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l10n.agentProfilesRecoveryHint),
              const SizedBox(height: AppSpacing.sm),
              TextField(
                controller: key,
                autofocus: true,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: l10n.settingsTrustedDevicesRecoveryKeyTitle,
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.agentProfilesCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.agentProfilesRecover),
          ),
        ],
      ),
    );
    if (submitted != true || key.text.trim().isEmpty || !context.mounted) {
      return;
    }
    try {
      await cubit.recoverTrust(profile.id, key.text);
      if (context.mounted) {
        AppSnackBar.show(context, l10n.agentProfilesRecovered);
      }
    } on Object catch (error) {
      if (!context.mounted) return;
      final raw = '$error';
      final message = raw.contains('recovery_key_invalid')
          ? l10n.agentProfilesRecoveryInvalid
          : raw;
      AppSnackBar.show(context, message);
    }
  }
}

class _ProfileCard extends StatelessWidget {
  const _ProfileCard({
    required this.profile,
    required this.status,
    required this.paired,
    required this.trustable,
    required this.degraded,
    required this.onEdit,
    required this.onPair,
    required this.onRecover,
    required this.onRemove,
  });

  final AgentProfile profile;
  final AgentStatus? status;

  /// Текущее представление сопряжено с этим агентом.
  final bool paired;

  /// Профиль поддерживает сопряжение и восстановление доступа.
  final bool trustable;

  /// Требование включено, но доверенных устройств на агенте не осталось.
  final bool degraded;
  final VoidCallback? onEdit;
  final VoidCallback? onPair;
  final VoidCallback? onRecover;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return AppCard(
      child: Row(
        children: [
          Icon(agentProfileIcon(profile), color: scheme.onSurfaceVariant),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  agentProfileTitle(profile, l10n),
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                Text(
                  profile.isLocal
                      ? l10n.agentProfilesLocalHint
                      : profile.baseUri?.toString() ?? '',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                if (degraded) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l10n.settingsTrustedDevicesDegraded,
                    style: Theme.of(context).textTheme.bodySmall
                        ?.copyWith(color: scheme.error),
                  ),
                ],
                if (paired) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Row(
                    children: [
                      Icon(
                        Icons.verified_user,
                        size: 16,
                        color: scheme.primary,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Text(
                        l10n.agentProfilesPaired,
                        style: Theme.of(context).textTheme.bodySmall
                            ?.copyWith(color: scheme.primary),
                      ),
                    ],
                  ),
                ],
                if (!paired && trustable && status == AgentStatus.offline) ...[
                  const SizedBox(height: AppSpacing.xs),
                  Wrap(
                    spacing: AppSpacing.xs,
                    children: [
                      if (onRecover != null)
                        TextButton.icon(
                          onPressed: onRecover,
                          icon: const Icon(Icons.key_outlined, size: 16),
                          label: Text(l10n.agentProfilesRecover),
                        ),
                      if (onPair != null)
                        TextButton.icon(
                          onPressed: onPair,
                          icon: const Icon(
                            Icons.verified_user_outlined,
                            size: 16,
                          ),
                          label: Text(l10n.agentProfilesPair),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          _StatusDot(status: status),
          if (onEdit != null)
            IconButton(
              tooltip: l10n.agentProfilesEdit,
              onPressed: onEdit,
              icon: const Icon(Icons.edit_outlined),
            ),
          if (onPair != null)
            IconButton(
              tooltip: l10n.agentProfilesPair,
              onPressed: onPair,
              icon: const Icon(Icons.verified_user_outlined),
            ),
          if (onRecover != null)
            IconButton(
              tooltip: l10n.agentProfilesRecover,
              onPressed: onRecover,
              icon: const Icon(Icons.key_outlined),
            ),
          if (onRemove != null)
            IconButton(
              tooltip: l10n.agentProfilesRemove,
              onPressed: onRemove,
              icon: const Icon(Icons.delete_outline),
            ),
        ],
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.status});

  final AgentStatus? status;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final color = switch (status) {
      AgentStatus.online => scheme.primary,
      AgentStatus.connecting => scheme.tertiary,
      AgentStatus.offline => scheme.error,
      null => scheme.outline,
    };
    return Container(
      width: 8,
      height: 8,
      margin: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }
}
