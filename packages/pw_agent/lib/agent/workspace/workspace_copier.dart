import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/shell_quote.dart';
import 'package:pw_agent/host/host_capture.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/host_runtime.dart';
import 'package:pw_agent/host/shell_adapter.dart';

/// Ошибка копирования рабочей папки между хостами.
///
/// Код совпадает с API-ошибкой: сервис переносит его в `AgentApiException`
/// без перевода, чтобы клиент показывал одно и то же объяснение.
final class WorkspaceCopyException implements Exception {
  const WorkspaceCopyException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}

/// Итог проверки будущего копирования без чтения файлов.
final class WorkspaceCopyInspection {
  const WorkspaceCopyInspection({
    required this.targetWorkspace,
    required this.sourceExists,
    required this.targetExists,
    required this.targetEmpty,
    this.issue,
  });

  /// Каноническая целевая папка: существующие симлинки раскрыты.
  ///
  /// Копирование идёт именно сюда, поэтому ссылка на `/` или на чужой
  /// непустой каталог не может обойти проверку пустоты.
  final String targetWorkspace;

  final bool sourceExists;
  final bool targetExists;

  /// `null` — целевой папки нет. Иначе пуста ли она.
  final bool? targetEmpty;

  final HostHandoffIssue? issue;

  bool get canCopy => issue == null;
}

/// Итог успешного копирования.
final class WorkspaceCopyResult {
  const WorkspaceCopyResult({
    required this.bytes,
    required this.targetWorkspace,
    required this.createdTarget,
  });

  /// Размер tar-снимка.
  final int bytes;

  /// Каноническая папка, в которую распакован снимок.
  final String targetWorkspace;

  /// Папки до переноса не было, поэтому при ошибке её можно удалить целиком.
  final bool createdTarget;
}

/// Копирует рабочую папку между двумя рантаймами одним tar-снимком.
///
/// Снимок включает `.git`, поэтому ветка, HEAD, индексы, worktree-файлы и
/// незакоммиченные изменения переезжают вместе с исходниками. Это сознательно
/// не git-патч: патч не покрывает неотслеживаемые файлы и состояние индекса,
/// а именно они чаще всего и теряются при пересадке на другую машину.
///
/// Снимок целиком проходит через память демона. Лимит [maxArchiveBytes]
/// защищает мобильный процесс: большой репозиторий лучше отклонить с ясной
/// ошибкой, чем уронить приложение. Копирование идёт только в отсутствующую
/// или пустую целевую папку, чтобы не затереть чужое рабочее дерево.
final class WorkspaceCopier {
  const WorkspaceCopier({
    this.maxArchiveBytes = 128 * 1024 * 1024,
    this.timeout = const Duration(minutes: 10),
  });

  /// Предел размера tar-снимка. Значение попадает в снимок preview, чтобы
  /// клиент мог объяснить ограничение до нажатия.
  final int maxArchiveBytes;

  /// Сколько ждать создания снимка и распаковки. Копирование большого
  /// репозитория не должно висеть вечно при оборванном SSH.
  final Duration timeout;

