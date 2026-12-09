import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/hosts/presentation/widgets/host_directory_picker.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';
import 'package:pw_agent/core/domain/host.dart';

final _host = Host(
  id: 'sandbox',
  name: 'sandbox',
  kind: HostKind.virtual,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

final _directory = HostDirectory(
  path: '/home/agent/projects',
  parent: '/home/agent',
  entries: const [
    HostDirEntry(
      name: '.git',
      path: '/home/agent/projects/.git',
      isDirectory: true,
      isLink: false,
      isHidden: true,
      isReadable: true,
    ),
    HostDirEntry(
      name: 'secret',
      path: '/home/agent/projects/secret',
      isDirectory: true,
      isLink: false,
      isHidden: false,
      isReadable: false,
    ),
    HostDirEntry(
      name: 'src',
      path: '/home/agent/projects/src',
      isDirectory: true,
      isLink: false,
      isHidden: false,
      isReadable: true,
    ),
    HostDirEntry(
      name: 'readme.md',
      path: '/home/agent/projects/readme.md',
      isDirectory: false,
      isLink: false,
      isHidden: false,
      isReadable: true,
    ),
  ],
);

final class _FakeHostsApi implements HostsApi {
  _FakeHostsApi([HostDirectory? directory])
    : directory = directory ?? _directory;

  final HostDirectory directory;

  @override
  Future<HostDirectory> browseDirectory(String hostId, {String? path}) async =>
      directory;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in the picker test');
}

/// Отдаёт один каталог, а остальные пути считает отсутствующими: так проверяется
/// подтверждение введённого пути, который Host ещё не может прочитать.
final class _MissingLeafHostsApi implements HostsApi {
  final requests = <String?>[];

  @override
  Future<HostDirectory> browseDirectory(String hostId, {String? path}) async {
    requests.add(path);
    if (path == null || path == _directory.path) return _directory;
    throw const AgentApiException(404, 'path_not_found', 'not found');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in the picker test');
}

/// Открывает диалог из кнопки и возвращает результат после его закрытия.
Future<HostDirectorySelection? Function()> _openPicker(
  WidgetTester tester, {
  required HostsApi hostsApi,
  Host? host,
  String? initialPath,
}) async {
  HostDirectorySelection? picked;
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            onPressed: () async {
              final selection = await showHostDirectoryPicker(
                context,
                host: host ?? _host,
                hostsApi: hostsApi,
                initialPath: initialPath,
              );
              picked = selection;
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return () => picked;
}

void main() {
  testWidgets('скрывает скрытые записи и помечает недоступную папку', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: HostDirectoryPickerDialog(
            host: _host,
            hostsApi: _FakeHostsApi(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final l10n = AppLocalizations.of(
      tester.element(find.byType(HostDirectoryPickerDialog)),
    );
    expect(find.text('.git'), findsNothing);
    expect(find.text('src'), findsOneWidget);
    expect(find.text('readme.md'), findsOneWidget);
    expect(find.text('secret'), findsOneWidget);
    expect(find.text(l10n.hostDirectoryNoAccess), findsOneWidget);

    await tester.tap(find.byTooltip(l10n.hostDirectoryShowHidden));
    await tester.pumpAndSettle();

    expect(find.text('.git'), findsOneWidget);
  });

  testWidgets('подтверждает введённый путь, даже если хост его не прочитал', (
    tester,
  ) async {
    final api = _MissingLeafHostsApi();
    final picked = await _openPicker(
      tester,
      hostsApi: api,
      initialPath: _directory.path,
    );
    final context = tester.element(find.byType(HostDirectoryPickerDialog));
    final l10n = AppLocalizations.of(context);
    const typed = '/home/agent/new-project';

    await tester.enterText(find.byType(TextField), typed);
    await tester.tap(find.byTooltip(l10n.hostDirectoryGo));
    await tester.pumpAndSettle();

    expect(find.text(l10n.hostDirectoryNotFound), findsOneWidget);

    // «Обновить» повторяет видимый путь, а не откатывается к прошлому каталогу.
    await tester.tap(find.byTooltip(l10n.hostDirectoryRefresh));
    await tester.pumpAndSettle();
    expect(api.requests.last, typed);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller?.text,
      typed,
    );

    await tester.tap(find.text(l10n.hostDirectorySelect));
    await tester.pumpAndSettle();

    expect(picked()?.path, typed);
  });

  testWidgets(
    'после ошибки подтверждение возвращает видимый путь, а не старый',
    (tester) async {
      final api = _MissingLeafHostsApi();
      final picked = await _openPicker(
        tester,
        hostsApi: api,
        initialPath: _directory.path,
      );
      final context = tester.element(find.byType(HostDirectoryPickerDialog));
      final l10n = AppLocalizations.of(context);

      await tester.enterText(find.byType(TextField), '/home/agent/typo');
      await tester.tap(find.byTooltip(l10n.hostDirectoryGo));
      await tester.pumpAndSettle();

      // Старый каталог остаётся списком для навигации, но подтверждается поле.
      expect(find.text('src'), findsOneWidget);
      await tester.tap(find.text(l10n.hostDirectorySelect));
      await tester.pumpAndSettle();

      expect(picked()?.path, '/home/agent/typo');
      expect(picked()?.path, isNot(_directory.path));
    },
  );

  testWidgets('общая папка Windows показывается одним корнем', (tester) async {
    final windowsHost = Host(
      id: 'win',
      name: 'Windows',
      kind: HostKind.ssh,
      os: HostOs.windows,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    final unc = HostDirectory(
      path: '//server/share/team',
      parent: '//server/share',
      entries: const [],
    );
    await _openPicker(tester, hostsApi: _FakeHostsApi(unc), host: windowsHost);

    // Имя ресурса — часть корня: крошек «server» и «share» быть не должно.
    expect(find.text('//server/share'), findsOneWidget);
    expect(find.text('team'), findsOneWidget);
    expect(find.text('server'), findsNothing);
    expect(find.text('share'), findsNothing);
  });
}
