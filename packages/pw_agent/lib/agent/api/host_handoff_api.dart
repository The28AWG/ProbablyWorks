import 'package:pw_agent/agent/domain/host_handoff.dart';

/// Перенос чата на другой Host вместе с рабочей папкой.
///
/// Отдельный необязательный контракт, как [SideChatsApi]: старый демон не
/// знает маршрутов `/chats/{id}/host-handoff`, и экран просто не показывает
/// действие. Это не передача управления между экранами: тот же журнал чата
/// продолжается в другой точке исполнения.
abstract interface class HostHandoffApi {
  /// Умеет ли подключённый сервер переносить чат между хостами.
  bool get supportsHostHandoff;

  /// Проверяет будущий перенос и возвращает снимок с препятствием, если оно есть.
  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  });

  /// Выполняет перенос. Ошибки приходят как [AgentApiException] с кодом
  /// `workspace_*`, `chat_running` или `chat_conflict`.
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  });
}
