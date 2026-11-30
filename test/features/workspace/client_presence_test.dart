import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/workspace/presentation/widgets/client_presence.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

final _now = DateTime.utc(2026, 11, 24, 12);

ClientSessionView _session(
  String id, {
  String? activeChatId,
  bool current = false,
  bool focused = false,
  bool? active,
  bool attention = true,
  bool control = false,
  bool activeChatAtEnd = true,
  String platform = 'linux',
  String clientId = '',
  String deviceName = '',
  String? deviceId,
  DeviceCapabilities? capabilities,
  ClientSessionMode mode = ClientSessionMode.interactive,
}) => ClientSessionView(
  id: id,
  deviceId: deviceId ?? id,
  clientId: clientId,
  clientApp: 'ProbablyWorks',
  clientVersion: '2.0.0',
  clientBuild: '1',
  clientPlatform: platform,
  deviceName: deviceName,
  activeChatId: activeChatId,
  createdAt: _now,
  lastSeenAt: _now,
  expiresAt: _now.add(const Duration(minutes: 1)),
  focused: focused,
  // По умолчанию активность совпадает с фокусом: старые тесты описывают
  // присутствие до появления idle-детекта.
  active: active ?? focused,
  attention: attention,
  control: control,
  activeChatAtEnd: activeChatAtEnd,
  online: true,
  current: current,
  capabilities: capabilities,
  mode: mode,
);

