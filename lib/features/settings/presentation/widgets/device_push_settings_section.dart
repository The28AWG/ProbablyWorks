import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/workspace/presentation/widgets/client_presence.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/state_events_api.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/state/shared_state.dart';

/// Настройки push для каждого известного устройства.
///
/// URL и токен relay остаются общими для профиля, а здесь пользователь решает,
/// какие устройства вообще можно будить и в какое время. Раздел виден только
/// у нового демона: встроенный агент без реестра устройств не может адресовать
/// доставку.
class DevicePushSettingsSection extends StatefulWidget {
  const DevicePushSettingsSection({
    required this.deviceApi,
    required this.devicesApi,
    super.key,
  });

  final DevicePushApi deviceApi;
  final ClientDevicesApi devicesApi;

  @override
  State<DevicePushSettingsSection> createState() =>
      _DevicePushSettingsSectionState();
}

class _DevicePushSettingsSectionState extends State<DevicePushSettingsSection> {
  List<ClientDeviceView> _devices = const [];
  var _loading = true;
  String? _error;
  String? _savingDeviceId;
  StreamSubscription<SharedResource>? _changesSub;

  @override
  void initState() {
    super.initState();
    final Object source = widget.deviceApi;
    if (source is StateEventsApi) {
      // Настройку могли изменить в другом окне. Ресурс `push` общий для
      // relay и устройств, поэтому снимок перечитывается без собственного
      // потока событий.
      _changesSub = source.sharedStateChanges
          .where((resource) => resource == SharedResource.push)
          .listen((_) => unawaited(_load()));
    }
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_changesSub?.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final devices = await widget.devicesApi.refreshClientDevices();
      if (!mounted) return;
      setState(() {
        _devices = devices;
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

  Future<void> _savePreferences(
    ClientDeviceView device,
    DevicePushRegistration current, {
    DevicePushPolicy? policy,
    DeviceQuietHours? quietHours,
  }) async {
    final l10n = AppLocalizations.of(context);
    var saved = false;
    setState(() {
      _savingDeviceId = device.id;
      _error = null;
    });
    try {
      await widget.deviceApi.saveDevicePushPreferences(
        device.id,
        policy: policy ?? current.policy,
        quietHours: quietHours ?? current.quietHours,
        expectedRevision: current.revision,
      );
      saved = true;
      await _load();
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = '$error');
      // Конфликт ревизии уже объяснён сервером; снимок перечитываем, чтобы
      // повторный выбор отправлял новую ревизию, а не ту же устаревшую.
      await _load();
    } finally {
      if (mounted) setState(() => _savingDeviceId = null);
    }
    if (saved && mounted) AppSnackBar.show(context, l10n.settingsSaved);
  }

  /// Регистрирует токен, введённый пользователем.
  ///
  /// Платформенного провайдера push пока нет, поэтому токен вставляют вручную:
  /// это единственный способ получить адресную доставку и проверить её.
  /// Смещение зоны отправляет только экран самого устройства: иначе телефон
  /// получил бы зону десктопа, с которого вводили токен.
  Future<void> _registerToken(ClientDeviceView device) async {
    final l10n = AppLocalizations.of(context);
    final name = clientDeviceLabel(
      device,
      fallback: l10n.chatPresenceUnknownDevice,
    );
    final token = await showDialog<String>(
      context: context,
      builder: (_) => _RegisterTokenDialog(deviceName: name),
    );
    if (token == null || !mounted) return;
    setState(() {
      _savingDeviceId = device.id;
      _error = null;
    });
    try {
      await widget.deviceApi.registerDevicePushToken(
        device.id,
        token,
        platform: device.platform,
        utcOffsetMinutes: device.current
            ? DateTime.now().timeZoneOffset.inMinutes
            : null,
      );
      await _load();
      if (mounted) AppSnackBar.show(context, l10n.settingsDevicePushTokenSaved);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _savingDeviceId = null);
    }
  }

  Future<void> _editQuietHours(
    ClientDeviceView device,
    DevicePushRegistration current,
  ) async {
    // Окно задаётся в зоне устройства, а не того экрана, где открыт диалог.
    // Свою зону знает только само устройство: для чужой строки сохраняем
    // прежнее смещение, иначе «22:00–08:00» сдвинулось бы на разницу поясов.
    final offset = device.current
        ? DateTime.now().timeZoneOffset.inMinutes
        : current.quietHours.utcOffsetMinutes;
    final value = await showDialog<DeviceQuietHours>(
      context: context,
      builder: (_) => _QuietHoursDialog(
        initial: current.quietHours,
        utcOffsetMinutes: offset,
      ),
    );
    if (value == null || !mounted) return;
    await _savePreferences(device, current, quietHours: value);
  }

  /// Сохраняет выбранную политику устройства.
  void _selectPolicy(ClientDeviceView device, DevicePushPolicy policy) {
    final current = device.push ?? DevicePushRegistration(deviceId: device.id);
    unawaited(_savePreferences(device, current, policy: policy));
  }

  /// Открывает диалог тихих часов устройства.
  void _openQuietHours(ClientDeviceView device) {
    final current = device.push ?? DevicePushRegistration(deviceId: device.id);
    unawaited(_editQuietHours(device, current));
  }

  Future<void> _test(ClientDeviceView device) async {
    final l10n = AppLocalizations.of(context);
    try {
      await widget.deviceApi.testDevicePush(device.id);
      if (mounted) {
        AppSnackBar.show(context, l10n.settingsDevicePushTestSent);
      }
    } on Object catch (error) {
      if (mounted) {
        AppSnackBar.show(context, l10n.commonError('$error'));
      }
    }
  }

  Future<void> _revoke(ClientDeviceView device) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.settingsDevicePushRevoke,
      message: l10n.settingsDevicePushRevokeConfirm(
        clientDeviceLabel(device, fallback: l10n.chatPresenceUnknownDevice),
      ),
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.settingsDevicePushRevoke,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    try {
      await widget.deviceApi.revokeDevicePushToken(device.id);
      await _load();
    } on Object catch (error) {
      if (mounted) setState(() => _error = '$error');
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
    // Старый демон отвечает снимком устройств без поля `push`; раздел не
    // должен предлагать настройку, которая закончится 404.
    if (!widget.deviceApi.supportsDevicePush) {
      return const SizedBox.shrink();
    }
    final error = _error;
    if (_devices.isEmpty) {
      // Ошибка важнее пустого списка: сетевой сбой не должен выглядеть как
      // «к агенту ещё никто не подключался».
      return AppSection(
        title: l10n.settingsDevicePushTitle,
        description: l10n.settingsDevicePushHint,
        children: [
          if (error != null) ...[
            AppBanner(message: l10n.commonError(error), tone: AppTone.danger),
            const SizedBox(height: AppSpacing.md),
          ],
          AppCard(
            child: Text(
              l10n.settingsDevicePushNoDevices,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
        ],
      );
    }
    return AppSection(
      title: l10n.settingsDevicePushTitle,
      description: l10n.settingsDevicePushHint,
      children: [
        if (error != null) ...[
          AppBanner(message: l10n.commonError(error), tone: AppTone.danger),
          const SizedBox(height: AppSpacing.md),
        ],
        for (final device in _devices)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.md),
            child: _DevicePushCard(
              device: device,
              saving: _savingDeviceId == device.id,
              onPolicy: (policy) => _selectPolicy(device, policy),
              onQuietHours: () => _openQuietHours(device),
              // Тест без токена гарантированно вернёт 409: кнопка, которая
              // всегда падает, хуже недоступной.
              onTest: device.push?.hasToken == true
                  ? () => unawaited(_test(device))
                  : null,
              onRegister: () => unawaited(_registerToken(device)),
              onRevoke: device.push?.hasToken == true
                  ? () => _revoke(device)
                  : null,
            ),
          ),
      ],
    );
  }
}

/// Карточка одного устройства: политика, тихие часы и действия.
class _DevicePushCard extends StatelessWidget {
  const _DevicePushCard({
    required this.device,
    required this.saving,
    required this.onPolicy,
    required this.onQuietHours,
    required this.onTest,
    required this.onRegister,
    required this.onRevoke,
  });

