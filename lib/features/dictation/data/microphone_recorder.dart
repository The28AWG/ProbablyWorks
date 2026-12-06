/// Запись микрофона на клиенте.
///
/// Клиент не распознаёт речь сам: он отдаёт PCM16 агенту. Поэтому запись
/// потоковая и не создаёт файл ни на одной платформе.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:probably_works/features/dictation/data/microphone_device.dart';
import 'package:probably_works/features/dictation/data/microphone_devices.dart';
import 'package:record/record.dart';

export 'package:probably_works/features/dictation/data/microphone_device.dart';

/// Один открытый поток записи.
final class PcmAudioStream {
  PcmAudioStream({
    required this.chunks,
    required this.stops,
    required this.sampleRate,
    required this.stop,
    required this.cancel,
  });

  final Stream<Uint8List> chunks;

  /// Почему запись закончилась без вызова [stop]: отключили микрофон,
  /// прервал звонок или платформа сообщила об ошибке.
  final Stream<RecordStop> stops;

  /// Фактическая частота записи. Браузер может выбрать 48 кГц, и агент
  /// ресемплирует звук под модель.
  final int sampleRate;

  final Future<void> Function() stop;
  final Future<void> Function() cancel;
}

/// Проверка разрешения, список устройств и запись.
abstract interface class MicrophoneRecorder {
  /// Доступ к микрофону. При [request] платформа может показать запрос.
  Future<bool> hasPermission({bool request = true});

  /// Доступные входные устройства. На части платформ список пуст до
  /// выдачи разрешения.
  Future<List<MicrophoneDevice>> inputDevices();

  /// Начинает потоковую запись PCM16LE mono.
  ///
  /// [device] — предпочтительный микрофон. Null означает системное устройство
  /// по умолчанию; его же используем, если выбранное устройство пропало.
  Future<PcmAudioStream> startStream({MicrophoneDevice? device});

  /// Освобождает платформенный рекордер.
  Future<void> dispose();
}

/// Реализация поверх пакета `record`.
final class PlatformMicrophoneRecorder implements MicrophoneRecorder {
  AudioRecorder? _recorder;
  var _sampleRate = 16000;

  AudioRecorder _ensureRecorder() => _recorder ??= AudioRecorder();

  @override
  Future<bool> hasPermission({bool request = true}) =>
      _ensureRecorder().hasPermission(request: request);

  @override
  Future<List<MicrophoneDevice>> inputDevices() async {
    // На web обычный listInputDevices() заново вызывает getUserMedia, чтобы
    // получить подписи. Фоновый опрос не должен открывать микрофон.
    final passive = await listInputDevicesWithoutPrompt();
    if (passive != null) return passive;
    final devices = await _ensureRecorder().listInputDevices();
    return [
      for (final device in devices)
        MicrophoneDevice(id: device.id, label: device.label),
    ];
  }

  @override
  Future<PcmAudioStream> startStream({MicrophoneDevice? device}) async {
    final recorder = _ensureRecorder();
    await recorder.setOnConfigChanged((config) {
      // Платформа могла поднять частоту до 48 кГц. Агент получит фактическое
      // значение и сам решит, нужно ли ресемплировать звук.
      if (config.sampleRate > 0) _sampleRate = config.sampleRate;
    });
    final chunks = await recorder.startStream(
      RecordConfig(
        encoder: AudioEncoder.pcm16bits,
        sampleRate: 16000,
        numChannels: 1,
        device: device == null
            ? null
            : InputDevice(id: device.id, label: device.label),
        autoGain: true,
        echoCancel: true,
        noiseSuppress: true,
        audioRouteChange: AudioRouteChangeMode.stop,
      ),
    );
    var closed = false;
    Future<void> close(Future<void> Function() operation) async {
      if (closed) return;
      closed = true;
      try {
        await operation();
      } finally {
        await recorder.setOnConfigChanged(null);
      }
    }

    return PcmAudioStream(
      chunks: chunks,
      stops: recorder.onStopped(),
      sampleRate: _sampleRate,
      stop: () => close(recorder.stop),
      cancel: () => close(recorder.cancel),
    );
  }

  @override
  Future<void> dispose() async {
    await _recorder?.dispose();
    _recorder = null;
  }
}
