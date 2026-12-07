/// Состояние диктовки на клиенте.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_preference.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/domain/dictation_command.dart';
import 'package:probably_works/features/dictation/domain/dictation_draft_session.dart';
import 'package:probably_works/features/dictation/presentation/dictation_debug_event.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/util/char_substring.dart';
import 'package:pw_agent/core/util/redactor.dart';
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
  editFailed,
  editTooLarge,
  failed,
}

/// Состояние диктовки и каталога моделей агента.
class DictationState extends Equatable {
  const DictationState({
    this.catalog,
    this.microphone = const MicrophoneState(),
    this.microphonePreference,
    this.phase = DictationPhase.idle,
    this.partialText = '',
    this.completedText,
    this.completedReplacesDraft = false,
    this.smartEditing = false,
    this.processingBlock = false,
    this.pendingBlocks = 0,
    this.processingText = '',
    this.debugEnabled = false,
    this.debugEvents = const [],
    this.problem,
    this.errorDetail,
    this.catalogError,
    this.modelActionError,
  });

  final SpeechCatalog? catalog;
  final MicrophoneState microphone;

  /// Предпочтительный микрофон из клиентских настроек.
  ///
  /// Null — использовать системное устройство по умолчанию. Выбор не жёсткий:
  /// при отключении устройства диктовка возвращается к умолчанию, но
  /// сохранённое предпочтение остаётся и снова заработает после подключения.
  final MicrophonePreference? microphonePreference;

  final DictationPhase phase;

  /// Промежуточный текст, который уже распознан, но ещё может измениться.
  final String partialText;

  /// Готовый текст, который композер забирает ровно один раз.
  final String? completedText;

  /// Заменять ли поле целиком. Умная диктовка возвращает весь черновик,
  /// обычная — только вставку в позицию курсора.
  final bool completedReplacesDraft;

  /// Включена ли экспериментальная правка голосом.
  final bool smartEditing;

  /// Идёт запрос к редактору за очередной блок hands-free.
  final bool processingBlock;

  /// Сколько блоков ждёт редактор, включая текущий.
  final int pendingBlocks;

  /// Короткий предпросмотр блока, который сейчас обрабатывает модель.
  final String processingText;

  /// Включена ли отладочная лента диктовки.
  final bool debugEnabled;

  /// Последние события распознавания и обработки. Только в памяти.
  final List<DictationDebugEvent> debugEvents;

  final DictationProblem? problem;
  final String? errorDetail;

  /// Последняя ошибка чтения каталога. Не останавливает микрофон.
  final String? catalogError;

  /// Ошибка команды над моделями; успешный опрос каталога её не скрывает.
  final String? modelActionError;

  bool get recording => phase == DictationPhase.recording;
  bool get busy => phase != DictationPhase.idle;
  bool get hasStreamingModel => _streamingModel != null;

  /// Диктовка без рук включена и хост умеет `/speech/edit`.
  ///
  /// Старый демон не должен получать запросы на неизвестный маршрут, даже
  /// если настройка осталась с прошлого подключения.
  bool get smartEditingActive =>
      smartEditing && (catalog?.supportsDictationEditing ?? false);

  /// Подключённый микрофон, который сейчас реально выбран.
  ///
  /// Null означает системное устройство по умолчанию — как при отсутствии
  /// предпочтения, так и при отключении выбранного микрофона.
  MicrophoneDevice? get activeMicrophone {
    final preference = microphonePreference;
    if (preference == null) return null;
    for (final device in microphone.devices) {
      if (device.id == preference.id) return device;
    }
    return null;
  }

