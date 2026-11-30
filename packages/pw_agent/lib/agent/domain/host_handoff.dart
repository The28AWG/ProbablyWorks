import 'package:pw_agent/agent/domain/chat_models.dart';

/// Причина, по которой перенос чата вместе с рабочей папкой сейчас невозможен.
///
/// Отдельный enum, а не свободная строка: клиент и сервер должны одинаково
/// понимать, что именно мешает операции, и показывать понятное действие —
/// выбрать другую папку, дождаться конца хода или отказаться от переноса.
enum HostHandoffIssue {
  /// Исходный и целевой хост совпадают: переносить некуда.
  sameHost,

  /// Исходная рабочая папка не существует или недоступна.
  sourceMissing,

  /// Исходный путь существует, но это не каталог.
  sourceNotDirectory,

  /// Целевой путь существует, но это не каталог.
  targetNotDirectory,

  /// Целевая папка уже содержит файлы. Копировать поверх чужого рабочего
  /// дерева нельзя: это самый вероятный способ потерять незакоммиченное.
  targetNotEmpty,

  /// Целевой путь — корень или домашний каталог. Копировать туда целое
  /// рабочее дерево опасно и почти наверняка не то, чего хотел пользователь.
  targetUnsafe,

  /// Исходная папка — связанный git worktree: `.git` в ней файл, который
  /// ссылается на основной репозиторий. Копия такого дерева на другом хосте
  /// осталась бы без git-метаданных.
  linkedWorktree,

  /// Сервер сообщил причину, которой этот клиент ещё не знает. Лучше
  /// заблокировать перенос, чем показать «можно» и получить отказ после
  /// тяжёлого копирования.
  unknown;

  /// Значение в API. Совпадает с кодом ошибки `workspace_*`, чтобы клиент и
  /// сервер называли одну причину одинаково и документация не расходилась
  /// с проводом.
  String get wireName => switch (this) {
    sameHost => 'same_host',
    sourceMissing => 'workspace_source_missing',
    sourceNotDirectory => 'workspace_source_not_directory',
    targetNotDirectory => 'workspace_target_not_directory',
    targetNotEmpty => 'workspace_target_not_empty',
    targetUnsafe => 'workspace_target_not_safe',
    linkedWorktree => 'workspace_linked_worktree',
    unknown => 'workspace_handoff_unknown',
  };

  /// Разбирает значение из ответа сервера. Неизвестное значение — `null`:
  /// новый клиент не должен угадывать смысл чужой ошибки. Старое имя enum
  /// тоже принимается: обновлённый сервер и клиент не обязаны выходить
  /// одновременно.
  static HostHandoffIssue? parse(Object? raw) {
    if (raw is! String) return null;
    for (final issue in values) {
      if (issue.wireName == raw || issue.name == raw) return issue;
    }
    return null;
  }
}

/// Что произойдёт при переносе чата на другой хост.
///
/// Снимок нужен интерфейсу до тяжёлой операции: показать исходную и целевую
/// папку, предупредить о непустой цели и не начинать копирование, которое
/// сервер всё равно отклонит.
final class HostHandoffPreview {
  const HostHandoffPreview({
    required this.chatId,
    required this.sourceHostId,
    required this.targetHostId,
    required this.sourceWorkspace,
    required this.targetWorkspace,
    required this.sourceExists,
    required this.targetExists,
    required this.targetEmpty,
    required this.workspaceTransfer,
    required this.maxBytes,
    this.issue,
  });

  /// Чат, который переносится.
  final String chatId;

  final String sourceHostId;
  final String targetHostId;

  /// Рабочая папка на исходном хосте. `null` — у чата нет явной папки:
  /// переносится только место выполнения, файлы копировать нечего.
  final String? sourceWorkspace;

  /// Куда ляжет рабочая папка. Для чата без папки `null`.
  final String? targetWorkspace;

  final bool sourceExists;
  final bool targetExists;

  /// `null` — целевой папки ещё нет; иначе содержит ли она файлы.
  final bool? targetEmpty;

  /// У чата есть явная папка, и её содержимое будет скопировано.
  final bool workspaceTransfer;

  /// Верхняя граница размера снимка. Клиент показывает её в объяснении
  /// ограничения, чтобы «слишком большой» не выглядело произвольным отказом.
  final int maxBytes;

  /// Блокирующая причина. `null` — операцию можно выполнять.
  final HostHandoffIssue? issue;

  bool get canTransfer => issue == null;

  /// JSON для API и тестов. Поля названы так же, как в контракте.
  Map<String, Object?> toJson() => {
    'chatId': chatId,
    'sourceHostId': sourceHostId,
    'targetHostId': targetHostId,
    'sourceWorkspace': sourceWorkspace,
    'targetWorkspace': targetWorkspace,
    'sourceExists': sourceExists,
    'targetExists': targetExists,
    'targetEmpty': targetEmpty,
    'workspaceTransfer': workspaceTransfer,
    'maxBytes': maxBytes,
    'issue': issue?.wireName,
  };
}

/// Результат выполненного переноса.
final class HostHandoffResult {
  const HostHandoffResult({
    required this.chat,
    required this.workspaceCopied,
    required this.workspace,
    required this.bytes,
  });

  /// Чат после переноса: новый хости проект уже записаны.
  final Chat chat;

  /// Было ли скопировано содержимое рабочей папки. У чата без папки — false.
  final bool workspaceCopied;

  /// Итоговая рабочая папка на целевом хосте.
  final String? workspace;

  /// Размер снимка, если файлы копировались. Ноль для переноса без папки.
  final int bytes;
}
