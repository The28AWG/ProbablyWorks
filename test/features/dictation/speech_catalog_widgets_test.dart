import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_dialog.dart';
import 'package:probably_works/features/dictation/presentation/widgets/speech_settings_section.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';

const _legacy = SpeechModelInfo(
  manifest: SpeechModelManifest(
    id: 'remote-only',
    title: 'Remote preset',
    family: SpeechModelFamily.onlineTransducer,
    modelType: '',
    revision: '',
    assets: [],
    languages: ['en'],
    sourceRepo: '',
  ),
  legacySizeBytes: 2048,
  status: SpeechModelStatus.missing,
);

/// Моделирует изменения каталога после обычных действий по id. Вызов
/// неподдерживаемого маршрута провалит проверку списка действий.
final class _Speech extends Fake implements SpeechApi {
  _Speech(this.catalog);

  SpeechCatalog catalog;
  final actions = <String>[];
  String? installError;

  @override
  Future<SpeechCatalog> speechCatalog() async => catalog;

  @override
  Future<void> installSpeechModel(String id) async {
    if (installError case final error?) {
      throw SpeechException('install_failed', error);
    }
    actions.add('install $id');
    catalog = catalog.withModel(
      catalog.model(id)!.copyWith(status: .downloading, receivedBytes: 512),
    );
  }

  @override
  Future<void> cancelSpeechModelInstall(String id) async {
    actions.add('cancel $id');
    catalog = catalog.withModel(catalog.model(id)!.copyWith(status: .missing));
  }

  @override
  Future<void> selectSpeechModel(String id) async {
    actions.add('select $id');
    catalog = catalog.copyWith(selectedId: id);
  }

  @override
  Future<void> removeSpeechModel(String id) async {
    actions.add('remove $id');
    catalog = catalog.withModel(catalog.model(id)!.copyWith(status: .missing));
  }
}

