import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Диалог «Добавить с телефона»: QR, короткий код и срок ссылки.
///
/// Секрет ссылки находится во фрагменте URL, поэтому диалог не показывает его
/// отдельно: пользователь сканирует QR или открывает ссылку вручную. Короткий
/// код нужен для визуальной сверки — подменённый QR приведёт в другое окно, и
/// коды на телефоне и компьютере не совпадут.
class CompanionUploadDialog extends StatefulWidget {
  const CompanionUploadDialog({
    required this.grant,
    this.closedGrants,
    super.key,
  });

  final CompanionUploadGrant grant;

  /// Закрытия окна с сервера. По событию для [grant] диалог закрывается:
  /// ссылка больше не действует, и показывать её дальше вредно.
  final Stream<CompanionGrantClosed>? closedGrants;

  @override
  State<CompanionUploadDialog> createState() => _CompanionUploadDialogState();
}

class _CompanionUploadDialogState extends State<CompanionUploadDialog> {
  Timer? _timer;
  StreamSubscription<CompanionGrantClosed>? _closedSub;
  late Duration _left = _remaining();

  @override
  void initState() {
    super.initState();
    _closedSub = widget.closedGrants?.listen((event) {
      if (event.grantId != widget.grant.id) return;
      if (!mounted) return;
      Navigator.of(context).maybePop();
    });
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final left = _remaining();
      if (left == Duration.zero) {
        _timer?.cancel();
        _timer = null;
        // Ссылка истекла по часам этого экрана: дальше показывать QR нечего.
        if (mounted) Navigator.of(context).maybePop();
        return;
      }
      if (mounted) setState(() => _left = left);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    _closedSub?.cancel();
    super.dispose();
  }

  Duration _remaining() {
    final left = widget.grant.expiresAt.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  String _clock(Duration value) {
    final minutes = value.inMinutes;
    final seconds = value.inSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  /// Указывает ли ссылка только на этот компьютер.
  ///
  /// Демон по умолчанию слушает loopback: QR откроется в браузере на том же
  /// компьютере, но не на телефоне. Диалог объясняет это до сканирования.
  static bool _isLoopback(Uri? uri) {
    final host = uri?.host;
    return host == '127.0.0.1' ||
        host == 'localhost' ||
        host == '::1' ||
        host == '[::1]';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final base = Uri.tryParse(widget.grant.url);
    final reachability = base == null
        ? widget.grant.url
        : '${base.scheme}://${base.authority}';
    return AlertDialog(
      title: Text(
        l10n.companionTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 380,
        // Контент выше низкого окна: QR и подсказки должны прокручиваться,
        // иначе кнопка «Готово» уезжает за экран.
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Text(
                l10n.companionHint,
                style: theme.textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.md),
              // Белая подложка обязательна: QR-код должен оставаться читаемым в
              // тёмной теме, иначе камера телефона не находит контраст.
              DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: AppRadius.lgAll,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: QrImageView(
                    data: widget.grant.url,
                    version: QrVersions.auto,
                    size: 220,
                    backgroundColor: Colors.white,
                    eyeStyle: const QrEyeStyle(
                      eyeShape: QrEyeShape.square,
                      color: Colors.black,
                    ),
                    dataModuleStyle: const QrDataModuleStyle(
                      dataModuleShape: QrDataModuleShape.square,
                      color: Colors.black,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                l10n.companionCode,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              SelectableText(
                widget.grant.code,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l10n.companionCodeHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                l10n.companionExpires(_clock(_left)),
                style: theme.textTheme.labelLarge,
              ),
              const SizedBox(height: AppSpacing.xs),
              SelectableText(
                reachability,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l10n.companionReachability(reachability),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              if (_isLoopback(base)) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionLoopbackWarning,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.companionClose),
        ),
      ],
    );
  }
}
