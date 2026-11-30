import 'dart:async';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/workspace/workspace_copier.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/workspace_path.dart';
import 'package:pw_agent/host/host_runtime.dart';
import 'package:pw_agent/host/host_runtime_factory.dart';

/// Переносит чат на другой Host вместе с рабочей папкой.
///
/// Один демон управляет несколькими хостами (локальным, SSH и виртуальным),
/// поэтому перенос не требует второго агента: тот же журнал чата продолжается
/// в другой точке исполнения. История сообщений не копируется — она уже в
/// базе; переезжает рабочее дерево, а после успешного копирования чат и проект
/// переключаются на новый хост.
///
/// Сервис не проверяет, идёт ли ход: это делает вызывающий API, у которого
/// есть живое состояние сессии. Здесь только снимок, копирование и запись
/// новой пары «хост + папка».
@lazySingleton
class HostHandoffService {
  HostHandoffService(
    this._hosts,
    this._chats,
    this._projects,
    this._runtimes, [
    this._copier = const WorkspaceCopier(),
  ]);

  final HostRepository _hosts;
  final ChatRepository _chats;
  final ProjectLifecycleService _projects;
  final HostRuntimeFactory _runtimes;
  final WorkspaceCopier _copier;

  /// Проверяет будущий перенос без чтения файлов.
  ///
  /// Ошибки выбора хоста — обычные `AgentApiException`: неизвестный хост или
  /// чат не являются частью «предпросмотра». Конфликты рабочей папки
  /// возвращаются в [HostHandoffPreview.issue], чтобы интерфейс мог показать
  /// их рядом с полем пути и дать выбрать другую папку.
  Future<HostHandoffPreview> preview({
    required Chat chat,
    required String targetHostId,
    String? targetWorkspace,
  }) async {
    final sourceHost = await _host(chat.hostId);
    final targetHost = await _host(targetHostId);
    final sourceWorkspace = _explicitWorkspace(chat);
    if (sourceHost.id == targetHost.id) {
      return HostHandoffPreview(
        chatId: chat.id,
        sourceHostId: sourceHost.id,
        targetHostId: targetHost.id,
        sourceWorkspace: sourceWorkspace,
        targetWorkspace: null,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        workspaceTransfer: false,
        maxBytes: _copier.maxArchiveBytes,
        issue: HostHandoffIssue.sameHost,
      );
    }
    if (sourceWorkspace == null) {
      return HostHandoffPreview(
        chatId: chat.id,
        sourceHostId: sourceHost.id,
        targetHostId: targetHost.id,
        sourceWorkspace: null,
        targetWorkspace: null,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        workspaceTransfer: false,
        maxBytes: _copier.maxArchiveBytes,
      );
    }
    final targetPath = _targetWorkspace(
      sourceWorkspace: sourceWorkspace,
      targetHost: targetHost,
      requested: targetWorkspace,
    );
    final targetRuntime = _runtimes.forHost(targetHost);
    // Относительный путь отклоняем до раскрытия: иначе `../repo` стал бы
    // абсолютным и зависел бы от домашнего каталога процесса.
    if (isUnsafeWorkspaceTarget(
      targetPath,
      windows: targetHost.os == HostOs.windows,
    )) {
      return HostHandoffPreview(
        chatId: chat.id,
        sourceHostId: sourceHost.id,
        targetHostId: targetHost.id,
        sourceWorkspace: sourceWorkspace,
        targetWorkspace: targetPath,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        workspaceTransfer: true,
        maxBytes: _copier.maxArchiveBytes,
        issue: HostHandoffIssue.targetUnsafe,
      );
    }
    // Ссылка на `/` или домашний каталог должна проверяться по реальному
    // пути: иначе симлинк обошёл бы запрет и распаковка ушла бы в корень.
    final resolvedTarget = await _copier.resolveTarget(
      targetRuntime,
      targetPath,
    );
    if (await _unsafeTarget(resolvedTarget, targetHost, targetRuntime)) {
      return HostHandoffPreview(
        chatId: chat.id,
        sourceHostId: sourceHost.id,
        targetHostId: targetHost.id,
        sourceWorkspace: sourceWorkspace,
        targetWorkspace: resolvedTarget,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        workspaceTransfer: true,
        maxBytes: _copier.maxArchiveBytes,
        issue: HostHandoffIssue.targetUnsafe,
      );
    }
    final inspection = await _copier.inspect(
      sourceRuntime: _runtimes.forHost(sourceHost),
      targetRuntime: targetRuntime,
      sourceHostId: sourceHost.id,
      targetHostId: targetHost.id,
      sourceWorkspace: sourceWorkspace,
      targetWorkspace: resolvedTarget,
    );
    return HostHandoffPreview(
      chatId: chat.id,
      sourceHostId: sourceHost.id,
      targetHostId: targetHost.id,
      sourceWorkspace: sourceWorkspace,
      targetWorkspace: inspection.targetWorkspace,
      sourceExists: inspection.sourceExists,
      targetExists: inspection.targetExists,
      targetEmpty: inspection.targetEmpty,
      workspaceTransfer: true,
      maxBytes: _copier.maxArchiveBytes,
      issue: inspection.issue,
    );
  }

