import 'dart:async';
import 'dart:typed_data';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_scope.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_button.dart';
import 'package:probably_works/features/dictation/presentation/widgets/dictation_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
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

DictationEditResult _editResult(String text, {String id = 'd1'}) =>
    DictationEditResult(
      text: text,
      changed: true,
      decision: DictationDecision(
        id: id,
        rawText: 'raw',
        kind: DictationEditKind.edit,
        status: DictationEditStatus.applied,
        createdAt: DateTime.utc(2026, 12, 6),
      ),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeRecorder recorder;
  late MicrophoneMonitor monitor;
  late _FakeSpeechApi speech;
  late MemoryClientSettings settings;
  late DictationCubit cubit;

  setUp(() async {
    recorder = _FakeRecorder();
    monitor = MicrophoneMonitor(recorder);
    await monitor.start();
    speech = _FakeSpeechApi();
    settings = MemoryClientSettings();
    cubit = DictationCubit(
      speech,
      recorder,
      monitor,
      handsFreeCommitDelay: const Duration(milliseconds: 10),
      settings: settings,
    );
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

  test('records from the preferred microphone and restores it', () async {
    const preferred = MicrophoneDevice(id: 'usb', label: 'USB microphone');
    recorder.devices = const [preferred];
    await monitor.refresh();
    await cubit.selectMicrophone(preferred);

    expect(cubit.state.microphonePreference, isNotNull);
    expect(cubit.state.activeMicrophone?.id, 'usb');
    expect(
      settings.values[ClientSettingsKeys.dictationMicrophone],
      contains('"id":"usb"'),
    );

    await cubit.start();
    expect(recorder.startedDevices, ['usb']);
    await cubit.cancel();

    final restored = DictationCubit(
      speech,
      recorder,
      monitor,
      settings: settings,
    );
    addTearDown(restored.close);
    await restored.load();
    expect(restored.state.microphonePreference?.id, 'usb');
    expect(restored.state.activeMicrophone?.label, 'USB microphone');
  });

  test('uses the default microphone when the preferred one is gone', () async {
    const preferred = MicrophoneDevice(id: 'usb', label: 'USB microphone');
    const builtIn = MicrophoneDevice(id: 'builtin', label: 'Built-in');
    recorder.devices = const [preferred, builtIn];
    await monitor.refresh();
    await cubit.selectMicrophone(preferred);

    recorder.devices = const [builtIn];
    await monitor.refresh();
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.preferredMicrophoneMissing, isTrue);
    expect(cubit.state.activeMicrophone, isNull);

    await cubit.start();
    expect(recorder.startedDevices, [null]);
  });

  test(
    'falls back to the default microphone if the preferred one disappears',
    () async {
      const preferred = MicrophoneDevice(id: 'usb', label: 'USB microphone');
      recorder.devices = const [preferred];
      await monitor.refresh();
      await cubit.selectMicrophone(preferred);
      recorder.rejectDeviceStarts = true;

      await cubit.start();
      expect(recorder.startedDevices, ['usb', null]);
    },
  );

  test('drops a corrupted saved microphone preference on load', () async {
    settings.values[ClientSettingsKeys.dictationMicrophone] = 'not json';

    await cubit.load();

    expect(cubit.state.microphonePreference, isNull);
    expect(
      settings.values.containsKey(ClientSettingsKeys.dictationMicrophone),
      isFalse,
    );
  });

  test('the first start waits for saved settings', () async {
    const preferred = MicrophoneDevice(id: 'usb', label: 'USB microphone');
    recorder.devices = const [preferred];
    await monitor.refresh();
    settings.values[ClientSettingsKeys.dictationMicrophone] =
        '{"id":"usb","label":"USB microphone"}';

    // Cubit из setUp уже мог прочитать настройки, поэтому проверяем новый:
    // он не вызывал load(), и старт должен сам дождаться предпочтения.
    final fresh = DictationCubit(speech, recorder, monitor, settings: settings);
    addTearDown(fresh.close);

    await fresh.start();

    expect(recorder.startedDevices, ['usb']);
  });

  test(
    'raw capture ignores smart editing and returns the transcript',
    () async {
      final raw = DictationCubit(
        speech,
        recorder,
        monitor,
        raw: true,
        settings: settings,
      );
      addTearDown(raw.close);
      await raw.setSmartEditing(true);

      await raw.start(draft: 'Привет');
      expect(raw.state.smartEditingActive, isTrue);
      final finishing = raw.finish();
      speech.lastStream!.finishCompleter.complete('громче, пожалуйста');
      await finishing;

      expect(speech.editRequests, isEmpty);
      final completion = raw.takeCompletion();
      expect(completion?.text, 'громче, пожалуйста');
      expect(completion?.replaceDraft, isFalse);
    },
  );

  test('smart dictation replaces the draft with the edited text', () async {
    await cubit.setSmartEditing(true);
    speech.editResult = DictationEditResult(
      text: 'Однажды в летнюю пору',
      changed: true,
      decision: DictationDecision(
        id: 'd1',
        rawText: 'эээ нет это была летняя пора',
        kind: DictationEditKind.edit,
        status: DictationEditStatus.applied,
        createdAt: DateTime.utc(2026, 12, 6),
        summary: 'Исправлено',
      ),
    );

    await cubit.start(draft: 'Однажды в зимнюю пору');
    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('эээ нет это была летняя пора');
    await finishing;

    expect(speech.editRequests.single.text, 'Однажды в зимнюю пору');
    expect(
      speech.editRequests.single.transcript,
      'эээ нет это была летняя пора',
    );
    final completion = cubit.takeCompletion();
    expect(completion?.text, 'Однажды в летнюю пору');
    expect(completion?.replaceDraft, isTrue);
  });

  test(
    'an external draft change during model work retries the stale edit',
    () async {
      await cubit.setSmartEditing(true);
      speech.editResults.addAll([
        _editResult('Привет, мир'),
        _editResult('Привет! мир', id: 'd2'),
      ]);
      final gate = speech.editGate = Completer<void>();

      await cubit.start(draft: 'Привет');
      speech.lastStream!
        ..emitPartial('мир')
        ..emitSegment('мир');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(speech.editRequests.single.text, 'Привет');

      // Другое устройство дописало «!» через CRDT: поле обновилось.
      cubit.syncDraft('Привет!');
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(speech.editRequests, hasLength(2));
      expect(speech.editRequests.last.text, 'Привет!');
      expect(cubit.takeCompletion()?.text, 'Привет! мир');
      await cubit.cancel();
    },
  );

  test('an external draft change becomes the base of the next block', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.addAll([
      _editResult('Привет, мир'),
      _editResult('Привет, мир! Как дела', id: 'd2'),
    ]);

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.takeCompletion()?.text, 'Привет, мир');

    cubit.syncDraft('Привет, мир!');
    speech.lastStream!
      ..emitPartial('мир! Как дела')
      ..emitSegment('Как дела');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests.last.text, 'Привет, мир!');
    expect(cubit.takeCompletion()?.text, 'Привет, мир! Как дела');
    await cubit.cancel();
  });

  test('an external draft change drops an unapplied completion', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.add(_editResult('Привет, мир'));

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.completedText, 'Привет, мир');

    cubit.syncDraft('Привет, мир!');

    expect(cubit.state.completedText, isNull);
    expect(cubit.takeCompletion(), isNull);
    await cubit.cancel();
  });

  test('a draft from another chat cancels dictation', () async {
    await cubit.setSmartEditing(true);

    await cubit.start(draft: 'Привет', target: 'chat-a');
    expect(cubit.state.recording, isTrue);

    cubit.syncDraft('Другой чат', target: 'chat-b');
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.phase, DictationPhase.idle);
    expect(recorder.cancelled, isTrue);
  });

  test('a draft change while starting becomes the edit base', () async {
    await cubit.setSmartEditing(true);
    final gate = speech.catalogGate = Completer<SpeechCatalog>();

    final starting = cubit.start(draft: 'Привет', target: 'chat-a');
    await Future<void>.delayed(Duration.zero);
    cubit.syncDraft('Привет!', target: 'chat-a');
    gate.complete(
      const SpeechCatalog(
        selectedId: 'streaming',
        models: [_streaming],
        supportsDictationEditing: true,
      ),
    );
    await starting;

    speech.lastStream!
      ..emitPartial('мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests.last.text, 'Привет!');
    await cubit.cancel();
  });

  test('a completion is not returned to another chat', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.add(_editResult('Привет, мир'));

    await cubit.start(draft: 'Привет', target: 'chat-a');
    speech.lastStream!
      ..emitPartial('мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(cubit.state.completedText, 'Привет, мир');

    expect(cubit.takeCompletion(target: 'chat-b'), isNull);
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.phase, DictationPhase.idle);
    expect(cubit.state.completedText, isNull);
  });

  test('an external draft change clears dictation undo', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.add(_editResult('Привет, мир'));

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    // Чужая правка после принятой диктовки: «отмени» не должно вернуть
    // снимок без «!».
    cubit
      ..takeCompletion()
      ..syncDraft('Привет, мир!');
    speech.lastStream!
      ..emitPartial('мир отмени')
      ..emitSegment('отмени');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, hasLength(1));
    expect(cubit.state.completedText, isNull);
    await cubit.cancel();
  });

  test(
    'a short undo command restores the previous draft without a model',
    () async {
      await cubit.setSmartEditing(true);
      speech.editResult = DictationEditResult(
        text: 'Однажды в летнюю пору',
        changed: true,
        decision: DictationDecision(
          id: 'd1',
          rawText: 'нет это была летняя пора',
          kind: DictationEditKind.edit,
          status: DictationEditStatus.applied,
          createdAt: DateTime.utc(2026, 12, 6),
        ),
      );

      await cubit.start(draft: 'Однажды в зимнюю пору');
      var finishing = cubit.finish();
      speech.lastStream!.finishCompleter.complete('нет это была летняя пора');
      await finishing;
      cubit.takeCompletion();

      await cubit.start(draft: 'Однажды в летнюю пору');
      finishing = cubit.finish();
      speech.lastStream!.finishCompleter.complete('эээ отмени');
      await finishing;

      expect(speech.editRequests, hasLength(1));
      final completion = cubit.takeCompletion();
      expect(completion?.text, 'Однажды в зимнюю пору');
      expect(completion?.replaceDraft, isTrue);
    },
  );

  test('smart dictation reports a failed edit and keeps the draft', () async {
    await cubit.setSmartEditing(true);
    speech.editError = const SpeechException('edit_failed', 'no provider');

    await cubit.start(draft: 'Привет');
    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('как дела');
    await finishing;

    expect(cubit.state.problem, DictationProblem.editFailed);
    expect(cubit.state.completedText, isNull);
  });

  test(
    'a failed edit in the middle of hands-free stops the microphone',
    () async {
      await cubit.setSmartEditing(true);
      speech.editError = const SpeechException('edit_failed', 'no provider');

      await cubit.start(draft: 'Привет');
      speech.lastStream!
        ..emitPartial('Как дела')
        ..emitSegment('Как дела');
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Ошибка не должна оставлять запись открытой: иначе микрофон продолжает
      // работать без индикатора и кнопки отмены.
      expect(cubit.state.phase, DictationPhase.idle);
      expect(cubit.state.problem, DictationProblem.editFailed);
      expect(recorder.cancelled, isTrue);
    },
  );

  test('hands-free stops before sending a draft over the edit limit', () async {
    await cubit.setSmartEditing(true);
    final draft = 'x' * (DictationEditLimits.maxTextChars + 1);

    await cubit.start(draft: draft);
    speech.lastStream!
      ..emitPartial('Новая фраза')
      ..emitSegment('Новая фраза');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, isEmpty);
    expect(cubit.state.problem, DictationProblem.editTooLarge);
    expect(cubit.state.phase, DictationPhase.idle);
    expect(recorder.cancelled, isTrue);
  });

  test('debug log records recognition events only when enabled', () async {
    await cubit.setDebugEnabled(true);
    await cubit.start(draft: 'Привет');
    speech.lastStream!.emitPartial('Привет, мир');
    await Future<void>.delayed(Duration.zero);

    expect(cubit.state.debugEnabled, isTrue);
    expect(
      cubit.state.debugEvents.any((event) => event.kind == 'start'),
      isTrue,
    );
    expect(
      cubit.state.debugEvents.any((event) => event.kind == 'partial'),
      isTrue,
    );

    cubit.clearDebugEvents();
    expect(cubit.state.debugEvents, isEmpty);
    await cubit.cancel();
  });

  test('hands-free keeps recording and applies each paused block', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.addAll([
      _editResult('Привет, мир'),
      _editResult('Привет, мир. Как дела', id: 'd2'),
    ]);

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('Привет, мир')
      ..emitSegment('Привет, мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(cubit.state.phase, DictationPhase.recording);
    expect(speech.editRequests.single.text, 'Привет');
    expect(cubit.takeCompletion()?.text, 'Привет, мир');

    speech.lastStream!
      ..emitPartial('Привет, мир Как дела')
      ..emitSegment('Как дела');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(cubit.state.recording, isTrue);
    expect(speech.editRequests, hasLength(2));
    expect(speech.editRequests.last.text, 'Привет, мир');
    expect(cubit.takeCompletion()?.text, 'Привет, мир. Как дела');

    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('Привет, мир Как дела');
    await finishing;

    expect(cubit.state.phase, DictationPhase.idle);
  });

  test('hands-free works with cumulative partials only', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.addAll([
      _editResult('Привет, мир'),
      _editResult('Привет, мир. Как дела', id: 'd2'),
    ]);

    await cubit.start(draft: 'Привет');
    speech.lastStream!.emitPartial('Привет, мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests.single.transcript, 'Привет, мир');
    expect(cubit.takeCompletion()?.text, 'Привет, мир');

    speech.lastStream!.emitPartial('Привет, мир Как дела');
    await Future<void>.delayed(Duration.zero);
    // В строке распознавания только новая порция, а не весь старый текст.
    expect(cubit.state.partialText, 'Как дела');

    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(speech.editRequests, hasLength(2));
    expect(speech.editRequests.last.transcript, 'Как дела');
    expect(cubit.takeCompletion()?.text, 'Привет, мир. Как дела');

    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('Привет, мир Как дела');
    await finishing;
    expect(cubit.state.phase, DictationPhase.idle);
  });

  test('hands-free sends each endpoint as a separate block', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.addAll([
      _editResult('Привет', id: 'd1'),
      _editResult('Привет, мир', id: 'd2'),
    ]);

    await cubit.start(draft: '');
    speech.lastStream!
      ..emitSegment('Привет')
      ..emitPartial('Привет мир')
      ..emitSegment('мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, hasLength(2));
    expect(speech.editRequests.first.transcript, 'Привет');
    expect(speech.editRequests.last.transcript, 'мир');
    expect(speech.editRequests.last.text, 'Привет');
    expect(cubit.takeCompletion()?.text, 'Привет, мир');
  });

  test('hands-free applies blocks strictly in order', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.addAll([
      _editResult('Первый блок', id: 'd1'),
      _editResult('Первый блок. Второй блок', id: 'd2'),
    ]);
    final gate = speech.editGate = Completer<void>();

    await cubit.start(draft: '');
    speech.lastStream!
      ..emitPartial('Первый блок')
      ..emitSegment('Первый блок');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    speech.lastStream!
      ..emitPartial('Первый блок Второй блок')
      ..emitSegment('Второй блок');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, hasLength(1));
    gate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, hasLength(2));
    expect(speech.editRequests.last.text, 'Первый блок');
    expect(cubit.takeCompletion()?.text, 'Первый блок. Второй блок');
    await cubit.cancel();
  });

  test(
    'interrupt discards pending model work and accepts new speech',
    () async {
      await cubit.setSmartEditing(true);
      speech.editResults.add(_editResult('Первый', id: 'd1'));
      final gate = speech.editGate = Completer<void>();

      await cubit.start(draft: '');
      speech.lastStream!.emitSegment('Первый');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      speech.lastStream!.emitSegment('Второй');
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(cubit.state.processingBlock, isTrue);
      expect(cubit.state.pendingBlocks, 2);

      cubit.cancelPendingEdits();
      expect(cubit.state.processingBlock, isFalse);
      expect(cubit.state.pendingBlocks, 0);

      speech.editGate = null;
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(speech.editRequests, hasLength(1));
      expect(cubit.state.completedText, isNull);

      speech.editResults.add(_editResult('Третий', id: 'd2'));
      speech.lastStream!.emitSegment('Третий');
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(speech.editRequests, hasLength(2));
      expect(speech.editRequests.last.transcript, 'Третий');
      expect(cubit.takeCompletion()?.text, 'Третий');
    },
  );

  test('manual stop flushes the last hands-free block', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.add(_editResult('Привет, мир'));

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('Привет, мир')
      ..emitSegment('Привет, мир');
    await Future<void>.delayed(Duration.zero);
    final finishing = cubit.finish();
    speech.lastStream!.finishCompleter.complete('Привет, мир');
    await finishing;

    expect(speech.editRequests.single.transcript, 'Привет, мир');
    expect(cubit.state.phase, DictationPhase.idle);
    expect(cubit.takeCompletion()?.text, 'Привет, мир');
  });

  test('hands-free has no recording timeout', () async {
    final otherRecorder = _FakeRecorder();
    final otherMonitor = MicrophoneMonitor(otherRecorder);
    await otherMonitor.start();
    final other = DictationCubit(
      speech,
      otherRecorder,
      otherMonitor,
      maxRecording: const Duration(milliseconds: 20),
      handsFreeCommitDelay: const Duration(milliseconds: 10),
    );
    addTearDown(() async {
      await other.close();
      await otherMonitor.dispose();
      await otherRecorder.dispose();
    });
    await other.setSmartEditing(true);

    await other.start();
    await Future<void>.delayed(const Duration(milliseconds: 60));

    expect(other.state.phase, DictationPhase.recording);
    await other.cancel();
  });

  test('a short undo command works in hands-free', () async {
    await cubit.setSmartEditing(true);
    speech.editResults.add(_editResult('Привет, мир'));

    await cubit.start(draft: 'Привет');
    speech.lastStream!
      ..emitPartial('Привет, мир')
      ..emitSegment('Привет, мир');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    cubit.takeCompletion();

    speech.lastStream!
      ..emitPartial('Привет, мир отмени')
      ..emitSegment('отмени');
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(speech.editRequests, hasLength(1));
    expect(cubit.state.phase, DictationPhase.recording);
    expect(cubit.takeCompletion()?.text, 'Привет');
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

  testWidgets('a controller change while dictating becomes the next base', (
    tester,
  ) async {
    await cubit.setSmartEditing(true);
    await cubit.load();
    final controller = TextEditingController(text: 'Привет');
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

    await tester.tap(find.byTooltip('Dictate'));
    await tester.pumpAndSettle();
    expect(cubit.state.recording, isTrue);

    // Экран применил чужую правку (CRDT) к контроллеру: кнопка должна
    // сообщить об этом кубиту, иначе следующий ответ модели возьмёт старый
    // текст и затрёт «!».
    await tester.runAsync(() async {
      controller.text = 'Привет!';
      speech.lastStream!
        ..emitPartial('мир')
        ..emitSegment('мир');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();

    expect(speech.editRequests.last.text, 'Привет!');
    await tester.runAsync(cubit.cancel);
    await tester.pump();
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
    supportsDictationEditing: true,
  );
  _FakeStream? lastStream;
  Object? openError;
  Object? actionError;
  Object? catalogError;
  Completer<void>? openGate;
  Completer<SpeechCatalog>? catalogGate;
  var catalogReads = 0;
  var streamsOpened = 0;
  final editRequests = <DictationEditRequest>[];
  final editResults = <DictationEditResult>[];
  DictationEditResult? editResult;
  Object? editError;
  Completer<void>? editGate;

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
  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async {
    editRequests.add(request);
    if (editError case final error?) throw error;
    await editGate?.future;
    if (editResults.isNotEmpty) return editResults.removeAt(0);
    return editResult ??
        DictationEditResult(
          text: request.text,
          changed: false,
          decision: DictationDecision(
            id: 'noop',
            rawText: request.transcript,
            kind: DictationEditKind.noop,
            status: DictationEditStatus.applied,
            createdAt: DateTime.utc(2026, 12, 6),
          ),
        );
  }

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

  void emitSegment(String text) =>
      _events.add(SpeechStreamEvent.segmentFinal(text));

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
  bool rejectDeviceStarts = false;
  var starts = 0;
  final startedDevices = <String?>[];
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
  Future<PcmAudioStream> startStream({MicrophoneDevice? device}) async {
    if (device != null && rejectDeviceStarts) {
      startedDevices.add(device.id);
      throw StateError('device is gone');
    }
    started = true;
    starts++;
    startedDevices.add(device?.id);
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
