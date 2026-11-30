import 'package:pw_agent/host/host_terminal.dart';

/// Доступ агента к живому PTY запуска.
///
/// Отдельный интерфейс, а не метод [AgentApi]: серверу нужен только терминал,
/// а тестовые реализации полного API не должны обрастать методами PTY.
abstract interface class RunTerminalApi {
  /// Терминал запуска [runId], если процесс ещё жив и запущен в PTY.
  ///
  /// [chatId] проверяется на стороне агента: id запуска глобальный, но
  /// клиент не должен получить терминал чужого чата по ошибке. `null` —
  /// запуск завершён, идёт без PTY или неизвестен.
  HostTerminal? terminalForRun(String chatId, String runId);
}
