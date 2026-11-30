import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Завершившийся ход, который доска состояния помнит локально.
///
/// Пульт агента показывает только живое состояние, поэтому «последние
/// завершения» собирает сам монитор: он запоминает чат, который был активен и
/// исчез из снимка. Это не журнал на сервере и не история на других
/// устройствах — доска состояния не должна обрастать собственной таблицей.
final class MonitorCompletion extends Equatable {
  const MonitorCompletion({
    required this.chatId,
    required this.title,
    required this.at,
  });

  final String chatId;
  final String title;
  final DateTime at;

  @override
  List<Object?> get props => [chatId, title, at];
}

/// Состояние доски состояния.
final class MonitorState extends Equatable {
  const MonitorState({
    this.overview = AgentOverview.empty,
    this.status = AgentStatus.connecting,
    this.loading = true,
    this.supported = true,
    this.error,
    this.recent = const [],
  });

  /// Последний снимок пульта. Доска не собирает состояние из событий сама:
  /// сервер уже отдаёт единый снимок для всех устройств.
  final AgentOverview overview;

  final AgentStatus status;

  /// Первый снимок ещё не пришёл.
  final bool loading;

  /// Сервер понял режим монитора. Старый демон оставляет обычный экран,
  /// поэтому доска показывает пояснение вместо ложного «только чтение».
  final bool supported;

  /// Ошибка последнего чтения. Уже показанный снимок остаётся на экране.
  final String? error;

  /// Недавно завершившиеся ходы, самые свежие сверху.
  final List<MonitorCompletion> recent;

  MonitorState copyWith({
    AgentOverview? overview,
    AgentStatus? status,
    bool? loading,
    bool? supported,
    String? error,
    bool clearError = false,
    List<MonitorCompletion>? recent,
  }) => MonitorState(
    overview: overview ?? this.overview,
    status: status ?? this.status,
    loading: loading ?? this.loading,
    supported: supported ?? this.supported,
    error: clearError ? null : (error ?? this.error),
    recent: recent ?? this.recent,
  );

  @override
  List<Object?> get props => [
    overview,
    status,
    loading,
    supported,
    error,
    recent,
  ];
}

/// Читает пульт агента для доски состояния.
///
/// Кубит не выполняет действий: у монитора нет права записи, а кнопки
/// остановки и паузы остаются на обычном экране. Он только перечитывает
/// снимок, следит за связью и запоминает завершения.
class MonitorCubit extends Cubit<MonitorState> {
  MonitorCubit(
    this._overviewApi,
    this._supportsMonitor,
    this._onClose, {
    required Stream<AgentStatus> statusChanges,
    required AgentStatus status,
    Stream<void>? reconnects,
    Stream<void>? resumes,
  }) : super(MonitorState(status: status)) {
    _changesSub = _overviewApi.agentOverviewChanges.listen(_onSnapshot);
    _statusSub = statusChanges.listen(_onStatus);
    _reconnectSub = reconnects?.listen((_) => unawaited(refresh(force: true)));
    // Снимок пульта не журналируется для повтора: после продолжения потока
    // его нужно перечитать, иначе доска останется на старом состоянии.
    _resumeSub = resumes?.listen((_) => unawaited(refresh(force: true)));
    unawaited(refresh(force: true));
  }

  final AgentOverviewApi _overviewApi;
  final bool Function() _supportsMonitor;
  final Future<void> Function()? _onClose;

  StreamSubscription<AgentOverview>? _changesSub;
  StreamSubscription<AgentStatus>? _statusSub;
  StreamSubscription<void>? _reconnectSub;
  StreamSubscription<void>? _resumeSub;

  /// Сколько завершений доска помнит. Пяти достаточно для «что произошло
  /// недавно», а длинная история превратила бы монитор во второй список чатов.
  static const maxRecent = 5;

  void _onStatus(AgentStatus status) {
    if (isClosed) return;
    emit(state.copyWith(status: status));
    if (status == AgentStatus.online) unawaited(refresh(force: true));
  }

  /// Применяет снимок и отмечает исчезнувшие активные чаты как завершённые.
  ///
  /// Сравнение идёт по id, а не по ревизии: сервер мог убрать чат из снимка
  /// между двумя событиями, и именно это и есть завершение.
  void _onSnapshot(AgentOverview snapshot, {bool force = false}) {
    if (isClosed) return;
    if (!force && snapshot.revision < state.overview.revision) return;
    final activeIds = {for (final item in snapshot.items) item.chatId};
    // Принудительное перечитывание после перезапуска сервера не считается
    // завершением: старый снимок исчез целиком, и записывать все его чаты в
    // «недавно завершились» было бы ложью.
    final ended = <MonitorCompletion>[
      if (!force)
        for (final item in state.overview.items)
          if (!activeIds.contains(item.chatId) &&
              (item.running ||
                  item.paused ||
                  item.pendingDecisions > 0 ||
                  item.activeTool != null))
            MonitorCompletion(
              chatId: item.chatId,
              title: item.title,
              at: DateTime.now(),
            ),
    ];
    final recent = _mergeRecent(ended);
    emit(
      state.copyWith(
        overview: snapshot,
        loading: false,
        supported: _supportsMonitor(),
        clearError: true,
        recent: recent,
      ),
    );
  }

  /// Добавляет новые завершения в начало, убирает повторы и ограничивает
  /// длину. Повтор по id нужен, если чат исчез, вернулся и снова завершился.
  List<MonitorCompletion> _mergeRecent(List<MonitorCompletion> ended) {
    if (ended.isEmpty) return state.recent;
    final byChat = <String, MonitorCompletion>{
      for (final completion in ended) completion.chatId: completion,
      for (final completion in state.recent)
        if (!ended.any((item) => item.chatId == completion.chatId))
          completion.chatId: completion,
    };
    final merged = byChat.values.toList()..sort((a, b) => b.at.compareTo(a.at));
    return merged.take(maxRecent).toList();
  }

  /// Перечитывает снимок. [force] нужен после перезапуска сервера: его
  /// ревизия начинается заново и может быть меньше прежней.
  Future<void> refresh({bool force = false}) async {
    if (isClosed) return;
    if (state.overview.items.isEmpty && !state.loading) {
      emit(state.copyWith(loading: true, clearError: true));
    }
    final baseline = state.overview.revision;
    try {
      final snapshot = await _overviewApi.agentOverview();
      if (isClosed) return;
      // Рукопожатие могло не состояться: старый сервер не присылает
      // `supportsMonitor`, и тогда доска не должна выглядеть рабочей.
      if (!_supportsMonitor()) {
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
      _onSnapshot(
        snapshot,
        force: force && state.overview.revision == baseline,
      );
    } on AgentApiException catch (error) {
      if (isClosed) return;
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

  @override
  Future<void> close() async {
    await _changesSub?.cancel();
    await _statusSub?.cancel();
    await _reconnectSub?.cancel();
    await _resumeSub?.cancel();
    // Монитор владеет отдельным клиентом: закрытие страницы должно закрыть
    // его сессию, иначе доска останется в списке устройств до TTL. Ошибка
    // закрытия клиента не должна оставить кубит открытым.
    try {
      await _onClose?.call();
    } on Object catch (error) {
      // Сеть уже недоступна или клиент закрыт: сессия истечёт по TTL.
      AppLog.root.fine('monitor client close failed: $error');
    }
    return super.close();
  }
}
