import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/workspace/presentation/widgets/client_presence.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Доверенные устройства и сопряжение.
///
/// Раздел показывает, какие устройства прошли сопряжение, позволяет добавить
/// новое по одноразовому коду и отозвать доверие. Ключи устройств не
/// показываются: пользователь видит только имя, статус и действия.
class TrustedDevicesSection extends StatefulWidget {
  const TrustedDevicesSection({
    required this.trustApi,
    required this.devicesApi,
    super.key,
  });

  final DeviceTrustApi trustApi;
  final ClientDevicesApi devicesApi;

  @override
  State<TrustedDevicesSection> createState() => _TrustedDevicesSectionState();
}

class _TrustedDevicesSectionState extends State<TrustedDevicesSection> {
  List<ClientDeviceView> _devices = const [];
  DeviceTrustState _trust = const DeviceTrustState();
  var _loading = true;
  var _busy = false;
  String? _error;
  StreamSubscription<List<ClientDeviceView>>? _devicesSub;
  StreamSubscription<DeviceTrustState>? _trustSub;

  @override
  void initState() {
    super.initState();
    _trust = widget.trustApi.trustState;
    // Список и настройка могут измениться в другом окне: сервер присылает их
    // вместе со снимком присутствия, поэтому отдельные запросы не нужны.
    _devicesSub = widget.devicesApi.clientDevices.listen((devices) {
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _loading = false;
      });
    });
    _trustSub = widget.trustApi.trustChanges.listen((state) {
      if (mounted) setState(() => _trust = state);
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_devicesSub?.cancel());
    unawaited(_trustSub?.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final devices = await widget.devicesApi.refreshClientDevices();
      if (!mounted) return;
      setState(() {
        _devices = devices;
        _trust = widget.trustApi.trustState;
        _loading = false;
        _error = null;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  /// Сопряжено ли представление, от которого открыт раздел.
  ///
  /// Берём признак сервера, а не запись в списке устройств: запись может
  /// остаться доверенной и после того, как клиент потерял свой ключ.
  bool get _paired => _trust.devicePaired;

  /// Сопрягает текущее устройство без кода.
  Future<void> _pairThisDevice() async {
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.trustApi.pairCurrentDevice();
      await _load();
      if (mounted) {
        AppSnackBar.show(context, l10n.agentProfilesPaired);
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _startPairing() async {
    final l10n = AppLocalizations.of(context);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final offer = await widget.trustApi.startDevicePairing();
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (_) => _PairingDialog(offer: offer, api: widget.trustApi),
      );
      await _load();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted && _error == null) {
      AppSnackBar.show(context, l10n.settingsTrustedDevicesPairingClosed);
    }
  }

  Future<void> _setRequired(bool required) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      // Включение требования на несопряжённом устройстве сначала сопрягает
      // его. Так «включить сопряжение» не оставляет текущее устройство без
      // ключа и не требует отдельного кода для себя.
      if (required && !_paired) {
        if (!_trust.canPairCurrentDevice) {
          if (mounted) {
            AppSnackBar.show(
              context,
              AppLocalizations.of(context).settingsTrustedDevicesPairFirst,
            );
          }
          return;
        }
        await widget.trustApi.pairCurrentDevice();
        await _load();
        if (!mounted) return;
      }
      final update = await widget.trustApi.setTrustRequired(required);
      if (!mounted) return;
      setState(() => _trust = update.state);
      await _load();
      if (!mounted) return;
      final recoveryKey = update.recoveryKey;
      if (recoveryKey != null) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _RecoveryKeyDialog(recoveryKey: recoveryKey),
        );
      }
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _revoke(ClientDeviceView device) async {
    final l10n = AppLocalizations.of(context);
    final name = clientDeviceLabel(
      device,
      fallback: l10n.chatPresenceUnknownDevice,
    );
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.settingsTrustedDevicesRevoke,
      message: l10n.settingsTrustedDevicesRevokeConfirm(name),
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.settingsTrustedDevicesRevoke,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.trustApi.revokeDeviceTrust(device.id);
      await _load();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(AppSpacing.lg),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    // Старый демон не присылает настройку доверия: раздел не должен
    // предлагать сопряжение, которое закончится 404.
    if (!widget.trustApi.supportsDeviceTrust) {
      return const SizedBox.shrink();
    }
    final error = _error;
    final trusted = [
      for (final device in _devices)
        if (device.trusted) device,
    ];
    final paired = _paired;
    return AppSection(
      title: l10n.settingsTrustedDevicesTitle,
      description: l10n.settingsTrustedDevicesHint,
      trailing: paired
          ? FilledButton.icon(
              onPressed: _busy ? null : _startPairing,
              icon: const Icon(Icons.qr_code_2_outlined),
              label: Text(l10n.settingsTrustedDevicesAdd),
            )
          : null,
      children: [
        if (error != null) ...[
          AppBanner(message: l10n.commonError(error), tone: AppTone.danger),
          const SizedBox(height: AppSpacing.md),
        ],
        if (paired)
          AppBanner(
            message: l10n.settingsTrustedDevicesSelfPairedHint,
            tone: AppTone.success,
          )
        else if (_trust.canPairCurrentDevice)
          _PairSelfCard(busy: _busy, onPair: _pairThisDevice)
        else
          AppBanner(
            message: l10n.settingsTrustedDevicesNotPaired,
            tone: AppTone.warning,
          ),
        const SizedBox(height: AppSpacing.md),
        if (_trust.required && !_trust.recoveryKeySet) ...[
          AppBanner(
            message: l10n.settingsTrustedDevicesNoRecoveryKey,
            tone: AppTone.warning,
          ),
          const SizedBox(height: AppSpacing.md),
        ],
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Switch(
                value: _trust.required,
                onChanged: _busy ? null : _setRequired,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                l10n.settingsTrustedDevicesRequired,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l10n.settingsTrustedDevicesRequiredHint,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        if (trusted.isEmpty)
          AppCard(
            child: Text(
              l10n.settingsTrustedDevicesEmpty,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          )
        else
          for (final device in trusted)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _TrustedDeviceCard(
                device: device,
                busy: _busy,
                onRevoke: () => _revoke(device),
              ),
            ),
      ],
    );
  }
}

class _PairSelfCard extends StatelessWidget {
  const _PairSelfCard({required this.busy, required this.onPair});

  final bool busy;
  final VoidCallback onPair;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AppCard(
      child: Row(
        children: [
          Icon(
            Icons.verified_user_outlined,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.settingsTrustedDevicesPairThis,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                Text(
                  l10n.settingsTrustedDevicesPairThisHint,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          FilledButton(
            onPressed: busy ? null : onPair,
            child: Text(l10n.settingsTrustedDevicesPairThisAction),
          ),
        ],
      ),
    );
  }
}

class _TrustedDeviceCard extends StatelessWidget {
  const _TrustedDeviceCard({
    required this.device,
    required this.busy,
    required this.onRevoke,
  });

  final ClientDeviceView device;
  final bool busy;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final name = clientDeviceLabel(
      device,
      fallback: l10n.chatPresenceUnknownDevice,
    );
    final trustedAt = device.trustedAt;
    return AppCard(
      child: Row(
        children: [
          Icon(Icons.verified_user_outlined, color: scheme.primary),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: Theme.of(context).textTheme.titleSmall),
                Text(
                  [
                    if (device.online)
                      l10n.settingsTrustedDevicesOnline
                    else
                      l10n.settingsTrustedDevicesOffline,
                    if (trustedAt != null)
                      l10n.settingsTrustedDevicesTrustedAt(
                        MaterialLocalizations.of(context)
                            .formatShortDate(trustedAt.toLocal()),
                      ),
                    if (device.current) l10n.settingsTrustedDevicesCurrent,
                  ].join(' · '),
                  style: Theme.of(context).textTheme.bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: busy ? null : onRevoke,
            child: Text(l10n.settingsTrustedDevicesRevoke),
          ),
        ],
      ),
    );
  }
}

/// Диалог с одноразовым ключом восстановления.
///
/// Ключ показывается один раз, в момент включения требования, и в базе
/// остаётся только его хеш. Повторно посмотреть нечего: если ключ утерян,
/// требование выключают и включают заново, чтобы выпустить новый.
class _RecoveryKeyDialog extends StatelessWidget {
  const _RecoveryKeyDialog({required this.recoveryKey});

  final String recoveryKey;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(l10n.settingsTrustedDevicesRecoveryKeyTitle),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.settingsTrustedDevicesRecoveryKeyHint),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(
                  child: SelectableText(
                    recoveryKey,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                CopyButton(textOf: () => recoveryKey),
              ],
            ),
          ],
        ),
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.settingsTrustedDevicesRecoveryKeySaved),
        ),
      ],
    );
  }
}