  /// Предпочтение сохранено, но такого устройства сейчас нет.
  bool get preferredMicrophoneMissing =>
      microphonePreference != null && activeMicrophone == null;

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
    MicrophonePreference? microphonePreference,
    DictationPhase? phase,
    String? partialText,
    String? completedText,
    bool? completedReplacesDraft,
    bool? smartEditing,
    bool? processingBlock,
    int? pendingBlocks,
    String? processingText,
    bool? debugEnabled,
    List<DictationDebugEvent>? debugEvents,
    DictationProblem? problem,
    String? errorDetail,
    String? catalogError,
    String? modelActionError,
    bool clearCompletedText = false,
    bool clearProblem = false,
    bool clearErrorDetail = false,
    bool clearCatalogError = false,
    bool clearModelActionError = false,
    bool clearMicrophonePreference = false,
  }) => DictationState(
    catalog: catalog ?? this.catalog,
    microphone: microphone ?? this.microphone,
    microphonePreference: clearMicrophonePreference
        ? null
        : (microphonePreference ?? this.microphonePreference),
    phase: phase ?? this.phase,
    partialText: partialText ?? this.partialText,
    completedText: clearCompletedText
        ? null
        : (completedText ?? this.completedText),
    completedReplacesDraft:
        !clearCompletedText &&
        (completedReplacesDraft ?? this.completedReplacesDraft),
    smartEditing: smartEditing ?? this.smartEditing,
    processingBlock: processingBlock ?? this.processingBlock,
    pendingBlocks: pendingBlocks ?? this.pendingBlocks,
    processingText: processingText ?? this.processingText,
    debugEnabled: debugEnabled ?? this.debugEnabled,
    debugEvents: debugEvents ?? this.debugEvents,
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
    microphonePreference,
    phase,
    partialText,
    completedText,
    completedReplacesDraft,
    smartEditing,
    processingBlock,
    pendingBlocks,
    processingText,
    debugEnabled,
    debugEvents,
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
    this.handsFreeCommitDelay = const Duration(milliseconds: 2500),
    this.settings,
    this.raw = false,
  }) : super(DictationState(microphone: _monitor.state)) {
    _monitorSub = _monitor.changes.listen(_onMicrophone);
  }

  final SpeechApi _speech;
  final MicrophoneRecorder _recorder;
  final MicrophoneMonitor _monitor;

  /// Захват речи без правки черновика.
  ///
  /// Голосовому пульту нужен ровно распознанный текст, а не умная диктовка:
  /// команда должна дойти до сервера как можно быстрее и не зависеть от
  /// модели редактора. В этом режиме [smartEditingActive] всегда false, даже
  /// если экспериментальная настройка включена на устройстве.
  final bool raw;

  /// Клиентские настройки экрана. Null — умная диктовка недоступна.
  final ClientSettings? settings;

  /// Предел одной записи в обычном режиме. Hands-free не ограничен: запись
  /// завершает пользователь кнопкой «стоп».
  final Duration maxRecording;

  /// Сколько тишины ждать после endpoint, прежде чем отправить блок в
  /// редактор. Короткая пауза внутри мысли склеивается со следующим
  /// сегментом.
  final Duration handsFreeCommitDelay;

  /// Сессия правки. Null — умная диктовка выключена или текст уже разошёлся
  /// с полем ввода.
  DictationDraftSession? _session;

  /// Черновик, с которым начата текущая запись.
  String _draft = '';

  /// Чат, в чьё поле идёт умная диктовка.
  ///
  /// Кубит общий для экрана, а поле ввода переключается вместе с чатом.
  /// Если черновик пришёл из другого чата, результат редактора применять
  /// нельзя: он относится к прежнему полю.
  String? _target;

  /// Растёт, когда поле изменилось не результатом этой диктовки.
  ///
  /// Редактор получает весь текст и возвращает новый целиком. Если за время
  /// ответа поле изменилось (другое устройство через CRDT или ручная правка),
  /// применять этот ответ нельзя: он затрёт чужие символы. По номеру видно,
  /// что запрос устарел.
  var _draftRevision = 0;

  /// Накопленный текст распознавателя. Приходит в `partial` и растёт по мере
  /// речи; именно он, а не черновик, задаёт границы порций.
  String _streamText = '';

  /// Префикс [_streamText], который уже отправлен в редактор. По нему
  /// вычисляется только новая порция: старый распознанный текст не уходит в
  /// модель повторно.
  String _sentText = '';

  /// Была ли в текущей сессии хоть одна распознанная фраза.
  var _heardSpeech = false;

  /// Очередь блоков hands-free. Блоки уходят в редактор строго по порядку.
  final _blockTokens = <int>{};
  var _nextBlockToken = 0;
  var _editGeneration = 0;
  Future<void> _blockTail = Future<void>.value();

  late final StreamSubscription<MicrophoneState> _monitorSub;
  StreamSubscription<Uint8List>? _chunks;
  StreamSubscription<SpeechStreamEvent>? _events;
  StreamSubscription<RecordStop>? _stops;
  PcmAudioStream? _audio;
  SpeechStreamHandle? _stream;
  Timer? _timer;
  Timer? _pauseTimer;
  Timer? _poll;
  Future<void>? _catalogRead;
  var _catalogInvalidated = false;
  var _retryDelay = _initialRetry;
  var _closing = false;
  static const _pollInterval = Duration(milliseconds: 800);
  static const _initialRetry = Duration(seconds: 2);
  static const _maxRetry = Duration(seconds: 32);

  /// Сколько раз повторить правку, если поле менялось во время ответа модели.
  ///
  /// Обычно достаточно одного повтора. Предел не даёт бесконечно гонять
  /// модель, пока другое устройство непрерывно печатает.
  static const _maxStaleRetries = 3;

  /// Номер текущей операции записи.
  ///
  /// `start`, `finish` и `cancel` меняют его, чтобы завершившаяся после
  /// отмены асинхронная работа не трогала ресурсы и состояние следующей
  /// диктовки.
  var _generation = 0;

  /// Защита от повторного входа, пока проверяется каталог до фазы connecting.
  var _starting = false;

  /// Умная правка активна и разрешена текущим режимом кубита.
  ///
  /// В [raw] она выключена: голосовой пульт обрабатывает команду сам.
  bool get _smartEditingActive => !raw && state.smartEditingActive;

  /// Чтение клиентских настроек, начатое `load()` или первым стартом.
  ///
  /// `start()` ждёт этот future: иначе первая диктовка сразу после запуска
  /// могла не увидеть сохранённый микрофон и режим правки.
  Future<void>? _clientSettingsRead;

  /// Читает клиентские настройки, каталог моделей и состояние микрофона.
  Future<void> load() async {
    await _ensureClientSettings();
    await refreshCatalog();
    await _monitor.refresh();
  }

  /// Читает клиентские настройки один раз, если они ещё не прочитаны.
  ///
  /// Неудачное чтение не кэшируется: следующая попытка (например, старт
  /// диктовки) может пройти, если хранилище временно было недоступно.
  Future<void> _ensureClientSettings() async {
    final existing = _clientSettingsRead;
    if (existing != null) return existing;
    final read = _loadClientSettings();
    _clientSettingsRead = read;
    try {
      await read;
    } on Object {
      if (identical(_clientSettingsRead, read)) _clientSettingsRead = null;
      rethrow;
    }
  }

  Future<void> _loadClientSettings() async {
    final client = settings;
    if (client == null) return;
    final value = await client.read(ClientSettingsKeys.dictationSmart);
    final debug = await client.read(ClientSettingsKeys.dictationDebug);
    final rawMicrophone = await client.read(
      ClientSettingsKeys.dictationMicrophone,
    );
    final preference = MicrophonePreference.decode(rawMicrophone);
    if (rawMicrophone != null && preference == null) {
      // Битое значение не должно оставаться в настройках: иначе следующий
      // запуск снова разберёт мусор, а после смены формата он может стать
      // валидным. Очистка не критична для загрузки, поэтому ошибку только
      // журналируем.
      try {
        await client.write(ClientSettingsKeys.dictationMicrophone, null);
      } on Object catch (error, stack) {
        AppLog.root.warning(
          'cannot clear invalid microphone preference',
          error,
          stack,
        );
      }
    }
    if (isClosed) return;
    emit(
      state.copyWith(
        smartEditing: value == 'true',
        debugEnabled: debug == 'true',
        microphonePreference: preference,
        clearMicrophonePreference: preference == null,
      ),
    );
  }

  /// Включает или выключает экспериментальную правку голосом.
  ///
  /// Настройка клиентская: один экран может работать с умной диктовкой, а
  /// другой — с обычной вставкой. Агент получает флаг неявно: в умном режиме
  /// клиент вызывает [SpeechApi.editDictation] вместо простой вставки.
  Future<void> setSmartEditing(bool value) async {
    if (state.smartEditing == value) return;
    emit(state.copyWith(smartEditing: value));
    if (!value) _session = null;
    await settings?.write(
      ClientSettingsKeys.dictationSmart,
      value ? 'true' : null,
    );
  }

  /// Включает отладочную ленту диктовки.
  Future<void> setDebugEnabled(bool value) async {
    if (state.debugEnabled == value) return;
    emit(
      value
          ? state.copyWith(debugEnabled: true)
          : state.copyWith(debugEnabled: false, debugEvents: const []),
    );
    await settings?.write(
      ClientSettingsKeys.dictationDebug,
      value ? 'true' : null,
    );
  }

  /// Запоминает предпочтительный микрофон.
  ///
  /// [device] — выбранное устройство, null — системное по умолчанию.
  /// Предпочтение хранится на устройстве и не мешает диктовке, если микрофон
  /// отключён: в этом случае запись идёт с системного устройства.
  Future<void> selectMicrophone(MicrophoneDevice? device) async {
    final preference = device == null
        ? null
        : MicrophonePreference.fromDevice(device);
    emit(
      state.copyWith(
        microphonePreference: preference,
        clearMicrophonePreference: preference == null,
      ),
    );
    await settings?.write(
      ClientSettingsKeys.dictationMicrophone,
      preference?.encode(),
    );
  }

  /// Очищает отладочную ленту.
  void clearDebugEvents() => emit(state.copyWith(debugEvents: const []));

  /// Прерывает обработку модели, не останавливая запись.
  ///
  /// Уже отправленный HTTP-запрос отменить нельзя, но его результат больше
  /// не применяется. Очередь очищается, а новая речь начинает новую цепочку
  /// блоков без ожидания старого ответа.
  void cancelPendingEdits() {
    if (_blockTokens.isEmpty) return;
    _editGeneration++;
    _blockTokens.clear();
    _blockTail = Future<void>.value();
    _debug('interrupt', 'pending model work discarded');
    if (!isClosed) {
      emit(
        state.copyWith(
          processingBlock: false,
          pendingBlocks: 0,
          processingText: '',
        ),
      );
    }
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

  /// Принимает текст поля, изменённый не результатом этой диктовки.
  ///
  /// Умный редактор получает черновик целиком и возвращает готовый текст.
  /// Если во время записи поле изменило другое устройство (через CRDT) или
  /// пользователь набрал что-то руками, прежняя база перестаёт описывать
  /// поле: следующий ответ модели затёр бы чужие символы. Сессия переезжает
  /// на новый текст, незавершённые ответы считаются устаревшими, а уже
  /// готовый, но ещё не применённый ответ снимается.
  void syncDraft(String text, {String? target}) {
    if (isClosed) return;
    if (target != null && _target != null && target != _target) {
      // Поле сменилось вместе с чатом: продолжать диктовку в чужой черновик
      // нельзя, даже если текст совпал. Отменяем запись, а не применяем к
      // новому чату фразу из старого.
      unawaited(cancel());
      return;
    }
    if (state.phase == DictationPhase.idle && !_starting) return;
    final session = _session;
    if (session == null || state.phase == DictationPhase.idle) {
      // Сессия ещё не создана: `_start` ждёт каталог, настройки или
      // разрешение. Запоминаем последний текст, чтобы редактор не получил
      // снимок, сделанный до чужой правки.
      _draft = text;
      return;
    }
    if (!_smartEditingActive || session.text == text) return;
    _draft = text;
    _session = session.rebased(text);
    _draftRevision++;
    if (state.completedText != null) {
      emit(state.copyWith(clearCompletedText: true));
    }
    _debug('sync', 'draft changed externally: len=${text.length}');
  }

  /// Начинает запись и отправляет звук агенту.
  ///
  /// [draft] — текущий текст поля ввода. В умном режиме он становится базой
  /// правки; в обычном не используется.
  Future<void> start({String draft = '', String? target}) async {
    if (state.phase != DictationPhase.idle || _starting) return;
    _starting = true;
    try {
      _target = target;
      _draft = draft;
      await _start();
    } finally {
      _starting = false;
    }
  }

  /// Открывает запись с предпочтительного микрофона.
  ///
  /// Устройство могли отключить между последним опросом и стартом. В этом
  /// случае предпочтение не должно превращаться в отказ: пробуем системное
  /// устройство по умолчанию, а сохранённый выбор оставляем на будущее.
  Future<PcmAudioStream> _startMicrophone(MicrophoneDevice? device) async {
    if (device == null) return _recorder.startStream();
    try {
      return await _recorder.startStream(device: device);
    } on Object catch (error, stack) {
      AppLog.root.warning(
        'preferred microphone is unavailable, using default',
        error,
        stack,
      );
      return _recorder.startStream();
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

    // Настройки читаются после создания Cubit. Дожидаемся их до выбора
    // микрофона и режима правки: иначе первая диктовка сразу после запуска
    // могла не увидеть сохранённое предпочтение.
    try {
      await _ensureClientSettings();
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot read dictation settings', error, stack);
    }
    if (generation != _generation) return;

    // После проверки модели фаза ставится до первого await: иначе второе
    // нажатие успевает войти в start(), пока ждём разрешение или сеть.
    // `_draft` уже мог обновиться из `syncDraft`, пока грузились каталог и
    // настройки: стартом считается последний текст, а не аргумент кнопки.
    _draftRevision = 0;
    _streamText = '';
    _sentText = '';
    _heardSpeech = false;
    _pauseTimer?.cancel();
    _pauseTimer = null;
    if (_smartEditingActive) {
      // Пользователь мог править текст руками после прошлой диктовки. Тогда
      // история версий больше не описывает поле и начинается заново.
      if (_session?.text != _draft) {
        _session = DictationDraftSession.start(_draft);
      }
    } else {
      _session = null;
    }
    emit(
      state.copyWith(
        phase: DictationPhase.connecting,
        partialText: '',
        clearProblem: true,
        clearCompletedText: true,
        debugEvents: const [],
      ),
    );
    _debug('start', 'smart=$_smartEditingActive draft="${_preview(_draft)}"');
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
      final audio = await _startMicrophone(state.activeMicrophone);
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
      if (!_smartEditingActive) {
        _timer = Timer(maxRecording, () => unawaited(finish()));
      }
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
      if (_smartEditingActive) {
        await _finishHandsFree(text, generation);
      } else if (text.trim().isEmpty) {
        _fail(DictationProblem.emptySpeech);
      } else {
        emit(
          state.copyWith(
            phase: DictationPhase.idle,
            partialText: '',
            completedText: text.trim(),
            completedReplacesDraft: false,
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

  /// Завершает hands-free: отправляет последнюю неотправленную порцию,
  /// дожидается очереди редактора и только потом переводит диктовку в idle.
  Future<void> _finishHandsFree(String finalText, int generation) async {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    final text = finalText.trim();
    if (text.isNotEmpty) _streamText = text;
    if (_streamText.trim().isNotEmpty) _heardSpeech = true;
    final delta = _tailAfter(_sentText, _streamText);
    _debug('stop', 'final=${_streamText.length} delta="${_preview(delta)}"');
    if (delta.isNotEmpty) {
      _sentText = _streamText;
      _enqueueBlock(delta);
    }
    await _blockTail;
    if (generation != _generation || isClosed) return;
    if (!_heardSpeech) {
      _fail(DictationProblem.emptySpeech);
      return;
    }
    // Ошибка блока уже перевела диктовку в idle и показала проблему. Нельзя
    // затирать её поздним «успешным» завершением.
    if (state.phase == DictationPhase.finishing && state.problem == null) {
      emit(
        state.copyWith(
          phase: DictationPhase.idle,
          partialText: '',
          clearProblem: true,
        ),
      );
    }
  }

  /// Перезапускает паузу после новой распознанной части.
  ///
  /// Таймер считается от последнего изменения текста, а не от endpoint:
  /// так клиент работает и с новым потоком, который присылает `segment`, и
  /// со старым демоном, который присылает только накопленный `partial`.
  void _restartPauseTimer() {
    _pauseTimer?.cancel();
    final generation = _generation;
    _pauseTimer = Timer(handsFreeCommitDelay, () {
      if (generation != _generation ||
          state.phase != DictationPhase.recording) {
        return;
      }
      _flushDelta();
    });
  }

  /// Отправляет в редактор только текст, которого ещё не было в очереди.
  void _flushDelta() {
    _pauseTimer?.cancel();
    _pauseTimer = null;
    final delta = _tailAfter(_sentText, _streamText);
    if (delta.isEmpty) return;
    _debug('flush', 'block="${_preview(delta)}" sent=${_sentText.length}');
    _sentText = _streamText;
    _enqueueBlock(delta);
  }

  /// Ставит блок в последовательную очередь.
  ///
  /// Пока модель обрабатывает один блок, пользователь может продолжать
  /// говорить. Следующий блок начнётся только после записи предыдущего,
  /// поэтому правки не обгоняют друг друга и не затирают черновик.
  void _enqueueBlock(String text) {
    final block = text.trim();
    if (block.isEmpty) return;
    final generation = _generation;
    final editGeneration = _editGeneration;
    final token = _nextBlockToken++;
    _blockTokens.add(token);
    _debug(
      'queue',
      'pending=${_blockTokens.length} block="${_preview(block)}"',
    );
    if (!isClosed) {
      emit(
        state.copyWith(
          processingBlock: true,
          pendingBlocks: _blockTokens.length,
        ),
      );
    }
    _blockTail = _queueBlock(
      block,
      generation,
      editGeneration,
      token,
      _blockTail,
    );
  }

  /// Ждёт предыдущий блок и применяет следующий, не теряя порядок.
  Future<void> _queueBlock(
    String block,
    int generation,
    int editGeneration,
    int token,
    Future<void> previous,
  ) async {
    await previous;
    try {
      if (generation != _generation ||
          editGeneration != _editGeneration ||
          state.problem != null) {
        return;
      }
      await _applyBlock(block, generation, editGeneration);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot apply dictation block', error, stack);
    } finally {
      _blockTokens.remove(token);
      if (!isClosed) {
        emit(
          state.copyWith(
            processingBlock: _blockTokens.isNotEmpty,
            pendingBlocks: _blockTokens.length,
            processingText: _blockTokens.isEmpty ? '' : state.processingText,
          ),
        );
      }
    }
  }

  /// Применяет один блок: команду отмены/повтора или обычную правку.
  Future<void> _applyBlock(
    String transcript,
    int generation,
    int editGeneration,
  ) async {
    final initial = _session ?? DictationDraftSession.start(_draft);
    _debug(
      'edit',
      'draft=${initial.text.length} block="${_preview(transcript)}"',
    );
    if (!isClosed) {
      emit(state.copyWith(processingText: _preview(transcript)));
    }
    final command = parseDictationCommand(transcript);
    if (command != null) {
      final next = switch (command) {
        DictationCommand.undo => initial.undo(transcript),
        DictationCommand.redo => initial.redo(transcript),
      };
      // В hands-free «отмени» без истории не должна обрывать запись: просто
      // игнорируем команду и продолжаем слушать. После чужой правки история
      // очищена, поэтому отмена не вернёт текст без чужих символов.
      if (next == null ||
          generation != _generation ||
          editGeneration != _editGeneration) {
        return;
      }
      _session = next;
      _debug('command', '${command.name} -> ${next.text.length}');
      _emitDraft(next.text);
      return;
    }
    for (var attempt = 0; attempt < _maxStaleRetries; attempt++) {
      final session = _session ?? DictationDraftSession.start(_draft);
      // Пределы проверяются до запроса: иначе агент ответит 422, а длинная
      // сессия будет тратить раунд на заведомо отклоняемую правку.
      if (session.text.length > DictationEditLimits.maxTextChars ||
          transcript.length > DictationEditLimits.maxTranscriptChars) {
        _debug('error', 'edit request is too large');
        await _failEdit(DictationProblem.editTooLarge);
        return;
      }
      final requestRevision = _draftRevision;
      try {
        final result = await _speech.editDictation(
          DictationEditRequest(
            text: session.text,
            transcript: transcript,
            decisions: session.decisions,
            previousText: session.previousText,
          ),
        );
        if (generation != _generation || editGeneration != _editGeneration) {
          return;
        }
        if (requestRevision != _draftRevision) {
          // Пока модель думала, поле изменилось. Её ответ относится к старому
          // тексту; повторяем на актуальном, иначе чужие символы исчезнут.
          _debug('stale', 'draft changed during edit; retry ${attempt + 1}');
          continue;
        }
        final next = session.record(result);
        _session = next;
        _debug(
          'result',
          'changed=${result.changed} kind=${result.decision.kind.name} '
              'len=${result.text.length} note="${_preview(result.decision.summary)}"',
        );
        if (result.changed) _emitDraft(result.text);
        return;
      } on Object catch (error, stack) {
        if (generation != _generation || editGeneration != _editGeneration) {
          return;
        }
        AppLog.root.warning('cannot edit dictation block', error, stack);
        _debug('error', 'editor failed: $error');
        await _failEdit(DictationProblem.editFailed);
        return;
      }
    }
    // Поле менялось на каждой попытке. Применять последний ответ всё равно
    // нельзя: он снова может быть основан на устаревшем тексте. Блок
    // пропускается, следующая фраза начнётся с актуального черновика.
    _debug('stale', 'draft kept changing; block dropped');
  }

  /// Показывает обновлённый черновик, не завершая запись.
  void _emitDraft(String text) {
    if (isClosed) return;
    _debug('draft', 'len=${text.length}');
    emit(
      state.copyWith(
        partialText: '',
        completedText: text,
        completedReplacesDraft: true,
        clearProblem: true,
      ),
    );
  }

  /// Добавляет событие в отладочную ленту, если она включена.
  void _debug(String kind, String message) {
    if (isClosed || !state.debugEnabled) return;
    final events = [
      ...state.debugEvents,
      DictationDebugEvent(
        at: DateTime.now(),
        kind: kind,
        message: Redactor.redact(message),
      ),
    ];
    if (events.length > 40) {
      events.removeRange(0, events.length - 40);
    }
    emit(state.copyWith(debugEvents: events));
  }

  /// Короткий однострочный предпросмотр текста для ленты.
  String _preview(String text) {
    final single = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (single.length <= 80) return single;
    return '${charPrefix(single, 80)}…';
  }

  /// Хвост [text] после общего префикса с [prefix].
  ///
  /// Распознаватель отдаёт накопленный текст. Сравниваем его с уже
  /// отправленным префиксом, чтобы в редактор уходила только новая порция,
  /// а не весь ранее произнесённый текст. Это запасной путь: основной —
  /// `segment` по endpoint, но таймер работает и для нового демона, и для
  /// старого, который присылает только `partial`. Если распознаватель
  /// исправит уже отправленное слово, общий префикс оборвётся внутри него и
  /// модель получит фрагмент («у» после «мир»). Чем раньше сегмент закрыт,
  /// тем меньше таких правок; отдельного протокола для исправлений нет.
  String _tailAfter(String prefix, String text) {
    final full = text.trim();
    if (full.isEmpty) return '';
    final base = prefix.trim();
    if (base.isEmpty) return full;
    var index = 0;
    final max = base.length < full.length ? base.length : full.length;
    while (index < max && base.codeUnitAt(index) == full.codeUnitAt(index)) {
      index++;
    }
    if (index == 0) return full;
    return String.fromCharCodes(full.codeUnits, index).trim();
  }

  /// Склеивает части сегмента через пробел, не оставляя двойных пробелов.
  String _joinText(String left, String right) {
    final first = left.trim();
    final second = right.trim();
    if (first.isEmpty) return second;
    if (second.isEmpty) return first;
    return '$first $second';
  }

  /// Отменяет запись без расшифровки.
  Future<void> cancel() async {
    _debug('cancel', 'recording cancelled');
    _generation++;
    _editGeneration++;
    _blockTokens.clear();
    _blockTail = Future<void>.value();
    _timer?.cancel();
    _timer = null;
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _streamText = '';
    _sentText = '';
    _heardSpeech = false;
    _target = null;
    await _cleanup();
    if (isClosed) return;
    emit(
      state.copyWith(
        phase: DictationPhase.idle,
        partialText: '',
        clearProblem: true,
        clearCompletedText: true,
        processingBlock: false,
        pendingBlocks: 0,
        processingText: '',
      ),
    );
  }

  /// Забирает готовый текст и способ его применения. Повторный вызов — null.
  ///
  /// [target] — чат, в чьё поле экран собирается применить результат. Если
  /// диктовка шла в другом чате, результат не отдаётся: он относится к
  /// прежнему черновику. Запись при этом отменяется.
  ({String text, bool replaceDraft})? takeCompletion({String? target}) {
    final text = state.completedText;
    if (text == null) return null;
    if (target != null && _target != null && target != _target) {
      unawaited(cancel());
      return null;
    }
    final replaceDraft = state.completedReplacesDraft;
    emit(state.copyWith(clearCompletedText: true));
    return (text: text, replaceDraft: replaceDraft);
  }

  /// Забирает готовый текст. Повторный вызов вернёт null.
  String? takeCompletedText({String? target}) =>
      takeCompletion(target: target)?.text;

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
          _heardSpeech = true;
          if (_smartEditingActive) {
            _streamText = event.text;
            final delta = _tailAfter(_sentText, _streamText);
            _debug(
              'partial',
              'len=${event.text.length} delta="${_preview(delta)}"',
            );
            emit(state.copyWith(partialText: delta));
            if (delta.isNotEmpty) _restartPauseTimer();
          } else {
            _debug('partial', 'len=${event.text.length}');
            emit(state.copyWith(partialText: event.text));
          }
        }
      case SpeechStreamEventType.segmentFinal:
        if (state.phase == DictationPhase.recording &&
            _smartEditingActive &&
            event.text.trim().isNotEmpty) {
          _heardSpeech = true;
          final segment = event.text.trim();
          // Новый worker присылает partial перед segment, поэтому обычно
          // текст уже накоплен. Старый демон присылает только partial.
          if (_streamText.isEmpty) {
            _streamText = segment;
          } else if (!_streamText.trim().endsWith(segment)) {
            _streamText = _joinText(_streamText, segment);
          }
          _debug('segment', '"${_preview(segment)}"');
          emit(state.copyWith(partialText: _tailAfter(_sentText, _streamText)));
          // Endpoint уже означает паузу в речи. Не ждём дополнительный
          // таймер: каждая тишина — отдельная порция, как и ожидает
          // пользователь. Таймер остаётся только запасным путём для старого
          // демона, который присылает лишь накопленный partial.
          _pauseTimer?.cancel();
          _pauseTimer = null;
          _flushDelta();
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

  /// Останавливает запись из-за ошибки редактора.
  ///
  /// Ошибка в середине hands-free не должна оставлять микрофон открытым:
  /// фаза переходит в idle, кнопки «стоп» и отмены пропадают из интерфейса,
  /// а звук продолжает записываться. Номер записи растёт, чтобы `finish()`,
  /// если он уже начался, не продолжил обработку остановленной сессии.
  Future<void> _failEdit(DictationProblem problem) async {
    _generation++;
    _timer?.cancel();
    _timer = null;
    await _cleanup();
    _fail(problem);
  }

  Future<void> _cleanup() async {
    _pauseTimer?.cancel();
    _pauseTimer = null;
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
    final suffix = detail == null ? '' : ': ${_preview(detail)}';
    _debug('fail', '${problem.name}$suffix');
    _pauseTimer?.cancel();
    _pauseTimer = null;
    _editGeneration++;
    _target = null;
    _blockTokens.clear();
    _blockTail = Future<void>.value();
    emit(
      state.copyWith(
        phase: DictationPhase.idle,
        problem: problem,
        errorDetail: detail,
        partialText: '',
        processingBlock: false,
        pendingBlocks: 0,
        processingText: '',
      ),
    );
  }

  @override
  Future<void> close() async {
    _closing = true;
    _generation++;
    _editGeneration++;
    _blockTokens.clear();
    _blockTail = Future<void>.value();
    _timer?.cancel();
    _pauseTimer?.cancel();
    _poll?.cancel();
    await _monitorSub.cancel();
    await _cleanup();
    return super.close();
  }
}
