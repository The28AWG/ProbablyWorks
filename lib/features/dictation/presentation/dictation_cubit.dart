/// Состояние диктовки на клиенте.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:record/record.dart';

/// Этап диктовки.
enum DictationPhase { idle, connecting, recording, finishing }

/// Почему диктовка не сработала.
enum DictationProblem {
  permissionDenied,
  microphoneMissing,
  microphoneLost,
  modelMissing,
  streamingModelRequired,
  unsupported,
  emptySpeech,
  failed,
}

/// Состояние диктовки и каталога моделей агента.
class DictationState extends Equatable {
  const DictationState({
    this.catalog,
    this.microphone = const MicrophoneState(),
    this.phase = DictationPhase.idle,
    this.partialText = '',
    this.completedText,
    this.problem,
    this.errorDetail,
    this.catalogError,
    this.modelActionError,
  });

  final SpeechCatalog? catalog;
  final MicrophoneState microphone;
  final DictationPhase phase;

  /// Промежуточный текст, который уже распознан, но ещё может измениться.
  final String partialText;

  /// Готовый текст, который композер забирает ровно один раз.
  final String? completedText;

  final DictationProblem? problem;
  final String? errorDetail;

  /// Последняя ошибка чтения каталога. Не останавливает микрофон.
  final String? catalogError;

  /// Ошибка команды над моделями; успешный опрос каталога её не скрывает.
  final String? modelActionError;

  bool get recording => phase == DictationPhase.recording;
  bool get busy => phase != DictationPhase.idle;
  bool get hasStreamingModel => _streamingModel != null;

  SpeechModelInfo? get _streamingModel {
    final catalog = this.catalog;
    if (catalog == null) return null;
    final selected = catalog.selected;
    if (selected != null &&
        selected.installed &&
        selected.kind == SpeechModelKind.streaming) {
      return selected;
    }
    return catalog.firstInstalledStreaming;
  }

  /// Модель для следующей диктовки.
  SpeechModelInfo? get streamingModel => _streamingModel;

  DictationState copyWith({
    SpeechCatalog? catalog,
    MicrophoneState? microphone,
    DictationPhase? phase,
    String? partialText,
    String? completedText,
    DictationProblem? problem,
    String? errorDetail,
    String? catalogError,
    String? modelActionError,
    bool clearCompletedText = false,
    bool clearProblem = false,
    bool clearErrorDetail = false,
    bool clearCatalogError = false,
    bool clearModelActionError = false,
  }) => DictationState(
    catalog: catalog ?? this.catalog,
    microphone: microphone ?? this.microphone,
    phase: phase ?? this.phase,
    partialText: partialText ?? this.partialText,
    completedText: clearCompletedText
        ? null
        : (completedText ?? this.completedText),
    problem: clearProblem ? null : (problem ?? this.problem),
    errorDetail: clearProblem || clearErrorDetail
        ? null
        : errorDetail ?? (problem == null ? this.errorDetail : null),
    catalogError: clearCatalogError
        ? null
        : (catalogError ?? this.catalogError),
    modelActionError: clearModelActionError
        ? null
        : (modelActionError ?? this.modelActionError),
  );

  @override
  List<Object?> get props => [
    catalog,
    microphone,
    phase,
    partialText,
    completedText,
    problem,
    errorDetail,
    catalogError,
    modelActionError,
  ];
}

/// Управляет записью и потоковым распознаванием для поля ввода.
class DictationCubit extends Cubit<DictationState> {
  DictationCubit(
    this._speech,
    this._recorder,
    this._monitor, {
    this.maxRecording = const Duration(minutes: 2),
  }) : super(DictationState(microphone: _monitor.state)) {
    _monitorSub = _monitor.changes.listen(_onMicrophone);
  }

  final SpeechApi _speech;
  final MicrophoneRecorder _recorder;
  final MicrophoneMonitor _monitor;

  /// Предел одной записи.
  final Duration maxRecording;

  late final StreamSubscription<MicrophoneState> _monitorSub;
  StreamSubscription<Uint8List>? _chunks;
  StreamSubscription<SpeechStreamEvent>? _events;
  StreamSubscription<RecordStop>? _stops;
  PcmAudioStream? _audio;
  SpeechStreamHandle? _stream;
  Timer? _timer;
  Timer? _poll;
  Future<void>? _catalogRead;
  var _catalogInvalidated = false;
  var _retryDelay = _initialRetry;
  var _closing = false;
  static const _pollInterval = Duration(milliseconds: 800);
  static const _initialRetry = Duration(seconds: 2);
  static const _maxRetry = Duration(seconds: 32);