class _PairingDialog extends StatefulWidget {
  const _PairingDialog({required this.offer, required this.api});

  final DevicePairingOffer offer;
  final DeviceTrustApi api;

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  late Duration _remaining = widget.offer.expiresAt.difference(DateTime.now());
  Timer? _timer;
  StreamSubscription<DevicePairingEvent>? _eventsSub;
  var _cancelled = false;
  var _completed = false;
  var _pairedDeviceName = '';

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    // Устройство, которое погасило код, сообщает об этом событием. Диалог
    // меняется на «сопряжено» сразу, даже если новое устройство ещё не
    // появилось в списке.
    _eventsSub = widget.api.pairingEvents.listen((event) {
      if (event.pairingId != widget.offer.id) return;
      _timer?.cancel();
      if (!mounted) return;
      setState(() {
        _completed = true;
        _pairedDeviceName = event.deviceName;
      });
    });
  }

  void _tick() {
    final remaining = widget.offer.expiresAt.difference(DateTime.now());
    final next = remaining.isNegative ? Duration.zero : remaining;
    if (next == _remaining) {
      if (remaining.isNegative) _timer?.cancel();
      return;
    }
    if (!mounted) return;
    setState(() => _remaining = next);
    if (remaining.isNegative) _timer?.cancel();
  }

  @override
  void dispose() {
    _timer?.cancel();
    unawaited(_eventsSub?.cancel());
    super.dispose();
  }

  Future<void> _close() async {
    if (_cancelled) return;
    _cancelled = true;
    if (!_completed) {
      try {
        await widget.api.cancelDevicePairing(widget.offer.id);
      } on Object {
        // Код всё равно истечёт; отмена — уборка, а не гарантия.
      }
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    final expired = _remaining == Duration.zero;
    final seconds = _remaining.inSeconds;
    final time =
        '${(seconds ~/ 60).toString().padLeft(2, '0')}:'
        '${(seconds % 60).toString().padLeft(2, '0')}';
    return AlertDialog(
      title: Text(
        _completed
            ? l10n.settingsTrustedDevicesPairingDone
            : l10n.settingsTrustedDevicesPairingTitle,
      ),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: _completed
            ? Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(Icons.check_circle, color: scheme.primary),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          l10n.settingsTrustedDevicesPairingDone,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    _pairedDeviceName.isEmpty
                        ? l10n.settingsTrustedDevicesPairingDoneGeneric
                        : l10n.settingsTrustedDevicesPairingDoneHint(
                            _pairedDeviceName,
                          ),
                  ),
                ],
              )
            : Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(l10n.settingsTrustedDevicesPairingHint),
                  const SizedBox(height: AppSpacing.md),
                  Row(
                    children: [
                      Expanded(
                        child: SelectableText(
                          widget.offer.code,
                          style: Theme.of(context).textTheme.headlineMedium
                              ?.copyWith(letterSpacing: 4),
                        ),
                      ),
                      CopyButton(textOf: () => widget.offer.code),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Text(
                    expired
                        ? l10n.settingsTrustedDevicesPairingExpired
                        : l10n.settingsTrustedDevicesPairingTtl(time),
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
      ),
      actions: [
        if (_completed)
          FilledButton(onPressed: _close, child: Text(l10n.commonDone))
        else
          TextButton(onPressed: _close, child: Text(l10n.commonClose)),
      ],
    );
  }
}
