import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/guest_handoff_api.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Диалог «Открыть на другом устройстве»: QR, код с чужого экрана и срок.
///
/// Ссылка открывает только этот чат и не содержит API-токена. Пока владелец не
/// введёт код, который показал гостевой экран, доступа нет. Код привязан к
/// конкретной ссылке, поэтому подменённый QR не подтвердит чужую запись.
class GuestHandoffDialog extends StatefulWidget {
  const GuestHandoffDialog({
    required this.create,
    required this.confirm,
    required this.revoke,
    this.updates,
    super.key,
  });

  /// Создаёт новую ссылку для выбранной области доступа.
  final Future<GuestHandoffGrant?> Function(GuestHandoffScope scope) create;

  /// Подтверждает код, показанный гостевым экраном.
  final Future<void> Function(String grantId, String code) confirm;

  /// Закрывает доступ досрочно.
  final Future<void> Function(String grantId) revoke;

  /// Подтверждения и закрытия ссылок, адресованные этому экрану.
  final Stream<GuestHandoffUpdate>? updates;

  @override
  State<GuestHandoffDialog> createState() => _GuestHandoffDialogState();
}

class _GuestHandoffDialogState extends State<GuestHandoffDialog> {
  final _code = TextEditingController();
  Timer? _timer;
  StreamSubscription<GuestHandoffUpdate>? _sub;
  GuestHandoffGrant? _grant;
  GuestHandoffScope _scope = GuestHandoffScope.read;
  Duration _left = Duration.zero;
  bool _loading = true;
  bool _creating = false;
  bool _confirming = false;
  bool _approved = false;
  bool _closed = false;
  String? _error;
  String _deviceName = '';

  @override
  void initState() {
    super.initState();
    _sub = widget.updates?.listen(_onUpdate);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    unawaited(_createGrant());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _sub?.cancel();
    _code.dispose();
    // Неподтверждённая ссылка не должна переживать диалог. Подтверждённый
    // доступ остаётся: пользователь мог закрыть диалог, оставив экран.
    final grant = _grant;
    if (!_closed && !_approved && grant != null) {
      unawaited(widget.revoke(grant.id));
    }
    super.dispose();
  }

  void _onUpdate(GuestHandoffUpdate update) {
    final grant = _grant;
    if (grant == null || update.grantId != grant.id) return;
    if (!mounted) return;
    switch (update) {
      case GuestHandoffApproved():
        setState(() {
          _approved = true;
          _deviceName = update.deviceName;
          _error = null;
        });
      case GuestHandoffClosed():
        _closed = true;
        setState(() {
          _approved = false;
          _grant = null;
          _error = AppLocalizations.of(context).guestHandoffExpired;
        });
    }
  }