  /// Проверяет исходную и целевую папку без копирования.
  Future<WorkspaceCopyInspection> inspect({
    required HostRuntime sourceRuntime,
    required HostRuntime targetRuntime,
    required String sourceHostId,
    required String targetHostId,
    required String sourceWorkspace,
    required String targetWorkspace,
  }) async {
    if (sourceHostId == targetHostId) {
      return WorkspaceCopyInspection(
        targetWorkspace: targetWorkspace,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        issue: HostHandoffIssue.sameHost,
      );
    }
    // Симлинк на непустую папку или на корень раскрывается до проверки:
    // `find` не идёт по конечной ссылке, а `tar -C` идёт, и без этого
    // «пустая» ссылка затирала бы чужое дерево.
    final resolvedTarget = await resolveTarget(targetRuntime, targetWorkspace);
    final source = await captureOp(sourceRuntime, StatOp(sourceWorkspace));
    if (source.connectionLost) {
      throw const WorkspaceCopyException(
        'workspace_transfer_failed',
        'cannot read the source workspace',
      );
    }
    final sourceStat = source.ok ? StatResult.parse(source.stdout) : null;
    if (sourceStat == null) {
      return WorkspaceCopyInspection(
        targetWorkspace: resolvedTarget,
        sourceExists: false,
        targetExists: false,
        targetEmpty: null,
        issue: HostHandoffIssue.sourceMissing,
      );
    }
    if (!sourceStat.isDir) {
      return WorkspaceCopyInspection(
        targetWorkspace: resolvedTarget,
        sourceExists: true,
        targetExists: false,
        targetEmpty: null,
        issue: HostHandoffIssue.sourceNotDirectory,
      );
    }
    final git = await captureOp(
      sourceRuntime,
      StatOp(_join(sourceWorkspace, '.git')),
    );
    if (git.connectionLost) {
      throw const WorkspaceCopyException(
        'workspace_transfer_failed',
        'cannot read the source workspace',
      );
    }
    final gitStat = git.ok ? StatResult.parse(git.stdout) : null;
    if (gitStat != null && !gitStat.isDir) {
      return WorkspaceCopyInspection(
        targetWorkspace: resolvedTarget,
        sourceExists: true,
        targetExists: false,
        targetEmpty: null,
        issue: HostHandoffIssue.linkedWorktree,
      );
    }

    final target = await captureOp(targetRuntime, StatOp(resolvedTarget));
    if (target.connectionLost) {
      throw const WorkspaceCopyException(
        'workspace_target_unreadable',
        'cannot read the target workspace',
      );
    }
    final targetStat = target.ok ? StatResult.parse(target.stdout) : null;
    if (targetStat == null) {
      return WorkspaceCopyInspection(
        targetWorkspace: resolvedTarget,
        sourceExists: true,
        targetExists: false,
        targetEmpty: null,
      );
    }
    if (!targetStat.isDir) {
      return WorkspaceCopyInspection(
        targetWorkspace: resolvedTarget,
        sourceExists: true,
        targetExists: true,
        targetEmpty: null,
        issue: HostHandoffIssue.targetNotDirectory,
      );
    }
    final listing = await captureRun(
      targetRuntime,
      _isEmptyDirCommand(targetRuntime.os, resolvedTarget),
      timeout: const Duration(seconds: 30),
    );
    if (listing.connectionLost || listing.exitCode != 0) {
      throw WorkspaceCopyException(
        'workspace_target_unreadable',
        listing.stderr.trim().isEmpty
            ? 'cannot read the target workspace'
            : listing.stderr.trim(),
      );
    }
    final empty = listing.stdout.trim().isEmpty;
    return WorkspaceCopyInspection(
      targetWorkspace: resolvedTarget,
      sourceExists: true,
      targetExists: true,
      targetEmpty: empty,
      issue: empty ? null : HostHandoffIssue.targetNotEmpty,
    );
  }

  /// Приводит цель к канонической форме, раскрывая существующие симлинки.
  ///
  /// Если хост не ответил или путь не раскрылся, возвращает исходный путь:
  /// последующая проверка `StatOp`/`find` всё равно не начнёт копирование, а
  /// недоступность хоста проявится как ошибка операции. Недостающий хвост
  /// пути [CanonicalPathOp] дописывает сам.
  Future<String> resolveTarget(HostRuntime runtime, String path) async {
    final run = await captureOp(runtime, CanonicalPathOp(path));
    if (!run.ok || run.connectionLost) return path;
    final resolved = run.stdout.trim();
    return resolved.isEmpty ? path : resolved;
  }

