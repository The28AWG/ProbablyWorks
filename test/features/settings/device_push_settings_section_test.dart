import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/settings/presentation/widgets/device_push_settings_section.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_push.dart';

/// Адаптер адресного push и реестра устройств для проверки раздела настроек.
///
/// Держит одно устройство и записывает вызовы, чтобы тест видел, что именно
/// уходит в API: токен, смещение зоны, политику и ревизию.
final class _FakeDevicePush implements DevicePushApi, ClientDevicesApi {
  _FakeDevicePush({DevicePushRegistration? push, this.current = true})
    : _push =
          push ??
          const DevicePushRegistration(
            deviceId: 'phone',
            hasToken: true,
            revision: 3,
            quietHours: DeviceQuietHours(
              enabled: true,
              startMinutes: 23 * 60,
              endMinutes: 7 * 60,
            ),
          );

  /// Это экран самого устройства или чужая строка в общем списке.
  final bool current;

  /// Снимок устройств не загрузился: так проверяется состояние ошибки.
  var loadFails = false;

  DevicePushRegistration _push;
  String? registeredToken;
  int? registeredOffset;
  DevicePushPolicy? savedPolicy;
  DeviceQuietHours? savedQuietHours;
  int? savedRevision;
  var revoked = false;

  /// Устройство: единственное и текущее, как на экране самого телефона.
  ClientDeviceView get _device => ClientDeviceView(
    id: 'phone',
    name: 'Телефон',
    platform: 'android',
    app: 'ProbablyWorks',
    version: '2.0.0',
    firstSeenAt: DateTime.utc(2026, 11, 28),
    lastSeenAt: DateTime.utc(2026, 11, 28, 12),
    online: true,
    sessionCount: 1,
    current: current,
    push: _push,
  );

  @override
  bool get supportsDevicePush => true;

  @override
  bool get supportsClientDevices => true;

  @override
  bool get supportsApprovalPolicy => false;

  @override
  bool get canBootstrapApprovals => false;

  @override
  Future<void> setClientDeviceApprovalPolicy(
    String id,
    DeviceApprovalPolicy policy, {
    required int expectedRevision,
    bool bootstrap = false,
  }) => Future<void>.value();

  @override
  Stream<List<ClientDeviceView>> get clientDevices =>
      Stream<List<ClientDeviceView>>.empty();

  @override
  Future<List<ClientDeviceView>> refreshClientDevices() async {
    if (loadFails) {
      throw const AgentApiException(503, 'offline', 'agent is unreachable');
    }
    return [_device];
  }

  @override
  Future<void> renameClientDevice(String id, String name) =>
      Future<void>.value();

  @override
  Future<void> disconnectClientDevice(String id) => Future<void>.value();

  @override
  Future<DevicePushRegistration?> devicePush(String deviceId) async => _push;

  @override
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    registeredToken = token;
    registeredOffset = utcOffsetMinutes;
    _push = DevicePushRegistration(
      deviceId: deviceId,
      policy: _push.policy,
      quietHours: _push.quietHours,
      hasToken: true,
      revision: _push.revision + 1,
      platform: platform,
    );
  }

  @override
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    savedPolicy = policy;
    savedQuietHours = quietHours;
    savedRevision = expectedRevision;
    _push = DevicePushRegistration(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      hasToken: _push.hasToken,
      revision: (expectedRevision ?? 0) + 1,
    );
  }

  @override
  Future<void> revokeDevicePushToken(String deviceId) async {
    revoked = true;
    _push = _push.copyWith(
      hasToken: false,
      revision: _push.revision + 1,
      revokedAt: DateTime.utc(2026, 11, 28, 13),
    );
  }

  @override
  Future<void> testDevicePush(String deviceId) => Future<void>.value();
}

Future<void> _pumpSection(WidgetTester tester, _FakeDevicePush api) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: DevicePushSettingsSection(deviceApi: api, devicesApi: api),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows the device policy and saves a new one', (tester) async {
    final api = _FakeDevicePush();
    await _pumpSection(tester, api);

    expect(find.text('Телефон'), findsOneWidget);
    expect(find.text('All events'), findsWidgets);
    expect(find.text('Quiet hours 23:00–07:00'), findsOneWidget);
    expect(find.text('Revoke token'), findsOneWidget);
    // Токен уже есть: предлагаем замену, а не первичную регистрацию.
    expect(find.text('Replace token'), findsOneWidget);
    expect(find.text('Enter token'), findsNothing);

    await tester.tap(find.byType(AppSelect<DevicePushPolicy>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Decisions only').last);
    await tester.pumpAndSettle();

    expect(api.savedPolicy, DevicePushPolicy.decisions);
    expect(api.savedQuietHours?.startMinutes, 23 * 60);
    expect(api.savedRevision, 3);
  });

  testWidgets('quiet hours send the stored zone of this device', (
    tester,
  ) async {
    final api = _FakeDevicePush();
    await _pumpSection(tester, api);

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    // Экран принадлежит самому устройству, поэтому зона берётся локальная.
    expect(
      api.savedQuietHours?.utcOffsetMinutes,
      DateTime.now().timeZoneOffset.inMinutes,
    );
  });

  testWidgets('quiet hours keep the zone of another device', (tester) async {
    final api = _FakeDevicePush(
      current: false,
      push: const DevicePushRegistration(
        deviceId: 'phone',
        hasToken: true,
        revision: 1,
        quietHours: DeviceQuietHours(
          enabled: true,
          startMinutes: 23 * 60,
          endMinutes: 7 * 60,
          utcOffsetMinutes: 180,
        ),
      ),
    );
    await _pumpSection(tester, api);

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    // Чужую зону не подменяем зоной экрана: иначе окно телефона сдвинулось бы.
    expect(api.savedQuietHours?.utcOffsetMinutes, 180);
  });

  testWidgets('shows the load error instead of the empty state', (
    tester,
  ) async {
    final api = _FakeDevicePush()..loadFails = true;
    await _pumpSection(tester, api);

    // Сетевой сбой не должен выглядеть как «к агенту ещё никто не подключался».
    expect(find.text('No devices have connected yet.'), findsOneWidget);
    expect(find.textContaining('agent is unreachable'), findsOneWidget);
  });

  testWidgets('registers a token and keeps test disabled without one', (
    tester,
  ) async {
    final api = _FakeDevicePush(
      push: const DevicePushRegistration(deviceId: 'phone'),
    );
    await _pumpSection(tester, api);

    expect(find.text('No push token'), findsOneWidget);
    expect(find.text('Enter token'), findsOneWidget);
    expect(find.text('Revoke token'), findsNothing);
    final testButton = tester.widget<OutlinedButton>(
      find.widgetWithText(OutlinedButton, 'Test this device'),
    );
    // Без токена тест гарантированно вернул бы 409.
    expect(testButton.onPressed, isNull);

    await tester.tap(find.text('Enter token'));
    await tester.pumpAndSettle();
    expect(find.text('Push token for Телефон'), findsOneWidget);

    // Пустой токен не закрывает диалог и показывает ошибку.
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Token must not be empty'), findsOneWidget);

    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      ' fcm-token ',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(api.registeredToken, 'fcm-token');
    expect(api.registeredOffset, DateTime.now().timeZoneOffset.inMinutes);
    expect(find.text('Push token saved'), findsOneWidget);
    expect(
      tester
          .widget<OutlinedButton>(
            find.widgetWithText(OutlinedButton, 'Test this device'),
          )
          .onPressed,
      isNotNull,
    );
  });
}