  Future<void> _createGrant() async {
    if (_creating) return;
    _creating = true;
    if (!mounted) {
      _creating = false;
      return;
    }
    final previous = _grant;
    if (previous != null && !_approved) {
      // Смена области доступа — это новая ссылка: старый код не должен
      // остаться действительным с прежними правами.
      await widget.revoke(previous.id);
    }
    if (!mounted) {
      _creating = false;
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
      _approved = false;
      // Новая ссылка живёт своей жизнью: прежнее закрытие не должно мешать
      // отозвать её при закрытии диалога.
      _closed = false;
      _grant = null;
      _deviceName = '';
    });
    try {
      final grant = await widget.create(_scope);
      if (!mounted) {
        // Диалог закрыли, пока сервер создавал ссылку. Без отзыва она
        // осталась бы висеть до истечения срока.
        if (grant != null) unawaited(widget.revoke(grant.id));
        return;
      }
      setState(() {
        _grant = grant;
        _loading = false;
        _left = _remaining(grant);
      });
      // Код принадлежит прежней записи: после смены области доступа или
      // повторного выпуска он уже не подойдёт к новой ссылке.
      _code.clear();
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = AppLocalizations.of(context).guestHandoffFailed;
      });
    } finally {
      _creating = false;
    }
  }

  /// Меняет область доступа и выпускает новую ссылку.
  ///
  /// Старый код не должен действовать с новыми правами, поэтому прежняя
  /// запись сначала отзывается внутри [_createGrant].
  void _onScopeSelected(Set<GuestHandoffScope> selection) {
    if (_confirming) return;
    final value = selection.first;
    if (value == _scope) return;
    _scope = value;
    unawaited(_createGrant());
  }

  Duration _remaining(GuestHandoffGrant? grant) {
    if (grant == null) return Duration.zero;
    final left = grant.expiresAt.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  void _tick() {
    if (_loading || _grant == null) return;
    final left = _remaining(_grant);
    if (left == Duration.zero) {
      _closed = true;
      if (!mounted) return;
      setState(() {
        _grant = null;
        _approved = false;
        _error = AppLocalizations.of(context).guestHandoffExpired;
      });
      return;
    }
    if (mounted) setState(() => _left = left);
  }

  Future<void> _confirm() async {
    final grant = _grant;
    final code = _code.text.trim();
    if (grant == null || code.isEmpty || _confirming) return;
    setState(() {
      _confirming = true;
      _error = null;
    });
    try {
      await widget.confirm(grant.id, code);
      // Пока код проверялся, диалог мог перевыпустить ссылку: успех относится
      // к прежней записи и не должен отмечать новую как подтверждённую.
      if (!mounted || _grant?.id != grant.id) return;
      setState(() => _approved = true);
    } on AgentApiException catch (error) {
      if (!mounted || _grant?.id != grant.id) return;
      final gone =
          error.code == 'guest_handoff_attempts_exhausted' ||
          error.code == 'guest_handoff_unavailable';
      setState(() {
        _error = switch (error.code) {
          'guest_handoff_code_invalid' => AppLocalizations.of(
            context,
          ).guestHandoffWrongCode,
          'guest_handoff_attempts_exhausted' || 'guest_handoff_unavailable' =>
            AppLocalizations.of(context).guestHandoffExpired,
          _ => AppLocalizations.of(context).guestHandoffFailed,
        };
        if (gone) {
          // Ссылка больше не действует: оставлять QR и поле кода нельзя,
          // следующий ввод всё равно получит отказ.
          _closed = true;
          _grant = null;
        }
      });
    } on Object {
      if (!mounted || _grant?.id != grant.id) return;
      setState(() {
        _error = AppLocalizations.of(context).guestHandoffFailed;
      });
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  Future<void> _closeAccess() async {
    final grant = _grant;
    _closed = true;
    if (grant != null) await widget.revoke(grant.id);
    if (mounted) Navigator.of(context).pop();
  }

  String _clock(Duration value) {
    final minutes = value.inMinutes;
    final seconds = value.inSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  /// Указывает ли ссылка только на этот компьютер.
  ///
  /// Демон по умолчанию слушает loopback: QR откроется в браузере здесь же, но
  /// не на телевизоре или чужом компьютере. Диалог объясняет это заранее.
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
    return AlertDialog(
      title: Text(
        l10n.guestHandoffTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 400,
        child: SingleChildScrollView(
          // ignore: avoid-returning-widgets, часть диалога зависит от его состояния и не переиспользуется
          child: _content(l10n, theme),
        ),
      ),
      actions: [
        if (_approved && _grant != null)
          TextButton(
            onPressed: _closeAccess,
            child: Text(l10n.guestHandoffRevoke),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.guestHandoffClose),
        ),
      ],
    );
  }

  Widget _content(AppLocalizations l10n, ThemeData theme) {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    final grant = _grant;
    if (grant == null) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _error ?? l10n.guestHandoffFailed,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              onPressed: _createGrant,
              child: Text(l10n.guestHandoffRetry),
            ),
          ),
        ],
      );
    }
    // ignore: avoid-returning-widgets, часть диалога зависит от его состояния и не переиспользуется
    if (_approved) return _approvedContent(l10n, theme);
    // ignore: avoid-returning-widgets, часть диалога зависит от его состояния и не переиспользуется
    return _qrContent(l10n, theme, grant);
  }

  Widget _approvedContent(AppLocalizations l10n, ThemeData theme) {
    final device = _deviceName.isEmpty
        ? l10n.guestHandoffOtherDevice
        : _deviceName;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(Icons.check_circle_outline, color: theme.colorScheme.primary),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                l10n.guestHandoffApprovedOn(device),
                style: theme.textTheme.titleMedium,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          l10n.guestHandoffApprovedHint(_clock(_left)),
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          _scope == GuestHandoffScope.approve
              ? l10n.guestHandoffScopeApproveHint
              : l10n.guestHandoffScopeReadHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _qrContent(
    AppLocalizations l10n,
    ThemeData theme,
    GuestHandoffGrant grant,
  ) {
    final base = Uri.tryParse(grant.url);
    final reachability = base == null
        ? grant.url
        : '${base.scheme}://${base.authority}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Text(
          l10n.guestHandoffHint,
          style: theme.textTheme.bodyMedium,
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.md),
        // Белая подложка обязательна: QR должен читаться в тёмной теме.
        DecoratedBox(
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: AppRadius.lgAll,
          ),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.sm),
            child: QrImageView(
              data: grant.url,
              version: QrVersions.auto,
              size: 200,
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
        SegmentedButton<GuestHandoffScope>(
          segments: [
            ButtonSegment(
              value: GuestHandoffScope.read,
              icon: const Icon(Icons.visibility_outlined),
              label: Text(l10n.guestHandoffScopeRead),
            ),
            ButtonSegment(
              value: GuestHandoffScope.approve,
              icon: const Icon(Icons.task_alt_outlined),
              label: Text(l10n.guestHandoffScopeApprove),
            ),
          ],
          selected: {_scope},
          showSelectedIcon: false,
          // Пока код проверяется, перевыпуск ссылки смешал бы две записи:
          // успех подтверждения относился бы уже к другой.
          onSelectionChanged: _confirming ? null : _onScopeSelected,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          _scope == GuestHandoffScope.approve
              ? l10n.guestHandoffScopeApproveHint
              : l10n.guestHandoffScopeReadHint,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          l10n.guestHandoffExpires(_clock(_left)),
          style: theme.textTheme.labelLarge,
        ),
        const SizedBox(height: AppSpacing.md),
        AppTextField(
          controller: _code,
          label: l10n.guestHandoffCodeLabel,
          hint: l10n.guestHandoffCodeHintText,
          helper: l10n.guestHandoffCodeHelp,
          mono: true,
          onSubmitted: (_) => unawaited(_confirm()),
        ),
        const SizedBox(height: AppSpacing.sm),
        SizedBox(
          width: double.infinity,
          child: FilledButton(
            onPressed: _confirming ? null : _confirm,
            child: Text(
              _confirming
                  ? l10n.guestHandoffConfirming
                  : l10n.guestHandoffConfirm,
            ),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            _error!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
            textAlign: TextAlign.center,
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        SelectableText(
          reachability,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l10n.guestHandoffReachability(reachability),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          textAlign: TextAlign.center,
        ),
        if (_isLoopback(base)) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            l10n.guestHandoffLoopbackWarning,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ],
    );
  }
}