  /// Выполняет перенос. Исключение — операция не началась или оборвалась;
  /// частично скопированная папка, созданная этим вызовом, убирается.
  Future<HostHandoffResult> handoff({
    required Chat chat,
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != chat.revision) {
      throw const AgentApiException(
        409,
        'chat_conflict',
        'chat revision changed',
      );
    }
    final sourceHost = await _host(chat.hostId);
    final targetHost = await _host(targetHostId);
    if (sourceHost.id == targetHost.id) {
      throw const AgentApiException(
        409,
        'same_host',
        'the chat is already running on the target host',
      );
    }
    final sourceWorkspace = _explicitWorkspace(chat);
    var copied = false;
    var bytes = 0;
    var finalWorkspace = sourceWorkspace;
    final targetRuntime = _runtimes.forHost(targetHost);
    WorkspaceCopyResult? copyResult;
    if (sourceWorkspace != null) {
      final targetPath = _targetWorkspace(
        sourceWorkspace: sourceWorkspace,
        targetHost: targetHost,
        requested: targetWorkspace,
      );
      if (isUnsafeWorkspaceTarget(
        targetPath,
        windows: targetHost.os == HostOs.windows,
      )) {
        throw const AgentApiException(
          409,
          'workspace_target_not_safe',
          'the target workspace must be a concrete directory',
        );
      }
      final resolvedTarget = await _copier.resolveTarget(
        targetRuntime,
        targetPath,
      );
      if (await _unsafeTarget(resolvedTarget, targetHost, targetRuntime)) {
        throw const AgentApiException(
          409,
          'workspace_target_not_safe',
          'the target workspace must be a concrete directory',
        );
      }
      try {
        copyResult = await _copier.copy(
          sourceRuntime: _runtimes.forHost(sourceHost),
          targetRuntime: targetRuntime,
          sourceHostId: sourceHost.id,
          targetHostId: targetHost.id,
          sourceWorkspace: sourceWorkspace,
          targetWorkspace: resolvedTarget,
        );
        copied = true;
        bytes = copyResult.bytes;
        finalWorkspace = copyResult.targetWorkspace;
      } on WorkspaceCopyException catch (error, stack) {
        Error.throwWithStackTrace(
          AgentApiException(409, error.code, error.message),
          stack,
        );
      }
    }

    // Копирование может занять минуты. Если за это время чат перевели на
    // другой хост или сменили папку в другом окне, записывать поверх нельзя:
    // файлы уже лежат в новой папке, но журнал должен остаться на актуальной
    // точке, а не откатиться к снимку начала операции.
    try {
      final fresh = await _chats.chat(chat.id);
      if (fresh == null) {
        throw AgentApiException(
          404,
          'chat_not_found',
          'chat ${chat.id} not found',
        );
      }
      if (fresh.hostId != chat.hostId || fresh.workspace != chat.workspace) {
        throw const AgentApiException(
          409,
          'chat_conflict',
          'the chat moved while its workspace was being copied',
        );
      }
      final updated = copied
          ? await _projects.relocate(
              fresh,
              hostId: targetHost.id,
              workspace: finalWorkspace,
              workspaceSpecified: true,
            )
          : await _projects.relocate(fresh, hostId: targetHost.id);
      return HostHandoffResult(
        chat: updated,
        workspaceCopied: copied,
        workspace: updated.workspace,
        bytes: bytes,
      );
    } on Object {
      // Снимок уже лежит на цели, но чат туда не переехал. Без очистки
      // повторная попытка упёрлась бы в непустую папку, которую создали мы.
      final snapshot = copyResult;
      if (snapshot != null) {
        await _copier.removeCopiedTarget(targetRuntime, snapshot);
      }
      rethrow;
    }
  }

  Future<Host> _host(String id) async {
    final host = await _hosts.byId(id);
    if (host == null) {
      throw AgentApiException(404, 'host_not_found', 'host $id not found');
    }
    return host;
  }

  /// Явная папка чата. Папка хоста не считается переносимым состоянием:
  /// иначе «смена хоста» копировала бы общий каталог, которого пользователь
  /// не выбирал для этого чата.
  static String? _explicitWorkspace(Chat chat) {
    final value = chat.workspace?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  /// Куда класть папку на целевом хосте.
  ///
  /// По умолчанию сохраняется тот же путь: `~/repo` на другой машине часто
  /// означает тот же репозиторий. Если запрошен другой путь, он важнее.
  /// Для хоста с другой ОС абсолютный путь исходной машины бессмысленен,
  /// поэтому берётся собственная папка хоста.
  static String _targetWorkspace({
    required String sourceWorkspace,
    required Host targetHost,
    String? requested,
  }) {
    final explicit = requested?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final windows = targetHost.os == HostOs.windows;
    final posixSource = sourceWorkspace.startsWith('/');
    final windowsSource = RegExp(r'^[A-Za-z]:[/\\]').hasMatch(sourceWorkspace);
    if ((windows && posixSource) || (!windows && windowsSource)) {
      final configured = configuredHostWorkspace(targetHost);
      // Без собственной папки хоста путь исходной ОС не подходит. `~`
      // намеренно попадает в `_unsafeTarget`: интерфейс попросит выбрать
      // конкретную папку, а не скопирует дерево в домашний каталог.
      return configured ?? '~';
    }
    return sourceWorkspace;
  }

  /// Корень, корень диска, домашний каталог и относительный путь — не рабочая
  /// папка проекта.
  ///
  /// Относительный путь зависел бы от домашнего каталога процесса и на
  /// удалённом хосте означал бы не то, что видит пользователь. Дом сравниваем
  /// с реальным `~` хоста: строка `/home/user` тоже не должна становиться
  /// целью, даже если она не записана тильдой.
  Future<bool> _unsafeTarget(
    String path,
    Host host,
    HostRuntime runtime,
  ) async {
    final windows = host.os == HostOs.windows;
    if (isUnsafeWorkspaceTarget(path, windows: windows)) return true;
    final home = await _copier.resolveTarget(runtime, '~');
    if (home == '~') return false;
    return normalizeWorkspacePath(home, windows: windows) ==
        normalizeWorkspacePath(path, windows: windows);
  }
}