  /// Номер текущей операции записи.
  ///
  /// `start`, `finish` и `cancel` меняют его, чтобы завершившаяся после
  /// отмены асинхронная работа не трогала ресурсы и состояние следующей
  /// диктовки.
  var _generation = 0;

  /// Защита от повторного входа, пока проверяется каталог до фазы connecting.
  var _starting = false;

  /// Читает каталог моделей и состояние микрофона.
  Future<void> load() async {
    await refreshCatalog();
    await _monitor.refresh();
  }

  /// Перечитывает каталог моделей.
  ///
  /// Ручное обновление и таймер делят один запрос. Если за это время агент
  /// принял команду, старый снимок пропускается, а все клиенты дожидаются
  /// чтения после команды (включая start, если каталога ещё нет).
  Future<void> refreshCatalog() {
    if (_closing) return Future<void>.value();
    return _catalogRead ??= Future<void>.microtask(_readCatalog);
  }

  Future<void> _readCatalog() async {
    _poll?.cancel();
    do {
      if (_closing) break;
      _catalogInvalidated = false;
      try {
        final catalog = await _speech.speechCatalog();
        if (_closing) break;
        if (_catalogInvalidated) continue;
        emit(state.copyWith(catalog: catalog, clearCatalogError: true));
        _retryDelay = _initialRetry;
        if (catalog.models.any(
          (model) => model.installing || model.validating,
        )) {
          _schedulePoll(_pollInterval);
        }
      } on Object catch (error, stack) {
        if (_closing) break;
        if (_catalogInvalidated) continue;
        AppLog.root.warning('cannot read speech catalog', error, stack);
        emit(state.copyWith(catalogError: _errorMessage(error)));
        // Первая сверка после запуска фоновой операции тоже может не пройти:
        // в старом каталоге ещё нет ни downloading, ни validating.
        _schedulePoll(_retryDelay);
        if (_retryDelay < _maxRetry) _retryDelay *= 2;
      }
    } while (_catalogInvalidated);
    _catalogRead = null;
  }

  void _schedulePoll(Duration delay) {
    _poll = Timer(delay, () => unawaited(refreshCatalog()));
  }

  /// Начинает запись и отправляет звук агенту.
  Future<void> start() async {
    if (state.phase != DictationPhase.idle || _starting) return;
    _starting = true;
    try {
      await _start();
    } finally {
      _starting = false;
    }
  }

  Future<void> _start() async {
    final generation = ++_generation;

    // Сначала проверяем модель: без неё не показываем экран диктовки и не
    // спрашиваем микрофон, а сразу отдаём проблему — интерфейс откроет выбор.
    var catalog = state.catalog;
    if (catalog == null) {
      await refreshCatalog();
      if (generation != _generation) return;
      catalog = state.catalog;
    }
    if (catalog == null) {
      _fail(DictationProblem.failed, state.catalogError);
      return;
    }
    if (!catalog.supported) {
      _fail(DictationProblem.unsupported, catalog.error);
      return;
    }
    if (state.streamingModel == null) {
      final hasOffline = catalog.models.any((item) => item.installed);
      _fail(
        hasOffline
            ? DictationProblem.streamingModelRequired
            : DictationProblem.modelMissing,
      );
      return;
    }

    // После проверки модели фаза ставится до первого await: иначе второе
    // нажатие успевает войти в start(), пока ждём разрешение или сеть.
    emit(
      state.copyWith(
        phase: DictationPhase.connecting,
        partialText: '',
        clearProblem: true,
        clearCompletedText: true,
      ),
    );
    // Разрешение запрашиваем до сети: браузер принимает getUserMedia только
    // из обработчика действия пользователя. Состояние берём у монитора, а не
    // из Cubit: событие потока может ещё не дойти до listener-а.
    var microphone = _monitor.state;
    // Синхронизируем состояние до запроса: иначе отзыв разрешения внутри
    // requestPermission выглядит как потеря микрофона и отменяет start().
    emit(state.copyWith(microphone: microphone));
    if (!microphone.permission) {
      microphone = await _monitor.requestPermission();
    } else {
      await _monitor.refresh();
      microphone = _monitor.state;
    }
    if (generation != _generation) return;
    emit(state.copyWith(microphone: microphone));
    if (!microphone.available) {
      _fail(
        microphone.permission
            ? DictationProblem.microphoneMissing
            : DictationProblem.permissionDenied,
        microphone.error,
      );
      return;
    }
    // Пока спрашивали разрешение, каталог мог обновиться.
    final model = state.streamingModel;
    if (model == null) {
      final hasOffline =
          state.catalog?.models.any((item) => item.installed) ?? false;
      _fail(
        hasOffline
            ? DictationProblem.streamingModelRequired
            : DictationProblem.modelMissing,
      );
      return;
    }
    try {
      final audio = await _recorder.startStream();
      if (generation != _generation) {
        await _cancelAudio(audio);
        return;
      }
      _audio = audio;
      final stream = await _speech.openSpeechStream(
        model.id,
        sampleRate: audio.sampleRate,
      );
      if (generation != _generation) {
        await _cancelStream(stream);
        await _cancelAudio(audio);
        return;
      }
      _stream = stream;
      _events = stream.events.listen(_onSpeechEvent);
      _chunks = audio.chunks.listen(stream.addPcm16, onError: _onAudioError);
      _stops = audio.stops.listen(_onRecordStop);
      _timer = Timer(maxRecording, () => unawaited(finish()));
      emit(state.copyWith(phase: DictationPhase.recording));
    } on Object catch (error, stack) {
      if (generation != _generation) return;
      AppLog.root.warning('cannot start dictation', error, stack);
      await _cleanup();
      _fail(DictationProblem.failed, '$error');
    }
  }