  final ClientDeviceView device;
  final bool saving;
  final ValueChanged<DevicePushPolicy> onPolicy;
  final VoidCallback onQuietHours;

  /// Тест устройства. `null` без токена: доставлять некуда.
  final VoidCallback? onTest;
  final VoidCallback onRegister;
  final VoidCallback? onRevoke;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final registration =
        device.push ?? DevicePushRegistration(deviceId: device.id);
    final name = clientDeviceLabel(
      device,
      fallback: l10n.chatPresenceUnknownDevice,
    );
    final quiet = registration.quietHours;
    final status = [
      if (device.online)
        l10n.chatPresenceActiveNow
      else
        l10n.chatPresenceLastSeen(
          _formatDeviceTime(context, device.lastSeenAt),
        ),
      if (device.current) l10n.chatPresenceCurrent,
    ].join(' · ');
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                clientPlatformIcon(device.platform),
                size: 20,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium,
                    ),
                    Text(
                      status,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (!registration.hasToken)
                MetaChip(label: l10n.settingsDevicePushNoToken)
              else
                MetaChip(label: l10n.settingsDevicePushTokenReady),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.settingsDevicePushPolicy,
                  style: theme.textTheme.labelLarge,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              AppSelect<DevicePushPolicy>(
                value: registration.policy,
                width: AppLayout.selectWidth,
                enabled: !saving,
                entries: [
                  AppSelectEntry(
                    value: DevicePushPolicy.all,
                    label: l10n.settingsDevicePushAll,
                  ),
                  AppSelectEntry(
                    value: DevicePushPolicy.decisions,
                    label: l10n.settingsDevicePushDecisions,
                  ),
                  AppSelectEntry(
                    value: DevicePushPolicy.off,
                    label: l10n.settingsDevicePushOff,
                  ),
                ],
                onChanged: saving ? null : onPolicy,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Row(
            children: [
              Expanded(
                child: Text(
                  quiet.enabled
                      ? l10n.settingsDevicePushQuietWindow(
                          _formatMinutes(quiet.startMinutes),
                          _formatMinutes(quiet.endMinutes),
                        )
                      : l10n.settingsDevicePushQuietOff,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              TextButton(
                onPressed: saving ? null : onQuietHours,
                child: Text(l10n.settingsDevicePushQuietEdit),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.sm,
            children: [
              TextButton(
                onPressed: saving ? null : onRegister,
                child: Text(
                  registration.hasToken
                      ? l10n.settingsDevicePushReplace
                      : l10n.settingsDevicePushRegister,
                ),
              ),
              OutlinedButton(
                onPressed: saving ? null : onTest,
                child: Text(l10n.settingsDevicePushTest),
              ),
              if (onRevoke case final revoke?)
                TextButton(
                  onPressed: saving ? null : revoke,
                  child: Text(l10n.settingsDevicePushRevoke),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Диалог тихих часов: включение и границы в локальном времени устройства.
///
/// [utcOffsetMinutes] — зона целевого устройства, а не экрана, где открыт
/// диалог: чужое смещение сдвинуло бы окно на разницу поясов.
class _QuietHoursDialog extends StatefulWidget {
  const _QuietHoursDialog({
    required this.initial,
    required this.utcOffsetMinutes,
  });

  final DeviceQuietHours initial;
  final int utcOffsetMinutes;

  @override
  State<_QuietHoursDialog> createState() => _QuietHoursDialogState();
}

class _QuietHoursDialogState extends State<_QuietHoursDialog> {
  late var _enabled = widget.initial.enabled;
  late var _start = widget.initial.startMinutes;
  late var _end = widget.initial.endMinutes;
  String? _error;

  /// Проверяет окно и возвращает выбранные тихие часы.
  void _submit() {
    if (_enabled && _start == _end) {
      setState(
        () =>
            _error = AppLocalizations.of(context).settingsDevicePushQuietEmpty,
      );
      return;
    }
    Navigator.pop(
      context,
      DeviceQuietHours(
        enabled: _enabled,
        startMinutes: _start,
        endMinutes: _end,
        utcOffsetMinutes: widget.utcOffsetMinutes,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    // Шаг — полчаса, но уже сохранённое значение не округляется: иначе
    // открытие диалога молча сдвигало бы границу окна.
    final minutes = <int>{
      for (
        var minute = 0;
        minute < DeviceQuietHours.minutesPerDay;
        minute += 30
      )
        minute,
      _start,
      _end,
    }.toList()..sort();
    final entries = [
      for (final minute in minutes)
        AppSelectEntry(value: minute, label: _formatMinutes(minute)),
    ];
    return AlertDialog(
      title: Text(l10n.settingsDevicePushQuietTitle),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.settingsDevicePushQuietHint,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.settingsDevicePushQuietEnabled,
                    style: Theme.of(context).textTheme.bodyLarge,
                  ),
                ),
                Switch(
                  value: _enabled,
                  onChanged: (value) => setState(() {
                    _enabled = value;
                    _error = null;
                  }),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            Row(
              children: [
                Expanded(child: Text(l10n.settingsDevicePushQuietStart)),
                AppSelect<int>(
                  value: _start,
                  entries: entries,
                  width: AppLayout.selectWidth,
                  onChanged: _enabled
                      ? (value) => setState(() => _start = value)
                      : null,
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.sm),
            Row(
              children: [
                Expanded(child: Text(l10n.settingsDevicePushQuietEnd)),
                AppSelect<int>(
                  value: _end,
                  entries: entries,
                  width: AppLayout.selectWidth,
                  onChanged: _enabled
                      ? (value) => setState(() => _end = value)
                      : null,
                ),
              ],
            ),
            if (_error case final error?) ...[
              const SizedBox(height: AppSpacing.md),
              AppBanner(message: error, tone: AppTone.danger),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(onPressed: _submit, child: Text(l10n.commonSave)),
      ],
    );
  }
}

/// Диалог регистрации push-токена устройства.
///
/// Токен — секрет транспорта, поэтому поле скрыто, не копируется в интерфейс и
/// после сохранения наружу не возвращается: агент отдаёт только `hasToken`.
class _RegisterTokenDialog extends StatefulWidget {
  const _RegisterTokenDialog({required this.deviceName});

  /// Подпись устройства: пользователь видит, кому принадлежит токен.
  final String deviceName;

  @override
  State<_RegisterTokenDialog> createState() => _RegisterTokenDialogState();
}

class _RegisterTokenDialogState extends State<_RegisterTokenDialog> {
  final _token = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _token.dispose();
    super.dispose();
  }

  /// Проверяет ввод и возвращает токен без окружающих пробелов.
  void _submit() {
    final value = _token.text.trim();
    if (value.isEmpty) {
      setState(
        () =>
            _error = AppLocalizations.of(context)
                .settingsDevicePushTokenRequired,
      );
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(
        l10n.settingsDevicePushRegisterTitle(widget.deviceName),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.settingsDevicePushRegisterHint,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: AppSpacing.md),
            AppTextField(
              controller: _token,
              label: l10n.settingsDevicePushTokenLabel,
              obscure: true,
              autofocus: true,
              error: _error,
              onSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(onPressed: _submit, child: Text(l10n.commonSave)),
      ],
    );
  }
}

/// Минуты от полуночи в `HH:mm`.
String _formatMinutes(int minutes) {
  final hours = (minutes ~/ 60).toString().padLeft(2, '0');
  final rest = (minutes % 60).toString().padLeft(2, '0');
  return '$hours:$rest';
}

/// Дата и время последней активности устройства в локальной зоне.
String _formatDeviceTime(BuildContext context, DateTime at) {
  final local = at.toLocal();
  final material = MaterialLocalizations.of(context);
  final date = material.formatShortDate(local);
  final time = material.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: true,
  );
  return '$date, $time';
}
