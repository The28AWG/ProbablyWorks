import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/host/host_terminal.dart';

/// Всё, что нужно терминалу шага: живой PTY, текущий lease и действия.
///
/// Один объект вместо набора параметров: иначе `terminalFor` в ленте пришлось
/// бы протаскивать через каждый виджет отдельными полями.
final class RunTerminalBinding {
  const RunTerminalBinding({
    required this.terminal,
    this.control,
    this.onTakeControl,
    this.onRequestControl,
    this.onReleaseControl,
  });

  /// Живой терминал запуска.
  final HostTerminal terminal;

  /// Снимок lease. `null` — локальный встроенный запуск: управление у этого
  /// окна, отдельный запрос не нужен.
  final RunControlState? control;

  /// Взять свободный терминал.
  final void Function()? onTakeControl;

  /// Попросить управление у текущего владельца.
  final void Function()? onRequestControl;

  /// Отпустить управление или передать его ожидающему экрану.
  final void Function({required bool handoffToRequester})? onReleaseControl;
}