  /// Останавливает запись и дожидается итогового текста.
  Future<void> finish() async {
    if (state.phase != DictationPhase.recording) return;
    final generation = _generation;
    _timer?.cancel();
    _timer = null;
    // Ресурсы берём локально: после отмены поля уже могут принадлежать
    // следующей диктовке, и finish() не должен её трогать.
    final audio = _audio;
    final stream = _stream;
    final chunks = _chunks;
    final events = _events;
    final stops = _stops;
    emit(state.copyWith(phase: DictationPhase.finishing));
    try {
      await chunks?.cancel();
      await stops?.cancel();
      await audio?.stop();
      final text = stream == null ? '' : await stream.finish();
      await events?.cancel();
      // Отмена во время распознавания отменяет вставку текста.
      if (generation != _generation) return;
      _audio = null;
      _stream = null;
      _chunks = null;
      _events = null;
      _stops = null;
      if (text.trim().isEmpty) {
        _fail(DictationProblem.emptySpeech);
      } else {
        emit(
          state.copyWith(
            phase: DictationPhase.idle,
            partialText: '',
            completedText: text.trim(),
            clearProblem: true,
          ),
        );
      }
    } on Object catch (error, stack) {
      // Пользователь отменил диктовку: ошибка ожидаема и уже обработана
      // cancel(), новую запись трогать нельзя.
      if (generation != _generation) return;
      AppLog.root.warning('cannot finish dictation', error, stack);
      await _cleanup();
      _fail(DictationProblem.failed, '$error');
    }
  }

  /// Отменяет запись без расшифровки.
  Future<void> cancel() async {
    _generation++;
    _timer?.cancel();
    _timer = null;
    await _cleanup();
    if (isClosed) return;
    emit(
      state.copyWith(
        phase: DictationPhase.idle,
        partialText: '',
        clearProblem: true,
        clearCompletedText: true,
      ),
    );
  }

  /// Забирает готовый текст. Повторный вызов вернёт null.
  String? takeCompletedText() {
    final text = state.completedText;
    if (text == null) return null;
    emit(state.copyWith(clearCompletedText: true));
    return text;
  }

  /// Скрывает сообщение об ошибке.
  void dismissProblem() => emit(state.copyWith(clearProblem: true));

  /// Запрашивает репозиторий Hugging Face для редактора манифеста.
  Future<SpeechRepository> inspectRepository(String repo) =>
      _speech.inspectSpeechRepository(repo);

  /// Сохраняет новый или изменённый манифест. Ошибка возвращается редактору.
  Future<void> saveModel(SpeechModelManifest manifest) =>
      _run(() => _speech.saveSpeechModel(manifest), rethrowFailure: true);

  /// Запускает скачивание; возвращает причину отказа для открытого редактора.
  Future<String?> installModel(String id) =>
      _run(() => _speech.installSpeechModel(id));

  /// Запускает фоновую проверку. Результат и журнал приходят с каталогом.
  Future<void> validateModel(String id) =>
      _run(() => _speech.validateSpeechModel(id));

  /// Останавливает скачивание модели.
  Future<void> cancelInstall(String id) =>
      _run(() => _speech.cancelSpeechModelInstall(id));

