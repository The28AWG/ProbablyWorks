import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/workspace/presentation/bloc/recent_chats_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Настройка показа кнопки недавних чатов в шапке.
///
/// Это настройка устройства, а не агента: скрытая кнопка не меняет набор
/// открытых чатов и не влияет на handoff. Значение применяется сразу, без
/// перезапуска: шапка слушает тот же [RecentChatsCubit].
class RecentChatsSettingsSection extends StatelessWidget {
  const RecentChatsSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final visible = context.watch<RecentChatsCubit>().state;
    return AppSection(
      title: l10n.settingsRecentChatsTitle,
      description: l10n.settingsRecentChatsHint,
      children: [
        AppChoiceGroup<bool>(
          options: [
            AppChoiceOption(
              value: true,
              title: l10n.settingsRecentChatsOn,
              subtitle: l10n.settingsRecentChatsOnHint,
              icon: const Icon(Icons.workspaces_outline),
            ),
            AppChoiceOption(
              value: false,
              title: l10n.settingsRecentChatsOff,
              subtitle: l10n.settingsRecentChatsOffHint,
              icon: const Icon(Icons.visibility_off_outlined),
            ),
          ],
          selected: visible,
          onChanged: (value) =>
              unawaited(context.read<RecentChatsCubit>().setVisible(value)),
        ),
      ],
    );
  }
}
