import 'dart:async';
import 'dart:typed_data';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_button.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:record/record.dart';

const _manifest = SpeechModelManifest(
  id: 'streaming',
  title: 'Streaming',
  family: SpeechModelFamily.onlineTransducer,
  modelType: 'zipformer2',
  languages: ['ru'],
  sourceRepo: 'owner/repo',
  revision: 'main',
  assets: [
    SpeechAsset(
      role: SpeechAssetRole.encoder,
      path: 'encoder.int8.onnx',
      sizeBytes: 100,
    ),
    SpeechAsset(
      role: SpeechAssetRole.decoder,
      path: 'decoder.onnx',
      sizeBytes: 100,
    ),
    SpeechAsset(
      role: SpeechAssetRole.joiner,
      path: 'joiner.int8.onnx',
      sizeBytes: 100,
    ),
    SpeechAsset(
      role: SpeechAssetRole.tokens,
      path: 'tokens.txt',
      sizeBytes: 100,
    ),
  ],
);

const _offlineManifest = SpeechModelManifest(
  id: 'offline',
  title: 'Offline',
  family: SpeechModelFamily.offlineWhisper,
  modelType: 'whisper',
  languages: ['ru'],
  sourceRepo: 'owner/repo',
  revision: 'main',
  assets: [
    SpeechAsset(
      role: SpeechAssetRole.encoder,
      path: 'tiny-encoder.onnx',
      sizeBytes: 100,
    ),
    SpeechAsset(
      role: SpeechAssetRole.decoder,
      path: 'tiny-decoder.onnx',
      sizeBytes: 100,
    ),
    SpeechAsset(
      role: SpeechAssetRole.tokens,
      path: 'tiny-tokens.txt',
      sizeBytes: 100,
    ),
  ],
);

