import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/util/workspace_path.dart';
import 'package:pw_agent/host/host_capture.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/host_runtime_factory.dart';

/// Чтение каталогов Host для файлового менеджера.
///
/// Клиент передаёт только путь. Глубину, канонизацию и таймаут выбирает агент:
/// один запрос читает ровно один уровень и не может заставить Host обойти всё
/// дерево. Размер одного списка ограничен только таймаутом [timeout]: очень
/// большой каталог не отдастся частично, интерфейс получит `host_timeout`.
/// Произвольный путь разрешён осознанно: файловый менеджер показывает весь
/// Host, а не только текущую папку чата.
@lazySingleton
class HostDirectoryService {
  HostDirectoryService(this._hosts, this._runtimes);

  final HostRepository _hosts;
  final HostRuntimeFactory _runtimes;

  /// Один каталог читается быстро. Таймаут защищает интерфейс от зависшего
  /// SSH-соединения; длинные обходы здесь не выполняются.
  static const timeout = Duration(seconds: 12);

  /// Читает каталог [hostId]. [path] null или пустой — папка хоста по
  /// умолчанию, а если её нет — домашний каталог.
  ///
  /// Путь канонизируется силами Host, поэтому `~`, относительный путь и
  /// симлинк превращаются в абсолютный путь до чтения списка. Ошибки
  /// возвращаются кодами [AgentApiException], пригодными для интерфейса:
  /// `permission_denied`, `path_not_found`, `not_a_directory`, `host_unavailable`,
  /// `host_timeout`, `browse_failed`.
  Future<HostDirectory> browse(String hostId, {String? path}) async {
    final host = await _hosts.byId(hostId);
    if (host == null) {
      throw const AgentApiException(404, 'host_not_found', 'host not found');
    }
    final initial = _initialPath(host, path);
    final runtime = _runtimes.forHost(host);
    try {
      final canonical = await captureOp(
        runtime,
        CanonicalPathOp(initial),
        timeout: timeout,
      );
      if (canonical.connectionLost) throw _unavailable();
      final requested = canonical.ok && canonical.stdout.trim().isNotEmpty
          ? canonical.stdout.trim()
          : initial;
      final run = await captureOp(
        runtime,
        BrowseDirOp(requested),
        timeout: timeout,
      );
      if (run.connectionLost) throw _unavailable();
      if (!run.ok) throw _failure(run);
      return HostDirectory.fromWire(
        run.stdout,
        windows: host.os == HostOs.windows,
      );
    } on AgentApiException {
      rethrow;
    } on HostFailure catch (_, stack) {
      Error.throwWithStackTrace(_unavailable(), stack);
    }
  }

  /// Начальный путь: явный путь, папка хоста, затем дом. Дом не подставляется
  /// в проект, но файловому менеджеру нужно с чего-то начинать.
  String _initialPath(Host host, String? path) {
    final explicit = path?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return configuredHostWorkspace(host) ?? '~';
  }

  /// Ошибка чтения каталога. Маркеры `PW_BROWSE:` ставит сам Host, поэтому
  /// язык сообщений `cd` или `Get-ChildItem` на разбор не влияет.
  AgentApiException _failure(CapturedRun run) {
    final stderr = run.stderr;
    if (run.exitCode == null) {
      // Запуск не состоялся: `captureOp` теряет причину сбоя запуска, но
      // оставляет пустой stderr. Таймаут всегда пишет `timed out`, поэтому
      // пустой stderr означает недоступный хост, а не медленный.
      return stderr.trim().isEmpty
          ? _unavailable()
          : const AgentApiException(
              504,
              'host_timeout',
              'host did not answer in time',
            );
    }
    if (stderr.contains('PW_BROWSE:permission_denied')) {
      return const AgentApiException(
        403,
        'permission_denied',
        'permission denied',
      );
    }
    if (stderr.contains('PW_BROWSE:not_found')) {
      return const AgentApiException(
        404,
        'path_not_found',
        'directory not found',
      );
    }
    if (stderr.contains('PW_BROWSE:not_a_directory')) {
      return const AgentApiException(
        400,
        'not_a_directory',
        'path is not a directory',
      );
    }
    return AgentApiException(
      502,
      'browse_failed',
      stderr.trim().isEmpty ? 'cannot read directory' : stderr.trim(),
    );
  }

  static AgentApiException _unavailable() =>
      const AgentApiException(503, 'host_unavailable', 'host is unavailable');
}
