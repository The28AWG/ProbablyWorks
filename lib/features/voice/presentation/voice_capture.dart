/// Захват одной голосовой фразы для пульта.
///
/// Пульт не редактирует черновик и не запускает модель: ему нужен только
/// распознанный текст. Поэтому захват отделён от [DictationCubit] интерфейсом:
/// тесты подставляют фейк, а рабочий адаптер использует уже проверенный поток
/// записи и распознавания диктовки в режиме [DictationCubit.raw].
library;

import 'dart:async';

import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';

/// Почему запись не дала текста.
enum VoiceCaptureProblem {
  /// Пользователь не выдал разрешение на микрофон.
  permission,

  /// Микрофон не найден или отключился во время записи.
  microphone,

  /// На агенте нет потоковой модели распознавания.
  model,

  /// Агент не умеет потоковое распознавание.
  unsupported,

  /// Тишина: распознаватель не нашёл речи.
  empty,

  /// Любая другая ошибка записи или распознавания.
  failed,
}

/// Событие захвата.
sealed class VoiceCaptureEvent {
  const VoiceCaptureEvent();
}

/// Запись действительно началась.
final class VoiceCaptureStarted extends VoiceCaptureEvent {
  const VoiceCaptureStarted();
}

/// Промежуточный распознанный текст. Может меняться до завершения.
final class VoiceCapturePartial extends VoiceCaptureEvent {
  const VoiceCapturePartial(this.text);

  final String text;
}

/// Запись завершена, текст готов к разбору.
final class VoiceCaptureFinished extends VoiceCaptureEvent {
  const VoiceCaptureFinished(this.text);

  final String text;
}

/// Запись не дала текста.
final class VoiceCaptureFailed extends VoiceCaptureEvent {
  const VoiceCaptureFailed(this.problem, [this.detail]);

  final VoiceCaptureProblem problem;
  final String? detail;
}

/// Управление одной записью.
abstract interface class VoiceCommandCapture {
  /// События записи и распознавания.
  Stream<VoiceCaptureEvent> get events;

  /// Начинает запись. Повторный вызов во время записи ничего не делает.
  Future<void> start();

  /// Останавливает запись и дожидается итогового текста.
  Future<void> finish();

  /// Отменяет запись без распознавания.
  Future<void> cancel();

  /// Освобождает микрофон и поток распознавания.
  Future<void> dispose();
}

/// Захват поверх [DictationCubit] в режиме без умной правки.
final class DictationVoiceCapture implements VoiceCommandCapture {
  DictationVoiceCapture(this._dictation) {
    _subscription = _dictation.stream.listen(_onState);
  }

  final DictationCubit _dictation;

  /// Один слушатель — кубит пульта. Контроллер не broadcast: событие,
  /// пришедшее между созданием захвата и подпиской, не должно потеряться.
  final _events = StreamController<VoiceCaptureEvent>();

  late final StreamSubscription<DictationState> _subscription;
  var _lastPhase = DictationPhase.idle;
  var _lastPartial = '';
  DictationProblem? _lastProblem;
  var _closed = false;

  @override
  Stream<VoiceCaptureEvent> get events => _events.stream;

  @override
  Future<void> start() => _dictation.start();

  @override
  Future<void> finish() => _dictation.finish();

  @override
  Future<void> cancel() => _dictation.cancel();

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _subscription.cancel();
    await _dictation.close();
    await _events.close();
  }

  void _onState(DictationState state) {
    if (_closed) return;
    if (state.phase == DictationPhase.recording &&
        _lastPhase != DictationPhase.recording) {
      _events.add(const VoiceCaptureStarted());
    }
    _lastPhase = state.phase;

    if (state.partialText != _lastPartial) {
      _lastPartial = state.partialText;
      if (state.partialText.isNotEmpty) {
        _events.add(VoiceCapturePartial(state.partialText));
      }
    }

    // `takeCompletion` очищает поле, поэтому следующий кадр состояния не
    // пришлёт тот же текст ещё раз.
    if (state.completedText != null) {
      final completion = _dictation.takeCompletion();
      if (completion != null) {
        _events.add(VoiceCaptureFinished(completion.text));
      }
      return;
    }

    final problem = state.problem;
    if (problem != null && problem != _lastProblem) {
      _lastProblem = problem;
      _events.add(VoiceCaptureFailed(_problemOf(problem), state.errorDetail));
      // Проблема уже передана пульту; сам кубит диктовки не должен держать
      // её в состоянии и мешать следующей записи.
      _dictation.dismissProblem();
    } else if (problem == null) {
      _lastProblem = null;
    }
  }

  static VoiceCaptureProblem _problemOf(DictationProblem problem) =>
      switch (problem) {
        DictationProblem.permissionDenied => VoiceCaptureProblem.permission,
        DictationProblem.microphoneMissing ||
        DictationProblem.microphoneLost => VoiceCaptureProblem.microphone,
        DictationProblem.modelMissing ||
        DictationProblem.streamingModelRequired => VoiceCaptureProblem.model,
        DictationProblem.unsupported => VoiceCaptureProblem.unsupported,
        DictationProblem.emptySpeech => VoiceCaptureProblem.empty,
        _ => VoiceCaptureProblem.failed,
      };
}