const _streaming = SpeechModelInfo(
  manifest: _manifest,
  status: SpeechModelStatus.ready,
  filesComplete: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeRecorder recorder;
  late MicrophoneMonitor monitor;
  late _FakeSpeechApi speech;
  late DictationCubit cubit;

  setUp(() async {
    recorder = _FakeRecorder();
    monitor = MicrophoneMonitor(recorder);
    await monitor.start();
    speech = _FakeSpeechApi();
    cubit = DictationCubit(speech, recorder, monitor);
  });

  tearDown(() async {
    await cubit.close();
    await monitor.dispose();
    await recorder.dispose();
  });

  test('records, streams audio and inserts the final text', () async {
    await cubit.start();
    expect(cubit.state.phase, DictationPhase.recording);
    expect(recorder.started, isTrue);

    speech.lastStream!.emitPartial('привет');
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.partialText, 'привет');

    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('привет мир');
    await finishing;
    expect(cubit.state.phase, DictationPhase.idle);
    expect(cubit.state.completedText, 'привет мир');
    expect(cubit.takeCompletedText(), 'привет мир');
    expect(cubit.takeCompletedText(), isNull);
  });

  test('reports a missing streaming model', () async {
    speech.catalog = const SpeechCatalog(
      selectedId: 'offline',
      models: [
        SpeechModelInfo(
          manifest: _offlineManifest,
          status: SpeechModelStatus.ready,
          filesComplete: true,
        ),
      ],
    );
    await cubit.refreshCatalog();
    final phases = <DictationPhase>[];
    final phasesSub = cubit.stream.listen((state) => phases.add(state.phase));
    addTearDown(phasesSub.cancel);

    await cubit.start();

    // Без потоковой модели сразу показываем проблему, не включая экран
    // диктовки: иначе интерфейс мигает перед открытием выбора модели.
    expect(phases, isNot(contains(DictationPhase.connecting)));
    expect(cubit.state.problem, DictationProblem.streamingModelRequired);
    expect(recorder.started, isFalse);
  });

  test('reports a missing model without entering connecting', () async {
    speech.catalog = const SpeechCatalog();
    await cubit.refreshCatalog();
    final phases = <DictationPhase>[];
    final phasesSub = cubit.stream.listen((state) => phases.add(state.phase));
    addTearDown(phasesSub.cancel);

    await cubit.start();

    expect(phases, isNot(contains(DictationPhase.connecting)));
    expect(cubit.state.problem, DictationProblem.modelMissing);
    expect(recorder.started, isFalse);
  });

  test('reports denied microphone permission', () async {
    recorder.permission = false;
    await monitor.refresh();
    recorder.allowRequests = false;

    await cubit.start();

    expect(cubit.state.problem, DictationProblem.permissionDenied);
    expect(recorder.started, isFalse);
  });

  test('reports no input devices', () async {
    recorder.devices = const [];
    await monitor.refresh();

    await cubit.start();

    expect(cubit.state.problem, DictationProblem.microphoneMissing);
  });

  test('stops recording when the microphone disappears', () async {
    await cubit.start();
    expect(cubit.state.phase, DictationPhase.recording);

    recorder.devices = const [];
    await monitor.refresh();
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.problem, DictationProblem.microphoneLost);
    expect(cubit.state.phase, DictationPhase.idle);
    expect(recorder.cancelled, isTrue);
  });

  test('stops the recorder when the speech stream cannot open', () async {
    speech.openError = StateError('agent unavailable');

    await cubit.start();

    expect(cubit.state.phase, DictationPhase.idle);
    expect(cubit.state.problem, DictationProblem.failed);
    expect(recorder.started, isTrue);
    expect(recorder.cancelled, isTrue);
  });

  test('cancel during finishing discards the transcript', () async {
    await cubit.start();
    final finishing = cubit.finish();
    await cubit.cancel();

    speech.lastStream!.finishCompleter.complete('поздний текст');
    await finishing;

    expect(cubit.state.phase, DictationPhase.idle);
    expect(cubit.state.completedText, isNull);
  });

  test('second start during connecting does not open another stream', () async {
    final first = cubit.start();
    final second = cubit.start();
    await Future.wait([first, second]);

    expect(cubit.state.phase, DictationPhase.recording);
    expect(recorder.starts, 1);
    expect(speech.streamsOpened, 1);
  });

  test(
    'model and catalog failures do not interrupt a live microphone',
    () async {
      await cubit.start();
      speech.lastStream!.emitPartial('первые слова');
      await Future<void>.delayed(Duration.zero);
      speech
        ..actionError = const SpeechException(
          'validation_failed',
          'invalid weights',
        )
        ..catalogError = const SpeechException('network', 'agent offline');

      await cubit.validateModel('other');

      expect(cubit.state.catalogError, 'agent offline');
      expect(cubit.state.problem, isNull);
      expect(cubit.state.phase, DictationPhase.recording);
      expect(cubit.state.partialText, 'первые слова');
      expect(recorder.cancelled, isFalse);
      speech.catalogError = null;
      await cubit.refreshCatalog();
      expect(cubit.state.catalogError, isNull);
      expect(cubit.state.modelActionError, 'invalid weights');

      speech.lastStream!.finishCompleter.complete('весь текст');
      await cubit.finish();
      expect(cubit.takeCompletedText(), 'весь текст');
    },
  );

  test(
    'a background catalog failure cannot cancel a connecting stream',
    () async {
      final gate = speech.openGate = Completer<void>();
      final starting = cubit.start();
      await Future<void>.delayed(Duration.zero);
      expect(recorder.started, isTrue);
      speech
        ..actionError = const SpeechException('install_failed', 'write failed')
        ..catalogError = const SpeechException('network', 'read failed');
      expect(await cubit.installModel('other'), 'write failed');
      expect(cubit.state.phase, DictationPhase.connecting);
      gate.complete();
      await starting;
      expect(cubit.state.phase, DictationPhase.recording);
      expect(cubit.state.problem, isNull);
      expect(cubit.state.catalogError, 'read failed');
    },
  );

  test(
    'a failed initial catalog lookup reports the actual cause on start',
    () async {
      speech.catalogError = const SpeechException('network', 'agent offline');
      await cubit.start();
      expect(cubit.state.phase, DictationPhase.idle);
      expect(cubit.state.problem, DictationProblem.failed);
      expect(cubit.state.errorDetail, 'agent offline');
      expect(recorder.started, isFalse);
    },
  );

  test(
    'a rejected manifest does not discard a transcript being finalized',
    () async {
      await cubit.start();
      final finishing = cubit.finish();
      const failure = SpeechException('save_failed', 'disk full');
      speech.actionError = failure;
      await expectLater(
        cubit.saveModel(_offlineManifest),
        throwsA(same(failure)),
      );
      expect(cubit.state.modelActionError, 'disk full');
      expect(cubit.state.phase, DictationPhase.finishing);
      speech.lastStream!.finishCompleter.complete('готово');
      await finishing;
      expect(cubit.takeCompletedText(), 'готово');
    },
  );

  testWidgets('a validated model starts only on an explicit press', (
    tester,
  ) async {
    speech.catalog = SpeechCatalog(
      models: [_streaming.copyWith(status: .downloaded)],
    );
    await cubit.load();
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: appLocalizationsDelegates,
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  unawaited(showDictationModelDialog(context, cubit)),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // Полоса прокрутки обрезается по скруглению диалога, как в редакторе HF.
    expect(
      tester.widget<Dialog>(find.byType(Dialog)).clipBehavior,
      Clip.antiAlias,
    );
    expect(find.text('Start dictation'), findsNothing);
    speech.catalog = const SpeechCatalog(models: [_streaming]);
    await cubit.refreshCatalog();
    await tester.pumpAndSettle();
    expect(recorder.started, isFalse);
    await tester.tap(find.text('Start dictation'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
    expect(cubit.state.recording, isTrue);
    unawaited(cubit.cancel());
    await tester.pumpAndSettle();
  });

  testWidgets(
    'the microphone button reports a start failure, not a background read failure',
    (tester) async {
      final controller = TextEditingController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: DictationScope(
              cubit: cubit,
              child: DictationButton(controller: controller),
            ),
          ),
        ),
      );
      speech.catalogError = const SpeechException('network', 'agent offline');
      await cubit.refreshCatalog();
      await tester.pump();
      expect(find.byType(SnackBar), findsNothing);
      await tester.tap(find.byTooltip('Dictate'));
      await tester.pumpAndSettle();
      expect(find.text('Dictation failed: agent offline'), findsOneWidget);
      expect(find.byType(Dialog), findsNothing);
      speech.catalogError = null;
      await cubit.refreshCatalog();
    },
  );

  testWidgets(
    'validation is polled through a failed first refresh until ready',
    (tester) async {
      speech.catalogError = const SpeechException('network', 'agent offline');
      await cubit.validateModel('streaming');
      expect(cubit.state.catalogError, 'agent offline');
      speech
        ..catalogError = null
        ..catalog = SpeechCatalog(
          models: [_streaming.copyWith(status: .validating)],
        );
      await tester.pump(const Duration(seconds: 2));
      expect(cubit.state.catalog?.models.single.validating, isTrue);
      expect(cubit.state.catalogError, isNull);

      final gate = speech.catalogGate = Completer<SpeechCatalog>();
      await tester.pump(const Duration(seconds: 1));
      final reads = speech.catalogReads;
      await tester.pump(const Duration(seconds: 3));
      expect(speech.catalogReads, reads);
      gate.complete(const SpeechCatalog(models: [_streaming]));
      await tester.pump();
      expect(cubit.state.hasStreamingModel, isTrue);
      await tester.pump(const Duration(seconds: 3));
      expect(speech.catalogReads, reads);
    },
  );

  test(
    'a snapshot taken before a successful mutation is never published',
    () async {
      final seen = <DictationState>[];
      final subscription = cubit.stream.listen(seen.add);
      addTearDown(subscription.cancel);
      final gate = speech.catalogGate = Completer<SpeechCatalog>();
      final reading = cubit.refreshCatalog();
      await Future<void>.delayed(Duration.zero);
      final validating = cubit.validateModel('streaming');
      await Future<void>.delayed(Duration.zero);
      speech
        ..catalogGate = null
        ..catalog = SpeechCatalog(
          models: [_streaming.copyWith(status: .validating)],
        );
      gate.complete(const SpeechCatalog());
      await Future.wait([reading, validating]);
      await Future<void>.delayed(Duration.zero);
      expect(speech.catalogReads, 2);
      expect(cubit.state.catalog?.models.single.validating, isTrue);
      expect(
        seen.any((state) => state.catalog?.models.isEmpty ?? false),
        isFalse,
      );
    },
  );
}

