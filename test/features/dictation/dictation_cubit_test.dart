import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:record/record.dart';

const _streaming = SpeechModelInfo(
  id: 'streaming',
  title: 'Streaming',
  kind: SpeechModelKind.streaming,
  languages: ['ru'],
  sizeBytes: 100,
  installed: true,
);

const _streamingPending = SpeechModelInfo(
  id: 'streaming',
  title: 'Streaming',
  kind: SpeechModelKind.streaming,
  languages: ['ru'],
  sizeBytes: 100,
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
          id: 'offline',
          title: 'Offline',
          kind: SpeechModelKind.offline,
          languages: ['ru'],
          sizeBytes: 100,
          installed: true,
        ),
      ],
    );
    await cubit.refreshCatalog();

    await cubit.start();

    expect(cubit.state.problem, DictationProblem.streamingModelRequired);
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

  testWidgets('installed model waits for the start button', (tester) async {
    speech.catalog = const SpeechCatalog(
      selectedId: 'streaming',
      models: [_streamingPending],
    );
    await cubit.load();

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () =>
                    unawaited(showDictationModelDialog(context, cubit)),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Start dictation'), findsNothing);
    expect(recorder.started, isFalse);

    speech.catalog = const SpeechCatalog(
      selectedId: 'streaming',
      models: [_streaming],
    );
    await cubit.refreshCatalog();
    await tester.pumpAndSettle();

    expect(find.text('Start dictation'), findsOneWidget);
    expect(cubit.state.phase, DictationPhase.idle);

    await tester.tap(find.text('Start dictation'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(recorder.started, isTrue);
    expect(cubit.state.phase, DictationPhase.recording);
    unawaited(cubit.cancel());
    await tester.pumpAndSettle();
  });
}

class _FakeSpeechApi implements SpeechApi {
  SpeechCatalog catalog = const SpeechCatalog(
    selectedId: 'streaming',
    models: [_streaming],
  );
  _FakeStream? lastStream;
  Object? openError;
  var streamsOpened = 0;

  @override
  Future<SpeechCatalog> speechCatalog() async => catalog;

  @override
  Future<void> installSpeechModel(String id) => Future<void>.value();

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
