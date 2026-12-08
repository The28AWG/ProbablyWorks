import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/attention_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';

/// Снимок агента и журнал отмены действий.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class AgentRoutes {
  AgentRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Пульт агента: активные ходы, очередь и решения по всем чатам.
  ///
  /// Отдельный маршрут, а не поле в `GET /chats`: старому клиенту не нужны
  /// живые инструменты и расход, а новому экрану — перечитывать весь список
  /// чатов ради одной строки.
  Future<void> routeAgent(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 &&
        rest.first == 'overview' &&
        request.method == 'GET') {
      final snapshot = await kernel.kRequireAgentOverviewApi().agentOverview();
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        agentOverviewJson(snapshot),
      );
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown agent endpoint',
    );
  }

  /// Короткий журнал отмен.
  ///
  /// `GET /actions` отдаёт только действия, которые ещё можно отменить.
  /// `POST /actions/{id}/undo` применяет снимок и отвечает свежим списком:
  /// окно на другом устройстве сразу убирает действие, не дожидаясь SSE.
  Future<void> routeActions(HttpRequest request, List<String> rest) async {
    final api = kernel.kRequireUndoApi();
    if (rest.isEmpty && request.method == 'GET') {
      final actions = await api.pendingUndoActions();
      return kernel.kJson(request.response, HttpStatus.ok, {
        'windowSeconds': actionUndoWindow.inSeconds,
        'actions': [for (final action in actions) undoJson(action)],
      });
    }
    if (rest.length == 2 && rest[1] == 'undo' && request.method == 'POST') {
      // Следящий экран — наблюдение, а не второй пульт: отмена меняет общий
      // объект так же, как удаление или правка.
      kernel.kRequireNotFollowing(kernel.kRequestSession(request));
      await api.undoAction(rest.first, origin: kernel.kActionOrigin(request));
      final actions = await api.pendingUndoActions();
      return kernel.kJson(request.response, HttpStatus.ok, {
        'windowSeconds': actionUndoWindow.inSeconds,
        'actions': [for (final action in actions) undoJson(action)],
      });
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown action endpoint',
    );
  }
}
