part of '../remote_agent_api.dart';

/// Входящие, пауза уведомлений и журнал отмены.
///
/// Примесь не импортирует другие домены и ходит только в ядро транспорта.
mixin RemoteAttentionMethods on RemoteAgentCore {
  Future<AgentOverview> agentOverview() async {
    final json = await _get('/agent/overview');
    final snapshot = _agentOverviewFrom(json);
    // Ответ на запрос не рассылается в `agentOverviewChanges`: это не
    // push-событие, и подписчик не должен принимать свой же запрос за чужое
    // изменение. High-water ревизии всё равно поднимаем, чтобы запоздавшее
    // SSE-событие не перетерло уже прочитанный снимок.
    if (snapshot.revision >= _agentOverview.revision) {
      _agentOverview = snapshot;
    }
    return snapshot;
  }

  Stream<AgentOverview> get agentOverviewChanges =>
      _agentOverviewChanges.stream;

  Future<AttentionSnapshot> attention() async {
    final json = await _get('/attention');
    // Наличие поля, а не пустота списка: старый сервер его не присылает вовсе.
    _supportsSnooze = json.containsKey('snoozed');
    _supportsPause = json.containsKey('pause');
    final snapshot = _attentionSnapshotFrom(json);
    _applyAttention(snapshot);
    return snapshot;
  }

  bool get supportsSnooze => _supportsSnooze;

  Stream<AttentionSnapshot> get attentionChanges => _attentionChanges.stream;

  // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) async {
    // Origin подписывает сервер своей сессией: клиент не выбирает устройство.
    await _send('DELETE', '/attention/$chatId');
  }

  bool get supportsUndo => _supportsUndo;

  Future<List<ActionUndo>> pendingUndoActions() async {
    final json = await _get('/actions');
    final actions = RemoteAgentCore._undoActionsFrom(json);
    _applyUndoActions(actions);
    _supportsUndo = true;
    return actions;
  }

  Stream<List<ActionUndo>> get undoChanges => _undoChanges.stream;

  // ignore: avoid-unused-parameters, имя задано интерфейсом, этот транспорт его не читает
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    final json = await _send('POST', '/actions/$id/undo');
    _applyUndoActions(RemoteAgentCore._undoActionsFrom(json));
    _supportsUndo = true;
  }

  Future<AttentionDigest> attentionDigest() async {
    final json = await _get('/attention/digest');
    return _attentionDigestFrom(json);
  }

  Future<void> snoozeAttention(String chatId, DateTime until) async {
    try {
      await _send(
        'PUT',
        '/attention/$chatId/snooze',
        body: {'until': until.toUtc().toIso8601String()},
      );
      _supportsSnooze = true;
    } on AgentApiException catch (error) {
      // Сервер без маршрута: интерфейс должен убрать действие, а не повторять
      // заведомо неуспешный запрос.
      if (_isMissingSnoozeRoute(error)) _supportsSnooze = false;
      rethrow;
    }
  }

  Future<void> unsnoozeAttention(String chatId) async {
    try {
      await _send('DELETE', '/attention/$chatId/snooze');
      _supportsSnooze = true;
    } on AgentApiException catch (error) {
      if (_isMissingSnoozeRoute(error)) _supportsSnooze = false;
      rethrow;
    }
  }

  /// Ошибка означает, что подключённый сервер не знает маршрут напоминаний.
  ///
  /// `404 chat_not_found` сюда не входит: это ответ нового сервера на
  /// откладывание несуществующего чата, и он не должен скрывать действие.
  static bool _isMissingSnoozeRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  Stream<String> get attentionDue => _attentionDue.stream;

  Future<void> pauseNotifications(
    DateTime until, {
    NotificationPauseReason reason = NotificationPauseReason.focus,
  }) async {
    try {
      await _send(
        'PUT',
        '/attention/pause',
        body: {'until': until.toUtc().toIso8601String(), 'reason': reason.name},
      );
      _supportsPause = true;
    } on AgentApiException catch (error) {
      if (RemoteAgentCore._isMissingPauseRoute(error)) _supportsPause = false;
      rethrow;
    }
  }

  Future<void> resumeNotifications() async {
    try {
      await _send('DELETE', '/attention/pause');
      _supportsPause = true;
    } on AgentApiException catch (error) {
      if (RemoteAgentCore._isMissingPauseRoute(error)) _supportsPause = false;
      rethrow;
    }
  }
}
