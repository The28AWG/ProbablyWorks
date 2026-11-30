import 'package:material_ui/material_ui.dart';

/// Единые уведомления: плавающая полоса внизу с необязательным действием.
/// Заменяет разрозненные `ScaffoldMessenger.showSnackBar` с ручными стилями.
abstract final class AppSnackBar {
  const AppSnackBar._();

  static void show(
    BuildContext context,
    String message, {
    String? actionLabel,
    VoidCallback? onAction,
    Duration? duration,
  }) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: duration ?? const Duration(seconds: 4),
          action: actionLabel == null || onAction == null
              ? null
              : SnackBarAction(label: actionLabel, onPressed: onAction),
        ),
      );
  }
}
