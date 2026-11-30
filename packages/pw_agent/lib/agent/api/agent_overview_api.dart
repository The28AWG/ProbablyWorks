import 'package:pw_agent/agent/domain/agent_overview.dart';

/// Пульт агента: сводка активных ходов, очередей и решений.
///
/// Отдельный интерфейс, а не расширение [AgentApi]: старые клиенты и
/// тестовые реализации не должны ломаться из-за нового экрана. Встроенный
/// агент собирает снимок из живых сессий и базы, удалённый — поверх
/// `GET /agent/overview` и SSE `agentOverviewChanged`.
abstract interface class AgentOverviewApi {
  /// Полный снимок пульта.
  Future<AgentOverview> agentOverview();

  /// Снимки, которые приходят без запроса: ход, очередь, инструмент или
  /// решение изменились.
  Stream<AgentOverview> get agentOverviewChanges;
}