  /// Копирует папку. Возвращает снимок и фактическую цель.
  ///
  /// Проверка повторяется непосредственно перед копированием: между preview и
  /// подтверждением пользователь или другой процесс могли занять целевую папку.
  Future<WorkspaceCopyResult> copy({
    required HostRuntime sourceRuntime,
    required HostRuntime targetRuntime,
    required String sourceHostId,
    required String targetHostId,
    required String sourceWorkspace,
    required String targetWorkspace,
  }) async {
    final inspection = await inspect(
      sourceRuntime: sourceRuntime,
      targetRuntime: targetRuntime,
      sourceHostId: sourceHostId,
      targetHostId: targetHostId,
      sourceWorkspace: sourceWorkspace,
      targetWorkspace: targetWorkspace,
    );
    if (inspection.issue case final issue?) {
      throw WorkspaceCopyException(
        issue.wireName,
        _issueMessage(issue, sourceWorkspace, targetWorkspace),
      );
    }
    final archive = await _captureBytes(
      sourceRuntime,
      _archiveCommand(sourceRuntime.os, sourceWorkspace),
      maxBytes: maxArchiveBytes,
    );
    if (archive.overflow) {
      throw WorkspaceCopyException(
        'workspace_too_large',
        'the workspace snapshot is larger than $maxArchiveBytes bytes',
      );
    }
    if (archive.connectionLost || archive.timedOut || archive.exitCode != 0) {
      throw WorkspaceCopyException(
        'workspace_transfer_failed',
        archive.stderr.trim().isEmpty
            ? 'cannot read the source workspace'
            : archive.stderr.trim(),
      );
    }

    final created = !inspection.targetExists;
    final targetPath = inspection.targetWorkspace;
    final made = await captureOp(targetRuntime, MakeDirOp(targetPath));
    if (!made.ok) {
      throw WorkspaceCopyException(
        'workspace_transfer_failed',
        made.stderr.trim().isEmpty
            ? 'cannot create the target workspace'
            : made.stderr.trim(),
      );
    }
    final extracted = await captureRun(
      targetRuntime,
      _extractCommand(targetRuntime.os, targetPath),
      stdin: archive.bytes,
      timeout: timeout,
    );
    if (extracted.connectionLost || !extracted.ok) {
      await _cleanupTarget(targetRuntime, targetPath, created: created);
      throw WorkspaceCopyException(
        'workspace_transfer_failed',
        extracted.stderr.trim().isEmpty
            ? 'cannot extract the workspace snapshot'
            : extracted.stderr.trim(),
      );
    }
    return WorkspaceCopyResult(
      bytes: archive.bytes.length,
      targetWorkspace: targetPath,
      createdTarget: created,
    );
  }

  /// Убирает частичный снимок после ошибки. Созданную нами папку удаляем
  /// целиком, существующую пустую — только очищаем, чтобы не стирать выбор
  /// пользователя. Ошибка очистки не заслоняет исходную ошибку распаковки.
  Future<void> removeCopiedTarget(
    HostRuntime runtime,
    WorkspaceCopyResult result,
  ) => _cleanupTarget(
    runtime,
    result.targetWorkspace,
    created: result.createdTarget,
  );

  Future<void> _cleanupTarget(
    HostRuntime runtime,
    String path, {
    required bool created,
  }) async {
    if (created) {
      await _removeTree(runtime, path);
      return;
    }
    await _clearDirectory(runtime, path);
  }

  /// Удаляет созданную нами целевую папку.
  Future<void> _removeTree(HostRuntime runtime, String path) async {
    final command = switch (runtime.os) {
      HostOs.windows =>
        'Remove-Item -LiteralPath ${psQuote(path)} -Recurse -Force '
            '-ErrorAction SilentlyContinue',
      _ => 'rm -rf -- ${ShellAdapter(runtime.os).quotePath(path)}',
    };
    try {
      await captureRun(runtime, command, timeout: const Duration(seconds: 30));
    } on Object {
      // Целевая папка остаётся на диске; ошибка уже есть у вызывающего.
    }
  }

  /// Очищает содержимое существующей целевой папки, оставляя саму папку.
  Future<void> _clearDirectory(HostRuntime runtime, String path) async {
    final command = switch (runtime.os) {
      HostOs.windows =>
        'Get-ChildItem -Force -LiteralPath ${psQuote(path)} | '
            'Remove-Item -Recurse -Force -ErrorAction SilentlyContinue',
      _ =>
        'find ${ShellAdapter(runtime.os).quotePath(path)} '
            '-mindepth 1 -maxdepth 1 -exec rm -rf -- {} +',
    };
    try {
      await captureRun(runtime, command, timeout: const Duration(seconds: 30));
    } on Object {
      // Частичный снимок остаётся; ошибка уже есть у вызывающего.
    }
  }

  /// Создаёт tar-поток с содержимым папки. Точка на конце важна: без неё
  /// архив содержал бы каталог верхнего уровня, и распаковка в выбранный путь
  /// создала бы лишний уровень вложенности.
  String _archiveCommand(HostOs os, String workspace) {
    final quote = _quotePath(os, workspace);
    return os == HostOs.windows
        ? '& tar -C $quote -cf - .'
        : 'tar -C $quote -cf - .';
  }

