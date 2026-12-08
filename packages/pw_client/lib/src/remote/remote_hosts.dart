part of '../remote_agent_api.dart';

final class _RemoteHosts implements HostStore {
  _RemoteHosts(this._api);

  final RemoteAgentApi _api;

  @override
  Future<List<Host>> all() async {
    try {
      return await _api.hosts();
    } on Object {
      return const [];
    }
  }

  @override
  Stream<List<Host>> watchAll() => _api.watchHosts();
}
