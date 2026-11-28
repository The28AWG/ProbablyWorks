import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Список профилей и их статусы для rail и настроек. Активный профиль — в маршруте.
class ProfilesState extends Equatable {
  const ProfilesState({
    required this.profiles,
    required this.statuses,
    this.paired = const {},
    this.trustable = const {},
    this.degraded = const {},
  });

  final List<AgentProfile> profiles;
  final Map<String, AgentStatus> statuses;

  /// Сопряжено ли представление, с которого открыт профиль.
  final Map<String, bool> paired;

  /// Поддерживает ли профиль сопряжение и восстановление доступа.
  final Map<String, bool> trustable;

  /// Требование включено, но на агенте не осталось доверенных устройств.
  ///
  /// Тогда подключиться можно только ключом восстановления, и карточка
  /// профиля должна сказать это вместо сухого «офлайн».
  final Map<String, bool> degraded;

  @override
  List<Object?> get props => [profiles, statuses, paired, trustable, degraded];
}

class ProfilesCubit extends Cubit<ProfilesState> {
  ProfilesCubit(this._service)
    : super(
        ProfilesState(
          profiles: _service.profiles,
          statuses: {
            for (final profile in _service.profiles)
              profile.id: _service.statusFor(profile),
          },
          paired: {
            for (final profile in _service.profiles)
              profile.id: _service.isDevicePaired(profile),
          },
          trustable: {
            for (final profile in _service.profiles)
              profile.id: _service.trustApiFor(profile) != null,
          },
          degraded: {
            for (final profile in _service.profiles)
              profile.id: _service.isTrustDegraded(profile),
          },
        ),
      ) {
    _serviceSub = _service.changes.listen((_) => _sync());
    _bindStatuses();
  }

  final ProfileService _service;
  late final StreamSubscription<void> _serviceSub;
  final _statusSubs = <String, StreamSubscription<AgentStatus>>{};
  final _trustSubs = <String, StreamSubscription<DeviceTrustState>>{};

  Future<AgentProfile> addRemote({
    required String name,
    required Uri baseUri,
    required String token,
  }) => _service.addRemote(name: name, baseUri: baseUri, token: token);

  /// Вводит код сопряжения для уже добавленного профиля.
  Future<void> pairDevice(String id, String code) =>
      _service.pairDevice(id, code);

  /// Снимает требование сопряжения ключом восстановления.
  Future<void> recoverTrust(String id, String recoveryKey) =>
      _service.recoverTrust(id, recoveryKey);

  Future<void> updateRemote(
    String id, {
    required String name,
    required Uri baseUri,
    String? token,
  }) => _service.updateRemote(id, name: name, baseUri: baseUri, token: token);

  Future<void> removeRemote(String id) => _service.removeRemote(id);

  void _sync() {
    emit(
      ProfilesState(
        profiles: _service.profiles,
        statuses: {
          for (final profile in _service.profiles)
            profile.id: _service.statusFor(profile),
        },
        paired: {
          for (final profile in _service.profiles)
            profile.id: _service.isDevicePaired(profile),
        },
        trustable: {
          for (final profile in _service.profiles)
            profile.id: _service.trustApiFor(profile) != null,
        },
        degraded: {
          for (final profile in _service.profiles)
            profile.id: _service.isTrustDegraded(profile),
        },
      ),
    );
    _bindStatuses();
  }

  void _bindStatuses() {
    for (final sub in _statusSubs.values) {
      unawaited(sub.cancel());
    }
    _statusSubs.clear();
    for (final sub in _trustSubs.values) {
      unawaited(sub.cancel());
    }
    _trustSubs.clear();
    for (final profile in _service.profiles) {
      _statusSubs[profile.id] = _service
          .statusChangesFor(profile)
          .listen((status) => _setStatus(profile.id, status));
      final trust = _service.trustApiFor(profile);
      if (trust == null) continue;
      _trustSubs[profile.id] = trust.trustChanges.listen(
        (value) => _setTrust(profile.id, value),
      );
    }
  }

  void _setStatus(String id, AgentStatus status) {
    if (isClosed) return;
    emit(
      ProfilesState(
        profiles: state.profiles,
        statuses: {...state.statuses, id: status},
        paired: state.paired,
        trustable: state.trustable,
        degraded: state.degraded,
      ),
    );
  }

  /// Применяет изменение доверия профиля: сопряжённость и режим восстановления.
  void _setTrust(String id, DeviceTrustState value) {
    final degraded = value.required && value.degraded;
    if (isClosed ||
        (state.paired[id] == value.devicePaired &&
            state.degraded[id] == degraded)) {
      return;
    }
    emit(
      ProfilesState(
        profiles: state.profiles,
        statuses: state.statuses,
        paired: {...state.paired, id: value.devicePaired},
        trustable: state.trustable,
        degraded: {...state.degraded, id: degraded},
      ),
    );
  }

  @override
  Future<void> close() async {
    await _serviceSub.cancel();
    for (final sub in _statusSubs.values) {
      await sub.cancel();
    }
    for (final sub in _trustSubs.values) {
      await sub.cancel();
    }
    return super.close();
  }
}