class _FakeSpeechApi implements SpeechApi {
  SpeechCatalog catalog = const SpeechCatalog(
    selectedId: 'streaming',
    models: [_streaming],
  );
  _FakeStream? lastStream;
  Object? openError;
  Object? actionError;
  Object? catalogError;
  Completer<void>? openGate;
  Completer<SpeechCatalog>? catalogGate;
  var catalogReads = 0;
  var streamsOpened = 0;

  @override
  Future<SpeechCatalog> speechCatalog() async {
    catalogReads++;
    if (catalogError case final error?) throw error;
    if (catalogGate case final gate?) return await gate.future;
    return catalog;
  }

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) async =>
      SpeechRepository(repoId: repo, revision: 'main', files: const []);

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) async {
    if (actionError case final error?) throw error;
  }

  @override
  Future<void> validateSpeechModel(String id) async {
    if (actionError case final error?) throw error;
  }

  @override
  Future<void> installSpeechModel(String id) async {
    if (actionError case final error?) throw error;
  }

  @override
  Future<void> cancelSpeechModelInstall(String id) => Future<void>.value();

  @override
  Future<void> removeSpeechModel(String id) => Future<void>.value();

  @override
  Future<void> selectSpeechModel(String id) => Future<void>.value();

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async => 'text';

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) async {
    if (openError case final error?) throw error;
    await openGate?.future;
    streamsOpened++;
    final stream = _FakeStream();
    lastStream = stream;
    return stream;
  }
}

