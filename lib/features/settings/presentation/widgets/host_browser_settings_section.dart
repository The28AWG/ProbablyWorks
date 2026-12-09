import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/hosts/presentation/bloc/host_browser_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Настройка файлового менеджера хоста: скрывать или показывать скрытые записи.
///
/// Это настройка устройства, а не агента: она не меняет права на Host и не
/// влияет на инструменты модели. Значение применяется сразу, потому что диалог
/// выбора папки слушает тот же [HostBrowserCubit].
class HostBrowserSettingsSection extends StatelessWidget {
  const HostBrowserSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final hidden = context.watch<HostBrowserCubit>().state;
    return AppSection(
      title: l10n.settingsHostBrowserTitle,
      description: l10n.settingsHostBrowserHint,
      children: [
        AppChoiceGroup<bool>(
          options: [
            AppChoiceOption(
              value: true,
              title: l10n.settingsHostBrowserHideHidden,
              subtitle: l10n.settingsHostBrowserHideHiddenHint,
              icon: const Icon(Icons.visibility_off_outlined),
            ),
            AppChoiceOption(
              value: false,
              title: l10n.settingsHostBrowserShowHidden,
              subtitle: l10n.settingsHostBrowserShowHiddenHint,
              icon: const Icon(Icons.visibility_outlined),
            ),
          ],
          selected: hidden,
          onChanged: (value) =>
              unawaited(context.read<HostBrowserCubit>().setHideHidden(value)),
        ),
      ],
    );
  }
}
