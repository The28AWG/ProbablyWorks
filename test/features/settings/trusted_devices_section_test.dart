import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/settings/presentation/widgets/trusted_devices_section.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/client_device.dart';

/// Реестр устройств с изменяемой политикой подтверждений.
final class _FakeDevices implements ClientDevicesApi {
  _FakeDevices(this.items, {this.canBootstrapApprovals = true});

  List<ClientDeviceView> items;
  String? changedId;
  DeviceApprovalPolicy? changedPolicy;

  @override
  final bool canBootstrapApprovals;

  @override
  bool get supportsClientDevices => true;

  @override
  bool get supportsApprovalPolicy => true;

  @override
  Stream<List<ClientDeviceView>> get clientDevices =>
      const Stream<List<ClientDeviceView>>.empty();

  @override
  Future<List<ClientDeviceView>> refreshClientDevices() async => items;

  @override
  Future<void> setClientDeviceApprovalPolicy(
    String id,
    DeviceApprovalPolicy policy, {
    required int expectedRevision,
    bool bootstrap = false,
  }) async {
    changedId = id;
    changedPolicy = policy;
    items = [
      for (final item in items)
        if (item.id == id)
          ClientDeviceView(
            id: item.id,
            name: item.name,
            platform: item.platform,
            app: item.app,
            version: item.version,
            firstSeenAt: item.firstSeenAt,
            lastSeenAt: item.lastSeenAt,
            online: item.online,
            sessionCount: item.sessionCount,
            current: item.current,
            trusted: item.trusted,
            trustedAt: item.trustedAt,
            approvalPolicy: policy,
            approvalPolicyRevision: item.approvalPolicyRevision + 1,
          )
        else
          item,
    ];
  }

  @override
  Future<void> renameClientDevice(String id, String name) =>
      Future<void>.value();

  @override
  Future<void> disconnectClientDevice(String id) => Future<void>.value();
}

/// Доверие с одним сопряжённым текущим устройством.
final class _FakeTrust implements DeviceTrustApi {
  @override
  bool get supportsDeviceTrust => true;

  @override
  DeviceTrustState get trustState =>
      const DeviceTrustState(devicePaired: true, canPairCurrentDevice: false);

  @override
  Stream<DeviceTrustState> get trustChanges =>
      const Stream<DeviceTrustState>.empty();

  @override
  Stream<DevicePairingEvent> get pairingEvents =>
      const Stream<DevicePairingEvent>.empty();

  @override
  Future<DeviceTrustState> refreshDeviceTrust() async => trustState;

  @override
  Future<void> pairCurrentDevice() => Future<void>.value();

  @override
  Future<DevicePairingOffer> startDevicePairing() => throw UnimplementedError();

  @override
  Future<void> cancelDevicePairing(String id) => Future<void>.value();

  @override
  Future<void> revokeDeviceTrust(String deviceId) => Future<void>.value();

  @override
  Future<DeviceTrustUpdate> setTrustRequired(bool required) =>
      throw UnimplementedError();

  @override
  Future<void> recoverDeviceTrust(String recoveryKey) => Future<void>.value();

  @override
  Future<void> claimDevicePairing(String code) => Future<void>.value();
}

ClientDeviceView _device({
  required String id,
  required String name,
  required DeviceApprovalPolicy policy,
  required bool current,
}) => ClientDeviceView(
  id: id,
  name: name,
  platform: 'linux',
  app: 'ProbablyWorks',
  version: '2.0.0',
  firstSeenAt: DateTime.utc(2026, 11, 28),
  lastSeenAt: DateTime.utc(2026, 11, 28, 12),
  online: true,
  sessionCount: 1,
  current: current,
  trusted: true,
  trustedAt: DateTime.utc(2026, 11, 28),
  approvalPolicy: policy,
  approvalPolicyRevision: 1,
);

/// Собирает раздел с одним сопряжённым текущим устройством.
Future<void> _pump(WidgetTester tester, _FakeDevices devices) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: TrustedDevicesSection(
            trustApi: _FakeTrust(),
            devicesApi: devices,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows device approval policies and limits the menu', (
    tester,
  ) async {
    final devices = _FakeDevices([
      _device(
        id: 'desktop',
        name: 'Desktop',
        policy: DeviceApprovalPolicy.safe,
        current: true,
      ),
      _device(
        id: 'phone',
        name: 'Phone',
        policy: DeviceApprovalPolicy.destructive,
        current: false,
      ),
    ]);
    await _pump(tester, devices);

    expect(find.text('Approvals: safe only'), findsOneWidget);
    expect(find.text('Approvals: all'), findsOneWidget);
    expect(
      find.textContaining('Phone can grant full approval access'),
      findsOneWidget,
    );
    // Безопасное устройство не может выдать полное право: в его меню нет
    // пункта «все». Второй «Approvals: all» появился бы только как пункт меню.
    final menu = find.byTooltip('Change approval policy').first;
    await tester.ensureVisible(menu);
    await tester.tap(menu);
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(
        PopupMenuItem<DeviceApprovalPolicy>,
        'Approvals: all',
      ),
      findsNothing,
    );

    final unavailable = find.text('Approvals: unavailable');
    await tester.ensureVisible(unavailable);
    await tester.tap(unavailable);
    await tester.pumpAndSettle();
    expect(devices.changedId, 'desktop');
    expect(devices.changedPolicy, DeviceApprovalPolicy.none);
  });

  testWidgets('offers bootstrap when no device can grant full access', (
    tester,
  ) async {
    // Два безопасных устройства: выдать полное право некому, поэтому
    // локальный экран должен предложить bootstrap, а не отправлять к себе же.
    final devices = _FakeDevices([
      _device(
        id: 'desktop',
        name: 'Desktop',
        policy: DeviceApprovalPolicy.safe,
        current: true,
      ),
      _device(
        id: 'phone',
        name: 'Phone',
        policy: DeviceApprovalPolicy.safe,
        current: false,
      ),
    ]);
    await _pump(tester, devices);

    expect(
      find.textContaining('No device currently has full approval access'),
      findsOneWidget,
    );
    expect(find.text('Allow destructive actions'), findsOneWidget);
  });

  testWidgets('hides bootstrap on a remote profile', (tester) async {
    // Удалённый экран не читает `daemon.json` и не получает токен, поэтому
    // кнопка не должна обещать действие, которое сервер отклонит.
    final devices = _FakeDevices([
      _device(
        id: 'phone',
        name: 'Phone',
        policy: DeviceApprovalPolicy.safe,
        current: true,
      ),
    ], canBootstrapApprovals: false);
    await _pump(tester, devices);

    expect(find.text('Allow destructive actions'), findsNothing);
  });
}
