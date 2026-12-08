part of '../remote_agent_api.dart';

final class _RemoteProjects implements ProjectsStore {
  _RemoteProjects(this._api);

  final RemoteAgentApi _api;

  @override
  Future<Chat> attach(Chat chat) => Future.value(chat);

  @override
  String? configuredWorkspace(Host host) => host.defaultWorkspace;

  @override
  Future<Chat> relocate(
    Chat chat, {
    String? hostId,
    String? workspace,
    bool workspaceSpecified = false,
  }) async {
    if (hostId != null && hostId != chat.hostId) {
      // Смена хоста для удалённого профиля — это не PATCH метаданных, а
      // перенос рабочей папки. Старый демон такого маршрута не знает:
      // оставляем прежнее поведение, чтобы не показывать ложную ошибку.
      if (!_api.supportsHostHandoff) return chat;
      Future<Chat> send(int? revision) async {
        final result = await _api.handoffHost(
          chat.id,
          targetHostId: hostId,
          targetWorkspace: workspaceSpecified ? workspace : null,
          expectedRevision: revision,
        );
        return result.chat;
      }

      try {
        return await send(chat.revision);
      } on AgentApiException catch (error) {
        if (error.code != 'chat_conflict') rethrow;
        final fresh = await _api.chat(chat.id);
        if (fresh == null) rethrow;
        return send(fresh.revision);
      }
    }
    if (!workspaceSpecified) return chat;
    Future<Chat> send(int? revision) => _api.chatStore.updateChat(
      chat.id,
      workspace: workspace,
      workspaceSpecified: true,
      expectedRevision: revision,
    );
    try {
      return await send(chat.revision);
    } on AgentApiException catch (error) {
      if (error.code != 'chat_conflict') rethrow;
      final fresh = await _api.chat(chat.id);
      if (fresh == null) rethrow;
      return send(fresh.revision);
    }
  }

  @override
  Future<void> trustWorkspace(String projectId) => Future<void>.value();

  @override
  Future<Project?> find({
    required String hostId,
    required String workspace,
  }) async {
    final query = Uri(
      queryParameters: {'hostId': hostId, 'workspace': workspace},
    ).query;
    final json = await _api._get('/projects/lookup?$query');
    final project = json['project'];
    return project is Map ? _project(Map<String, dynamic>.from(project)) : null;
  }

  @override
  Future<List<WorkspaceEntry>> searchMentions(
    String projectId,
    String query,
  ) async {
    final suffix = Uri(queryParameters: {'q': query}).query;
    final json = await _api._get('/projects/$projectId/mentions?$suffix');
    return [
      for (final item in (json['entries'] as List? ?? const []))
        if (item is Map)
          WorkspaceEntry.fromJson(Map<String, dynamic>.from(item)),
    ];
  }
}

final class _RemoteProjectStore implements ProjectStore {
  _RemoteProjectStore(this._api);

  final RemoteAgentApi _api;

  @override
  Future<Project?> forChat(String chatId) async {
    await _api._loadChatState(chatId);
    return _api._projectsByChat[chatId];
  }

  @override
  Future<Project?> byId(String id) => Future<Project?>.value();
}