/// Открывает тот же каталог в настройках или в первом диалоге композера.
Future<_Speech> _showCatalog(
  WidgetTester tester,
  SpeechCatalog catalog, {
  bool dialog = false,
}) async {
  final speech = _Speech(catalog);
  final recorder = PlatformMicrophoneRecorder();
  final monitor = MicrophoneMonitor(recorder);
  final cubit = DictationCubit(speech, recorder, monitor);
  addTearDown(() async {
    await cubit.close();
    await monitor.dispose();
    await recorder.dispose();
  });
  await cubit.refreshCatalog();
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: dialog
            ? Builder(
                builder: (context) => TextButton(
                  onPressed: () =>
                      unawaited(showDictationModelDialog(context, cubit)),
                  child: const Text('Open'),
                ),
              )
            : DictationScope(
                cubit: cubit,
                child: const SingleChildScrollView(
                  child: SpeechSettingsSection(),
                ),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  if (dialog) {
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }
  return speech;
}

/// Открывает раздел настроек диктовки с заданным микрофоном и настройками.
Future<void> _showMicrophoneSettings(
  WidgetTester tester,
  MicrophoneRecorder recorder,
  ClientSettings settings,
) async {
  final speech = _Speech(const SpeechCatalog(models: []));
  final monitor = MicrophoneMonitor(recorder);
  final cubit = DictationCubit(speech, recorder, monitor, settings: settings);
  addTearDown(() async {
    await cubit.close();
    await monitor.dispose();
  });
  await cubit.load();
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: DictationScope(
          cubit: cubit,
          child: const SingleChildScrollView(child: SpeechSettingsSection()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final dialog in [false, true]) {
    final surface = dialog ? 'composer' : 'settings';
    testWidgets(
      '$surface shows catalog command failures at the model controls',
      (tester) async {
        final speech = await _showCatalog(
          tester,
          const SpeechCatalog(supportsModelManifests: false, models: [_legacy]),
          dialog: dialog,
        );
        speech.installError = 'disk unavailable';
        await tester.tap(find.text('Download'));
        await tester.pumpAndSettle();
        expect(find.textContaining('disk unavailable'), findsOneWidget);
        expect(find.text('Download'), findsOneWidget);
      },
    );

    testWidgets('$surface installs and cancels manifestless presets by id', (
      tester,
    ) async {
      final speech = await _showCatalog(
        tester,
        const SpeechCatalog(supportsModelManifests: false, models: [_legacy]),
        dialog: dialog,
      );
      expect(find.text('Add from Hugging Face'), findsNothing);
      expect(find.byTooltip('Edit model'), findsNothing);
      expect(find.text('Validate'), findsNothing);
      expect(find.text('2.0 KB'), findsOneWidget);

      await tester.tap(find.text('Download'));
      await tester.pumpAndSettle();
      expect(find.text('25%'), findsOneWidget);
      await tester.tap(find.text('Stop'));
      await tester.pumpAndSettle();
      expect(speech.actions, ['install remote-only', 'cancel remote-only']);
      expect(find.text('Download'), findsOneWidget);
    });

    testWidgets('$surface retains manifest controls on current hosts', (
      tester,
    ) async {
      final preset = speechModelCatalog.first;
      await _showCatalog(
        tester,
        SpeechCatalog(
          models: [
            SpeechModelInfo(
              manifest: preset,
              status: .downloaded,
              filesComplete: true,
            ),
          ],
        ),
        dialog: dialog,
      );
      expect(find.text('Add from Hugging Face'), findsOneWidget);
      expect(find.byTooltip('Edit model'), findsOneWidget);
      expect(find.text('Validate'), findsOneWidget);
    });

    for (final supports in [false, true]) {
      testWidgets(
        '$surface empty catalog respects manifest support=$supports',
        (tester) async {
          await _showCatalog(
            tester,
            SpeechCatalog(supportsModelManifests: supports),
            dialog: dialog,
          );
          expect(
            find.text('Add from Hugging Face'),
            supports ? findsOneWidget : findsNothing,
          );
        },
      );
    }
  }

  testWidgets('composer model dialog fits a short screen with the keyboard', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 480);
    tester.view.devicePixelRatio = 1;
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    addTearDown(tester.view.reset);
    await _showCatalog(
      tester,
      const SpeechCatalog(supportsModelManifests: false, models: [_legacy]),
      dialog: true,
    );
    expect(find.byType(Dialog), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings selects and deletes a ready legacy preset', (
    tester,
  ) async {
    final speech = await _showCatalog(
      tester,
      SpeechCatalog(
        supportsModelManifests: false,
        models: [_legacy.copyWith(status: .ready, filesComplete: true)],
      ),
    );
    await tester.tap(find.text('Use'));
    await tester.pumpAndSettle();
    expect(find.text('Use'), findsNothing);
    await tester.tap(find.byTooltip('Delete model'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(speech.actions, ['select remote-only', 'remove remote-only']);
    expect(find.text('Download'), findsOneWidget);
  });

  testWidgets('settings remember the preferred microphone', (tester) async {
    final settings = MemoryClientSettings();
    await _showMicrophoneSettings(tester, _Microphone(), settings);

    expect(find.text('System default'), findsOneWidget);
    await tester.tap(find.text('System default'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('USB microphone'));
    await tester.pumpAndSettle();

    expect(find.text('USB microphone'), findsOneWidget);
    expect(
      settings.values[ClientSettingsKeys.dictationMicrophone],
      contains('"id":"usb"'),
    );

    await tester.tap(find.text('USB microphone'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('System default'));
    await tester.pumpAndSettle();

    expect(find.text('USB microphone'), findsNothing);
    expect(
      settings.values.containsKey(ClientSettingsKeys.dictationMicrophone),
      isFalse,
    );
  });

  testWidgets('settings keep a disconnected preferred microphone', (
    tester,
  ) async {
    final settings = MemoryClientSettings({
      ClientSettingsKeys.dictationMicrophone:
          '{"id":"usb","label":"USB microphone"}',
    });
    await _showMicrophoneSettings(
      tester,
      _Microphone(const [
        MicrophoneDevice(id: 'builtin', label: 'Built-in microphone'),
      ]),
      settings,
    );

    expect(find.text('USB microphone (not connected)'), findsOneWidget);
    expect(find.textContaining('The selected microphone'), findsOneWidget);
  });
}

/// Микрофон с двумя устройствами: настройка должна показать оба варианта.
final class _Microphone extends Fake implements MicrophoneRecorder {
  _Microphone([
    this.devices = const [
      MicrophoneDevice(id: 'usb', label: 'USB microphone'),
      MicrophoneDevice(id: 'builtin', label: 'Built-in microphone'),
    ],
  ]);

  final List<MicrophoneDevice> devices;

  @override
  Future<bool> hasPermission({bool request = true}) async => true;

  @override
  Future<List<MicrophoneDevice>> inputDevices() async => devices;

  @override
  Future<void> dispose() => Future<void>.value();
}
