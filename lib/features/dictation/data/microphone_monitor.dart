/// Наблюдение за микрофоном: разрешение, устройства и их исчезновение.
///
/// Ни `record`, ни браузер не присылают событие «микрофон отключили» на всех
/// платформах. Поэтому состояние проверяется при старте, при возврате окна и
/// периодически, пока приложение активно. Изменение уходит в манифест
/// возможностей и в интерфейс диктовки.
library;

import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter/widgets.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';

/// Текущее состояние микрофона на устройстве.
class MicrophoneState extends Equatable {
  const MicrophoneState({
    this.permission = false,
    this.devices = const [],
    this.checking = false,
    this.error,
  });

  final bool permission;
  final List<MicrophoneDevice> devices;
  final bool checking;
  final String? error;

  /// Можно ли начинать диктовку.
  bool get available => permission && devices.isNotEmpty && error == null;

  String? get preferredLabel => devices.isEmpty ? null : devices.first.label;

  MicrophoneState copyWith({
    bool? permission,
    List<MicrophoneDevice>? devices,
    bool? checking,
    String? error,
    bool clearError = false,
  }) => MicrophoneState(
    permission: permission ?? this.permission,
    devices: devices ?? this.devices,
    checking: checking ?? this.checking,
    error: clearError ? null : (error ?? this.error),
  );

  @override
  List<Object?> get props => [permission, devices, checking, error];
}

/// Периодически проверяет микрофон и сообщает об изменениях.
class MicrophoneMonitor extends WidgetsBindingObserver {
  MicrophoneMonitor(this._recorder);

  final MicrophoneRecorder _recorder;
  final _changes = StreamController<MicrophoneState>.broadcast();

  MicrophoneState _state = const MicrophoneState();
  Timer? _timer;
  Future<void>? _refreshInFlight;
  var _started = false;

  MicrophoneState get state => _state;

  Stream<MicrophoneState> get changes => _changes.stream;

  /// Подписывается на жизненный цикл и делает первую проверку.
  Future<void> start() async {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addObserver(this);
    await refresh();
    _startTimer();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(refresh());
      _startTimer();
    } else {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _startTimer() {
    _timer ??= Timer.periodic(
      const Duration(seconds: 4),
      (_) => unawaited(refresh()),
    );
  }

  /// Перечитывает разрешение и список устройств.
  Future<void> refresh() {
    final existing = _refreshInFlight;
    if (existing != null) return existing;
    return _refreshInFlight = _refresh();
  }

  Future<void> _refresh() async {
    try {
      final permission = await _recorder.hasPermission(request: false);
      // Без разрешения не перечисляем устройства: на web это вызывает
      // getUserMedia и показывает запрос до действия пользователя.
      final devices = permission
          ? await _recorder.inputDevices()
          : const <MicrophoneDevice>[];
      _emit(
        MicrophoneState(
          permission: permission,
          devices: devices,
          checking: false,
        ),
      );
    } on Object catch (error) {
      _emit(
        _state.copyWith(
          permission: false,
          devices: const [],
          checking: false,
          error: '$error',
        ),
      );
    } finally {
      _refreshInFlight = null;
    }
  }

  /// Запрашивает доступ. Возвращает итоговое состояние.
  Future<MicrophoneState> requestPermission() async {
    try {
      await _recorder.hasPermission(request: true);
    } on Object catch (error) {
      _emit(
        _state.copyWith(
          permission: false,
          devices: const [],
          checking: false,
          error: '$error',
        ),
      );
      return _state;
    }
    await refresh();
    return _state;
  }

  void _emit(MicrophoneState next) {
    if (next == _state) return;
    _state = next;
    if (!_changes.isClosed) _changes.add(next);
  }

  Future<void> dispose() async {
    _timer?.cancel();
    _timer = null;
    if (_started) {
      WidgetsBinding.instance.removeObserver(this);
      _started = false;
    }
    await _changes.close();
  }
}