  /// Удаляет модель.
  Future<void> removeModel(String id) =>
      _run(() => _speech.removeSpeechModel(id));

  /// Выбирает модель по умолчанию.
  Future<void> selectModel(String id) =>
      _run(() => _speech.selectSpeechModel(id));

  /// Повторно проверяет микрофон.
  Future<void> refreshMicrophone() => _monitor.refresh();

  /// Запрашивает доступ к микрофону.
  Future<void> requestMicrophone() async {
    await _monitor.requestPermission();
  }

  Future<String?> _run(
    Future<void> Function() action, {
    bool rethrowFailure = false,
  }) async {
    if (!_closing) emit(state.copyWith(clearModelActionError: true));
    try {
      await action();
    } on Object catch (error, stack) {
      AppLog.root.warning('speech catalog action failed', error, stack);
      final message = _errorMessage(error);
      if (!_closing) emit(state.copyWith(modelActionError: message));
      if (rethrowFailure) rethrow;
      return message;
    } finally {
      // Даже при потере ответа сервер мог принять команду.
      await _refreshAfterAction();
    }
    return null;
  }

  Future<void> _refreshAfterAction() {
    _catalogInvalidated = true;
    return refreshCatalog();
  }

  static String _errorMessage(Object error) =>
      error is SpeechException ? error.message : '$error';

  void _onMicrophone(MicrophoneState next) {
    final wasAvailable = state.microphone.available;
    emit(state.copyWith(microphone: next));
    if (wasAvailable && !next.available) {
      if (state.phase == DictationPhase.recording ||
          state.phase == DictationPhase.connecting) {
        unawaited(_abort(DictationProblem.microphoneLost, next.error));
      } else if (state.phase == DictationPhase.idle) {
        // Во время finishing запись уже останавливается сама: не сбрасываем
        // фазу, иначе finish() потеряет свои ресурсы и результат.
        _fail(DictationProblem.microphoneLost, next.error);
      }
    }
    if (next.available && state.problem == DictationProblem.microphoneLost) {
      emit(state.copyWith(clearProblem: true));
    }
  }

  void _onSpeechEvent(SpeechStreamEvent event) {
    switch (event.type) {
      case SpeechStreamEventType.partial:
        if (state.phase == DictationPhase.recording && event.text.isNotEmpty) {
          emit(state.copyWith(partialText: event.text));
        }
      case SpeechStreamEventType.error:
        unawaited(_abort(DictationProblem.failed, event.error));
      case SpeechStreamEventType.finalText:
        // Итог возвращает finish(); событие оставлено для протокола.
        break;
    }
  }

  void _onAudioError(Object error, StackTrace stack) {
    AppLog.root.warning('microphone stream failed', error, stack);
    unawaited(_abort(DictationProblem.microphoneLost, '$error'));
  }

  void _onRecordStop(RecordStop stop) {
    if (state.phase != DictationPhase.recording) return;
    if (stop.reason == RecordStopReason.stop) return;
    unawaited(
      _abort(
        stop.reason == RecordStopReason.routeChange
            ? DictationProblem.microphoneLost
            : DictationProblem.failed,
        stop.error,
      ),
    );
  }

  Future<void> _abort(DictationProblem problem, [String? detail]) async {
    await cancel();
    _fail(problem, detail);
  }

  Future<void> _cleanup() async {
    await _chunks?.cancel();
    _chunks = null;
    await _events?.cancel();
    _events = null;
    await _stops?.cancel();
    _stops = null;
    final audio = _audio;
    _audio = null;
    if (audio != null) await _cancelAudio(audio);
    final stream = _stream;
    _stream = null;
    if (stream != null) await _cancelStream(stream);
  }

  Future<void> _cancelAudio(PcmAudioStream audio) async {
    try {
      await audio.cancel();
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot cancel microphone', error, stack);
    }
  }

  Future<void> _cancelStream(SpeechStreamHandle stream) async {
    try {
      await stream.cancel();
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot cancel speech stream', error, stack);
    }
  }

  void _fail(DictationProblem problem, [String? detail]) {
    if (isClosed) return;
    emit(
      state.copyWith(
        phase: DictationPhase.idle,
        problem: problem,
        errorDetail: detail,
        partialText: '',
      ),
    );
  }

  @override
  Future<void> close() async {
    _closing = true;
    _generation++;
    _timer?.cancel();
    _poll?.cancel();
    await _monitorSub.cancel();
    await _cleanup();
    return super.close();
  }
}
