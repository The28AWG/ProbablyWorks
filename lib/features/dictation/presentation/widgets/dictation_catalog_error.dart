import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';

/// Показывает ошибку в том окне, где пользователь управляет моделями.
/// Повтор перечитывает каталог, но не повторяет изменяющую команду.
class DictationCatalogError extends StatelessWidget {
  const DictationCatalogError({required this.message, this.retry, super.key});

  final String message;
  final Future<void> Function()? retry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final refresh = retry;
    return AppBanner(
      margin: EdgeInsets.zero,
      icon: Icons.error_outline,
      tone: AppTone.danger,
      message: refresh == null
          ? l10n.dictationModelFailed(message)
          : l10n.dictationCatalogFailed(message),
      action: refresh == null
          ? null
          : TextButton(
              onPressed: () => unawaited(refresh()),
              child: Text(l10n.commonRetry),
            ),
    );
  }
}
