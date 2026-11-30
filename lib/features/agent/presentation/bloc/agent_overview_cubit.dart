import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';

/// Состояние пульта агента.
///
/// [overview] — последний снимок сервера, а не собранная на клиенте копия:
/// поэтому телефон и десктоп показывают одинаковые очереди и решения.
class AgentOverviewState extends Equatable {
  const AgentOverviewState({
    this.overview = AgentOverview.empty,
    this.loading = false,
    this.error,
    this.supported = true,
  });

  final AgentOverview overview;

  /// Первый снимок ещё не пришёл. Пустой список до него не показывается.
  final bool loading;

  /// Ошибка последнего чтения. Снимок, если он уже был, остаётся на экране.
  final String? error;

  /// Поддерживает ли подключённый агент пульт.
  final bool supported;

  AgentOverviewState copyWith({
    AgentOverview? overview,
    bool? loading,
    String? error,
    bool clearError = false,
    bool? supported,
  }) => AgentOverviewState(
    overview: overview ?? this.overview,
    loading: loading ?? this.loading,
    error: clearError ? null : (error ?? this.error),
    supported: supported ?? this.supported,
  );

  @override
  List<Object?> get props => [overview, loading, error, supported];
}

/// Читает пульт агента и выполняет действия строки.
///
/// Действия идут через тот же [AgentApi], что и открытый чат: остановка и
/// пауза проверяют актуальность на сервере, а не меняют локальную копию.
class AgentOverviewCubit extends Cubit<AgentOverviewState> {
  AgentOverviewCubit(this._api, this._chatApi)
    : super(const AgentOverviewState()) {
    final Object api = _api;
    _overviewApi = api is AgentOverviewApi ? api : null;
    if (_overviewApi == null) {
      emit(state.copyWith(supported: false));
      return;
    }
    _changesSub = _overviewApi!.agentOverviewChanges.listen(_onSnapshot);
    final reconnect = api is ChatReconnectApi ? api : null;
    _reconnectSub = reconnect?.reconnects.listen((_) {
      unawaited(refresh(force: true));
    });
    // Снимок пульта не журналируется для повтора: даже лёгкое продолжение
    // потока могло не принести его изменений, поэтому перечитываем.
    _resumeSub = reconnect?.resumes.listen((_) {
      unawaited(refresh(force: true));
    });
    _statusSub = _api.statusChanges.listen((status) {
      if (status == AgentStatus.online) unawaited(refresh(force: true));
    });
    unawaited(refresh(force: true));
  }

  final AgentApi _api;
  final ChatApi? _chatApi;
  AgentOverviewApi? _overviewApi;
  StreamSubscription<AgentOverview>? _changesSub;
  StreamSubscription<void>? _reconnectSub;
  StreamSubscription<void>? _resumeSub;
  StreamSubscription<AgentStatus>? _statusSub;

  /// Применяет снимок с сервера. Устаревшая ревизия не возвращает уже
  /// закрытую карточку, если HTTP-ответ пришёл после SSE.
  void _onSnapshot(AgentOverview snapshot, {bool force = false}) {
    if (isClosed) return;
    if (!force && snapshot.revision < state.overview.revision) return;
    emit(
      state.copyWith(
        overview: snapshot,
        loading: false,
        clearError: true,
        supported: true,
      ),
    );
  }

  /// Перечитывает снимок. [force] нужен после перезапуска сервера: его
  /// ревизия начинается заново и может быть меньше прежней.
  Future<void> refresh({bool force = false}) async {
    final api = _overviewApi;
    if (api == null || isClosed) return;
    if (state.overview.items.isEmpty && !state.loading) {
      emit(state.copyWith(loading: true, clearError: true));
    }
    // Ревизия до запроса: если за время ожидания SSE принёс более свежий
    // снимок, запоздавший ответ HTTP не должен откатить состояние.
    final baseline = state.overview.revision;
    try {
      final snapshot = await api.agentOverview();
      if (isClosed) return;
      _onSnapshot(
        snapshot,
        force: force && state.overview.revision == baseline,
      );
    } on AgentApiException catch (error) {
      if (isClosed) return;
      // Старый демон не знает маршрут. Это не временный сбой: экран
      // показывает пояснение вместо кнопки повтора, которая не сработает.
      if (error.status == 404 || error.code == 'not_supported') {
        emit(
          state.copyWith(
            overview: AgentOverview.empty,
            loading: false,
            supported: false,
            clearError: true,
          ),
        );
        return;
      }
      emit(state.copyWith(loading: false, error: '$error'));
    } on Object catch (error) {
      if (isClosed) return;
      emit(state.copyWith(loading: false, error: '$error'));
    }
  }

  Future<bool> stop(String chatId) => _action(() => _api.stop(chatId));

  Future<bool> pause(String chatId) => _action(() => _api.pause(chatId));

  /// Продолжает приостановленный ход без нового сообщения.
  Future<bool> resume(String chatId) {
    final api = _chatApi;
    if (api == null) return Future.value(false);
    return _action(api.session(chatId).continueAfterStepLimit);
  }

  Future<bool> _action(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> close() async {
    await _changesSub?.cancel();
    await _reconnectSub?.cancel();
    await _resumeSub?.cancel();
    await _statusSub?.cancel();
    return super.close();
  }
}