  String _extractCommand(HostOs os, String workspace) {
    final quote = _quotePath(os, workspace);
    return os == HostOs.windows
        ? '& tar -C $quote -xf -'
        : 'tar -C $quote -xf -';
  }

  /// Проверка пустоты без разбора `ls`: скрытые файлы тоже должны считаться.
  String _isEmptyDirCommand(HostOs os, String workspace) {
    if (os == HostOs.windows) {
      return 'if (@(Get-ChildItem -Force -LiteralPath '
          '${psQuote(workspace)}).Count -eq 0) { } else { "not empty" }';
    }
    return 'find ${_quotePath(os, workspace)} -mindepth 1 -maxdepth 1 -print';
  }

  static String _quotePath(HostOs os, String path) =>
      os == HostOs.windows ? psQuote(path) : ShellAdapter(os).quotePath(path);

  static String _join(String root, String name) {
    if (root.endsWith('/') || root.endsWith('\\')) return '$root$name';
    return '$root/$name';
  }

  static String _issueMessage(
    HostHandoffIssue issue,
    String source,
    String target,
  ) => switch (issue) {
    HostHandoffIssue.sameHost =>
      'the chat is already running on the target host',
    HostHandoffIssue.sourceMissing =>
      'the source workspace $source does not exist',
    HostHandoffIssue.sourceNotDirectory =>
      'the source workspace $source is not a directory',
    HostHandoffIssue.targetNotDirectory =>
      'the target workspace $target is not a directory',
    HostHandoffIssue.targetNotEmpty =>
      'the target workspace $target is not empty',
    HostHandoffIssue.targetUnsafe =>
      'the target workspace $target is not a safe directory',
    HostHandoffIssue.linkedWorktree =>
      'the source workspace $source is a linked git worktree',
    HostHandoffIssue.unknown =>
      'the workspace cannot be transferred for an unknown reason',
  };

  /// Захватывает бинарный stdout целиком, но не больше [maxBytes].
  ///
  /// Обычный `captureRun` декодирует вывод как UTF-8: для tar это испортило
  /// бы архив. При превышении лимита процесс останавливается, чтобы `tar` не
  /// писал в закрытый поток бесконечно.
  Future<_CapturedBytes> _captureBytes(
    HostRuntime runtime,
    String command, {
    required int maxBytes,
  }) async {
    final bytes = BytesBuilder(copy: false);
    final stderr = BytesBuilder(copy: false);
    final done = Completer<void>();
    int? pid;
    int? exitCode;
    var connectionLost = false;
    var overflow = false;
    var timedOut = false;
    late final StreamSubscription<ExecEvent> sub;
    void finish() {
      if (!done.isCompleted) done.complete();
    }

    sub = runtime
        .run(command)
        .listen(
          (event) {
            switch (event) {
              case ExecStarted():
                pid = event.pid;
              case ExecStdout():
                if (overflow) return;
                if (bytes.length + event.bytes.length > maxBytes) {
                  overflow = true;
                  final process = pid;
                  if (process != null) {
                    unawaited(runtime.killProcess(process, force: true));
                  }
                  finish();
                  unawaited(sub.cancel());
                  return;
                }
                bytes.add(event.bytes);
              case ExecStderr():
                stderr.add(event.bytes);
              case ExecDone():
                exitCode = event.exitCode;
                connectionLost = event.connectionLost;
                finish();
            }
          },
          onError: (Object _) {
            connectionLost = true;
            finish();
          },
          onDone: finish,
        );
    try {
      await done.future.timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      final process = pid;
      if (process != null) {
        unawaited(runtime.killProcess(process, force: true));
      }
      finish();
    } finally {
      await sub.cancel();
    }
    return _CapturedBytes(
      bytes: bytes.takeBytes(),
      stderr: utf8.decode(stderr.takeBytes(), allowMalformed: true),
      exitCode: exitCode,
      connectionLost: connectionLost,
      overflow: overflow,
      timedOut: timedOut,
    );
  }
}

final class _CapturedBytes {
  const _CapturedBytes({
    required this.bytes,
    required this.stderr,
    required this.exitCode,
    required this.connectionLost,
    required this.overflow,
    required this.timedOut,
  });

  final Uint8List bytes;
  final String stderr;
  final int? exitCode;
  final bool connectionLost;
  final bool overflow;
  final bool timedOut;
}