class _FakeStream implements SpeechStreamHandle {
  final _events = StreamController<SpeechStreamEvent>.broadcast();
  final finishCompleter = Completer<String>();
  var cancelled = false;

  @override
  Stream<SpeechStreamEvent> get events => _events.stream;

  void emitPartial(String text) => _events.add(SpeechStreamEvent.partial(text));

  @override
  // ignore: no-empty-block, фейковый поток не декодирует звук
  void addPcm16(Uint8List bytes) {}

  @override
  Future<String> finish() async {
    final text = await finishCompleter.future;
    if (!_events.isClosed) await _events.close();
    return text;
  }

  @override
  Future<void> cancel() async {
    cancelled = true;
    if (!_events.isClosed) await _events.close();
  }
}

class _FakeRecorder implements MicrophoneRecorder {
  bool permission = true;
  bool allowRequests = true;
  List<MicrophoneDevice> devices = const [
    MicrophoneDevice(id: 'mic', label: 'Test microphone'),
  ];
  bool started = false;
  bool cancelled = false;
  var starts = 0;
  final _chunks = StreamController<Uint8List>.broadcast();
  final _stops = StreamController<RecordStop>.broadcast();

  @override
  Future<bool> hasPermission({bool request = true}) async {
    if (request) permission = allowRequests;
    return permission;
  }

  @override
  Future<List<MicrophoneDevice>> inputDevices() async => devices;

  @override
  Future<PcmAudioStream> startStream() async {
    started = true;
    starts++;
    return PcmAudioStream(
      chunks: _chunks.stream,
      stops: _stops.stream,
      sampleRate: 16000,
      stop: () => Future<void>.value(),
      cancel: () async {
        cancelled = true;
      },
    );
  }

  @override
  Future<void> dispose() async {
    await _chunks.close();
    await _stops.close();
  }
}