void main() {
  testWidgets('presence button opens the list with chats and focus', (
    tester,
  ) async {
    final sessions = [
      _session('s1', current: true),
      _session('s2', activeChatId: 'c1', focused: true, platform: 'android'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            chatTitles: const {'c1': 'Alpha'},
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    expect(find.text('Connected screens'), findsOneWidget);
    expect(find.text('ProbablyWorks · 2.0.0 · linux'), findsOneWidget);
    expect(find.text('ProbablyWorks · 2.0.0 · android'), findsOneWidget);
    expect(find.text('#s1'), findsOneWidget);
    expect(find.text('#s2'), findsOneWidget);
    expect(find.textContaining('Viewing: Alpha'), findsOneWidget);
    expect(find.textContaining('This screen'), findsOneWidget);
    expect(find.byIcon(Icons.smartphone_outlined), findsOneWidget);
  });

  testWidgets('marks a monitor session in the list', (tester) async {
    final sessions = [
      _session('s1', current: true),
      _session('s2', platform: 'android', mode: ClientSessionMode.monitor),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ClientPresenceIconButton(sessions: sessions)),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    expect(find.textContaining('Monitor'), findsOneWidget);
    expect(find.byIcon(Icons.monitor_outlined), findsOneWidget);
  });

  test('a monitor-only device is not an interactive screen', () {
    final group = groupClientSessions([
      _session('s1', clientId: 'install-1', mode: ClientSessionMode.monitor),
    ]).single;

    expect(group.hasInteractive, isFalse);
    expect(group.hasActive, isFalse);
  });

  testWidgets('hides device actions without a device registry', (tester) async {
    final sessions = [
      _session('s1', current: true, clientId: 'install-1'),
      _session('s2', clientId: 'install-1'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ClientPresenceIconButton(sessions: sessions)),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    // Старый сервер не умеет реестр: меню с действиями устройства не должно
    // появляться, иначе «Переименовать» заведомо завершится ошибкой.
    expect(find.byIcon(Icons.more_horiz), findsNothing);
  });

  test('groups tabs by stable client id', () {
    final groups = groupClientSessions([
      _session('s1', clientId: 'install-1', deviceId: 'fp-a'),
      _session('s2', clientId: 'install-1', deviceId: 'fp-b'),
      _session('s3', clientId: 'install-2', deviceId: 'fp-c'),
      _session('s4', deviceId: 'legacy-device'),
    ]);

    expect(groups, hasLength(3));
    final first = groups.firstWhere((group) => group.key == 'install-1');
    expect(first.sessions.map((session) => session.id), ['s1', 's2']);
    expect(
      groups.firstWhere((group) => group.key == 'install-2').sessions,
      hasLength(1),
    );
    expect(
      groups.firstWhere((group) => group.key == 'legacy-device').sessions,
      hasLength(1),
    );
  });

  testWidgets('expands tabs of one device', (tester) async {
    final sessions = [
      _session('s1', current: true, clientId: 'install-1'),
      _session('s2', focused: true, clientId: 'install-1'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ClientPresenceIconButton(sessions: sessions)),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    expect(find.text('ProbablyWorks · 2.0.0 · linux'), findsOneWidget);
    expect(find.text('2 screens'), findsOneWidget);
    expect(find.text('#s1'), findsOneWidget);
    expect(find.text('#s2'), findsOneWidget);

    await tester.tap(find.text('ProbablyWorks · 2.0.0 · linux'));
    await tester.pumpAndSettle();
    expect(find.text('#s1'), findsNothing);
    expect(find.text('#s2'), findsNothing);

    await tester.tap(find.text('ProbablyWorks · 2.0.0 · linux'));
    await tester.pumpAndSettle();
    // Активная сессия показывает «Активно сейчас»; «В фокусе» остаётся для
    // случая, когда фокус есть, а недавнего взаимодействия уже нет.
    expect(find.textContaining('Active now'), findsWidgets);
  });

  testWidgets('a device stays open when a second screen appears', (
    tester,
  ) async {
    final changes = StreamController<List<ClientSessionView>>.broadcast();
    addTearDown(changes.close);
    final current = _session('s1', current: true);
    final remote = _session('s2', clientId: 'install-remote');
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [current, remote],
            changes: changes.stream,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    expect(find.text('1 screen'), findsNWidgets(2));

    changes.add([current, remote, _session('s3', clientId: 'install-remote')]);
    await tester.pumpAndSettle();

    expect(find.text('2 screens'), findsOneWidget);
    expect(find.text('#s2'), findsOneWidget);
    expect(find.text('#s3'), findsOneWidget);
  });

  testWidgets('open dialog follows presence changes', (tester) async {
    final changes = StreamController<List<ClientSessionView>>.broadcast();
    addTearDown(changes.close);
    final current = _session('s1', current: true);
    final viewer = _session('s2', activeChatId: 'c1', focused: true);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [current],
            changes: changes.stream,
            chatTitles: const {'c1': 'Alpha'},
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    expect(find.text('#s2'), findsNothing);

    changes.add([current, viewer]);
    await tester.pumpAndSettle();
    expect(find.text('#s2'), findsOneWidget);
    expect(find.textContaining('Viewing: Alpha'), findsOneWidget);

    changes.add([current]);
    await tester.pumpAndSettle();
    expect(find.text('#s1'), findsOneWidget);
    expect(find.textContaining('Viewing: Alpha'), findsNothing);
  });

  test('a chat is visible only in a focused session', () {
    final sessions = [
      _session('background', activeChatId: 'c1'),
      _session('phone', activeChatId: 'c1', focused: true),
    ];

    expect(isChatVisibleInPresence(sessions, 'c1'), isTrue);
    expect(isChatVisibleInPresence(sessions, 'c2'), isFalse);
    expect(
      isChatVisibleInPresence([
        _session('background', activeChatId: 'c1'),
      ], 'c1'),
      isFalse,
    );
  });

  test('an idle focused chat is not treated as visible', () {
    // Приложение в фокусе, но пользователь давно не взаимодействовал:
    // сервер уже не считает устройство активным, и уведомление уместно.
    final sessions = [
      _session('forgotten', activeChatId: 'c1', focused: true, active: false),
    ];

    expect(isChatVisibleInPresence(sessions, 'c1'), isFalse);
  });

  test('a chat scrolled away from the end is not treated as visible', () {
    final sessions = [
      _session(
        'reader',
        activeChatId: 'c1',
        focused: true,
        activeChatAtEnd: false,
      ),
    ];

    expect(isChatVisibleInPresence(sessions, 'c1'), isFalse);
  });

  test('only the attention device shows notifications', () {
    final sessions = [
      _session('desktop', current: true, active: true, attention: false),
      _session('phone', attention: true),
    ];

    expect(isNotificationTargetInPresence(sessions), isFalse);
    expect(
      isNotificationTargetInPresence([
        _session('desktop', current: true, active: true),
        _session('phone', attention: false),
      ]),
      isTrue,
    );
    // Старый сервер без адресации: поведение прежнее, показывают все.
    expect(
      isNotificationTargetInPresence([
        _session('desktop', current: true),
        _session('phone'),
      ]),
      isTrue,
    );
  });

  test('presence can ignore the current screen', () {
    final sessions = [
      _session('current', activeChatId: 'c1', focused: true, current: true),
      _session('phone', activeChatId: 'c1', focused: true),
    ];

    expect(
      isChatVisibleInPresence(sessions, 'c1', includeCurrent: false),
      isTrue,
    );
    expect(
      isChatVisibleInPresence([sessions.first], 'c1', includeCurrent: false),
      isFalse,
    );
  });

  testWidgets('presence button is disabled without sessions', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const Scaffold(body: ClientPresenceIconButton(sessions: [])),
      ),
    );

    final button = tester.widget<IconButton>(find.byType(IconButton));
    expect(button.onPressed, isNull);
  });

  testWidgets('disconnects another screen after confirmation', (tester) async {
    final closed = <String>[];
    final sessions = [
      _session('s1', current: true),
      _session('s2', focused: true),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onCloseSession: (id) async {
              closed.add(id);
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    // У текущего экрана действия нет: закрывать себя через список соседей
    // нельзя, для этого есть штатное закрытие.
    expect(find.byIcon(Icons.link_off), findsOneWidget);

    await tester.tap(find.byIcon(Icons.link_off));
    await tester.pumpAndSettle();
    expect(find.textContaining('Disconnect ProbablyWorks'), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Disconnect screen'));
    await tester.pumpAndSettle();

    // Успех закрывает список, а snackbar показывается уже без модального
    // барьера.
    expect(closed, ['s2']);
    expect(find.text('Connected screens'), findsNothing);
    expect(find.text('Screen disconnected'), findsOneWidget);
  });

  testWidgets('shows the device name and an offline device with last seen', (
    tester,
  ) async {
    final sessions = [
      _session(
        's1',
        current: true,
        clientId: 'install-1',
        deviceName: 'Рабочий Mac',
      ),
    ];
    final known = [
      ClientDeviceView(
        id: 'install-2',
        name: 'Планшет в гостиной',
        platform: 'android',
        app: 'ProbablyWorks',
        version: '2.0.0',
        firstSeenAt: _now,
        lastSeenAt: _now,
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onLoadDevices: () async => known,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    expect(find.text('Рабочий Mac'), findsOneWidget);
    expect(find.text('Known devices'), findsOneWidget);
    expect(find.text('Планшет в гостиной'), findsOneWidget);
    expect(find.textContaining('Last active:'), findsOneWidget);
  });

  testWidgets('reloads the registry when a refresh was skipped', (
    tester,
  ) async {
    final changes = StreamController<List<ClientSessionView>>.broadcast();
    addTearDown(changes.close);
    final loads = <Completer<List<ClientDeviceView>>>[];
    final sessions = [_session('s1', current: true, clientId: 'install-1')];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            changes: changes.stream,
            onLoadDevices: () {
              final completer = Completer<List<ClientDeviceView>>();
              loads.add(completer);
              return completer.future;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    expect(loads, hasLength(1));

    // Присутствие изменилось, пока первый запрос ещё в полёте. Повторный
    // запрос нельзя терять: иначе переименование не появится до следующего
    // события.
    changes.add(sessions);
    await tester.pump();
    expect(loads, hasLength(1));

    loads.first.complete(const []);
    await tester.pumpAndSettle();
    expect(loads, hasLength(2));

    loads.last.complete(const []);
    await tester.pumpAndSettle();
  });

  testWidgets('renames a device from the group menu', (tester) async {
    final renamed = <(String, String)>[];
    final sessions = [
      _session(
        's1',
        current: true,
        clientId: 'install-1',
        deviceName: 'Старое имя',
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onRenameDevice: (id, name) async {
              renamed.add((id, name));
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(AppTextField), 'Новое имя');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(renamed, [('install-1', 'Новое имя')]);
  });

  testWidgets('rejects empty and overlong device names', (tester) async {
    final renamed = <(String, String)>[];
    final sessions = [
      _session(
        's1',
        current: true,
        clientId: 'install-1',
        deviceName: 'Старое имя',
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onRenameDevice: (id, name) async {
              renamed.add((id, name));
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Rename'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(AppTextField), '   ');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('The name cannot be empty'), findsOneWidget);

    await tester.enterText(find.byType(AppTextField), 'a' * 65);
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(find.text('No more than 64 characters'), findsOneWidget);
    expect(renamed, isEmpty);

    await tester.enterText(find.byType(AppTextField), '  Новое имя  ');
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();
    expect(renamed, [('install-1', 'Новое имя')]);
  });

  testWidgets('disconnects all other screens of a device', (tester) async {
    final disconnected = <String>[];
    final sessions = [
      _session('s1', current: true, clientId: 'install-1'),
      _session('s2', clientId: 'install-1'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onDisconnectDevice: (id) async {
              disconnected.add(id);
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Disconnect all screens'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(FilledButton, 'Disconnect all screens'),
    );
    await tester.pumpAndSettle();

    expect(disconnected, ['install-1']);
    expect(find.text('Connected screens'), findsNothing);
  });

  testWidgets('takes and releases control from the device menu', (
    tester,
  ) async {
    final taken = <String>[];
    final released = <String>[];
    final sessions = [
      _session('s1', current: true, clientId: 'install-1'),
      _session('s2', clientId: 'install-2'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onTakeControl: (key) async {
              taken.add(key);
              return true;
            },
            onReleaseControl: (key) async {
              released.add(key);
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();

    expect(taken, ['install-1']);
    expect(released, isEmpty);
  });

  testWidgets('shows the control chip and releases it', (tester) async {
    final released = <String>[];
    final sessions = [
      _session('s1', current: true, clientId: 'install-1', control: true),
      _session('s2', clientId: 'install-2'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onReleaseControl: (key) async {
              released.add(key);
              return true;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    expect(find.text('Control'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Release control'));
    await tester.pumpAndSettle();

    expect(released, ['install-1']);
  });

  testWidgets('stacks device chips inside a narrow dialog', (tester) async {
    // На телефоне имя устройства и чипы не помещаются в одну строку:
    // «Управление» и «Активно сейчас» переносятся под имя, а не
    // переполняют диалог.
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final sessions = [
      _session(
        's1',
        current: true,
        clientId: 'install-1',
        deviceName: 'Рабочий Mac',
        control: true,
        active: true,
      ),
      _session('s2', clientId: 'install-1'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(body: ClientPresenceIconButton(sessions: sessions)),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Control'), findsOneWidget);
    expect(find.text('Active now'), findsOneWidget);
  });

  testWidgets('keeps the list open and shows an error when control fails', (
    tester,
  ) async {
    final sessions = [
      _session('s1', current: true, clientId: 'install-1'),
      _session('s2', clientId: 'install-2'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onTakeControl: (key) async => false,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Take control'));
    await tester.pumpAndSettle();

    expect(find.text('Connected screens'), findsOneWidget);
    expect(find.text('Could not change control'), findsOneWidget);
  });

  testWidgets('keeps the list open and shows an error when disconnect fails', (
    tester,
  ) async {
    final sessions = [
      _session('s1', current: true),
      _session('s2', focused: true),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            onCloseSession: (id) async => false,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.link_off));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Disconnect screen'));
    await tester.pumpAndSettle();

    // Ошибка остаётся в диалоге: snackbar за модальным барьером мог бы
    // потеряться, а список должен позволить повторить попытку.
    expect(find.text('Connected screens'), findsOneWidget);
    expect(find.text('Could not disconnect the screen'), findsOneWidget);
  });

  testWidgets('offers a handoff only for capable foreign screens', (
    tester,
  ) async {
    final sessions = [
      _session('s1', current: true),
      _session(
        's2',
        clientId: 'phone-install',
        platform: 'android',
        capabilities: const DeviceCapabilities(handoff: true),
      ),
      // На этом экране уже открыт тот же чат: открывать его ещё раз незачем.
      _session(
        's3',
        clientId: 'tablet-install',
        platform: 'android',
        activeChatId: 'c1',
        capabilities: const DeviceCapabilities(handoff: true),
      ),
    ];
    final requests = <(String, ClientHandoffMode)>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: sessions,
            handoffChatId: 'c1',
            onHandoff: (sessionId, mode, {workspace = false}) async {
              requests.add((sessionId, mode));
              return null;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();

    // Только у экрана без этого чата есть действие; у s3 чат уже открыт.
    expect(find.byIcon(Icons.open_in_new), findsOneWidget);
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open here'));
    await tester.pumpAndSettle();

    expect(requests, [('s2', ClientHandoffMode.move)]);
    expect(find.textContaining('Waiting for confirmation'), findsOneWidget);
  });

  testWidgets('offers follow mode to a capable second screen', (tester) async {
    final requests = <(String, ClientHandoffMode)>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [
              _session('s1', current: true),
              _session(
                's2',
                clientId: 'tablet-install',
                platform: 'android',
                capabilities: const DeviceCapabilities(
                  handoff: true,
                  follow: true,
                ),
              ),
            ],
            handoffChatId: 'c1',
            onHandoff: (sessionId, mode, {workspace = false}) async {
              requests.add((sessionId, mode));
              return null;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Follow here'));
    await tester.pumpAndSettle();

    // Follow использует тот же mirror-запрос: сервер сам включает наблюдение
    // после подтверждения на целевом экране.
    expect(requests, [('s2', ClientHandoffMode.mirror)]);
  });

  testWidgets('offers a workspace handoff when the server supports it', (
    tester,
  ) async {
    final requests = <(String, bool)>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [
              _session('s1', current: true),
              _session(
                's2',
                clientId: 'phone-install',
                platform: 'android',
                capabilities: const DeviceCapabilities(
                  handoff: true,
                  workspace: true,
                ),
              ),
            ],
            handoffChatId: 'c1',
            workspaceHandoffSupported: true,
            onHandoff: (sessionId, mode, {workspace = false}) async {
              requests.add((sessionId, workspace));
              return null;
            },
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open workspace here'));
    await tester.pumpAndSettle();

    expect(requests, [('s2', true)]);
  });

  testWidgets('hides workspace handoff without server support', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [
              _session('s1', current: true),
              _session(
                's2',
                clientId: 'phone-install',
                platform: 'android',
                capabilities: const DeviceCapabilities(
                  handoff: true,
                  workspace: true,
                ),
              ),
            ],
            handoffChatId: 'c1',
            onHandoff: (sessionId, mode, {workspace = false}) async => null,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();

    expect(find.text('Open workspace here'), findsNothing);
  });

  testWidgets('the handoff notice clears when the target answers', (
    tester,
  ) async {
    final events = StreamController<ClientHandoffEvent>.broadcast();
    addTearDown(events.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: ClientPresenceIconButton(
            sessions: [
              _session('s1', current: true),
              _session(
                's2',
                clientId: 'phone-install',
                platform: 'android',
                capabilities: const DeviceCapabilities(handoff: true),
              ),
            ],
            handoffChatId: 'c1',
            handoffEvents: events.stream,
            onHandoff: (sessionId, mode, {workspace = false}) async => null,
          ),
        ),
      ),
    );

    await tester.tap(find.byType(ClientPresenceIconButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.open_in_new));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open here'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Waiting for confirmation on'), findsOneWidget);

    // Чужой чат ожидание не снимает: запрос отсюда один и он про 'c1'.
    events.add(
      const ClientHandoffDeclined(
        handoffId: 'h-other',
        chatId: 'c2',
        revision: 1,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Waiting for confirmation'),
      findsAtLeastNWidgets(1),
    );

    events.add(
      const ClientHandoffDeclined(handoffId: 'h1', chatId: 'c1', revision: 2),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('Waiting for confirmation'), findsNothing);
  });
}
