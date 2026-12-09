/// Содержимое одного каталога Host для файлового менеджера.
///
/// Модель общая для локального и удалённого API. В ней нет текста ошибок
/// операционной системы: недоступный каталог — это `AgentApiException`, а
/// отдельная запись помечается [HostDirEntry.isReadable], чтобы список сразу
/// показывал, куда войти нельзя.
library;

/// Одна запись каталога. [path] всегда собран от канонического пути каталога,
/// поэтому навигация не зависит от того, как путь ввели в поле.
final class HostDirEntry {
  const HostDirEntry({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.isLink,
    required this.isHidden,
    required this.isReadable,
  });

  /// Разбирает запись ответа API. Неизвестные поля не ломают разбор: клиент
  /// старой версии должен хотя бы показать каталог.
  factory HostDirEntry.fromJson(Map<String, dynamic> json) => HostDirEntry(
    name: '${json['name'] ?? ''}',
    path: '${json['path'] ?? ''}',
    isDirectory: json['isDirectory'] == true,
    isLink: json['isLink'] == true,
    isHidden: json['isHidden'] == true,
    isReadable: json['isReadable'] != false,
  );

  /// Имя без пути. Может содержать пробелы и переводы строк.
  final String name;

  /// Полный путь на Host, уже соединённый с каталогом-родителем.
  final String path;

  /// Каталог ли это. Симлинк на каталог считается каталогом: в него можно войти.
  final bool isDirectory;

  /// Симлинк ли это. Для ссылки на каталог [isDirectory] и [isLink] истинны одновременно.
  final bool isLink;

  /// Скрытая запись: точка в начале имени или атрибут Hidden на Windows.
  final bool isHidden;

  /// Для каталога — можно ли его открыть (чтение и обход), для файла — можно ли его прочитать.
  /// На Windows у файлов значение оптимистичное: реальная ошибка придёт при чтении.
  final bool isReadable;

  Map<String, Object?> toJson() => {
    'name': name,
    'path': path,
    'isDirectory': isDirectory,
    'isLink': isLink,
    'isHidden': isHidden,
    'isReadable': isReadable,
  };
}

/// Один каталог на Host: канонический путь, родитель для кнопки «вверх» и записи.
final class HostDirectory {
  const HostDirectory({
    required this.path,
    required this.parent,
    required this.entries,
  });

  /// Разбирает ответ API. Формат повторяет [toJson].
  factory HostDirectory.fromJson(Map<String, dynamic> json) => HostDirectory(
    path: '${json['path'] ?? ''}',
    parent: json['parent'] is String ? json['parent'] as String : null,
    entries: [
      for (final item in (json['entries'] as List? ?? const []))
        if (item is Map) HostDirEntry.fromJson(Map<String, dynamic>.from(item)),
    ],
  );

  /// Разбирает машинный вывод [BrowseDirOp].
  ///
  /// Формат: записи через NUL. Первая запись — `@@@\t<канонический путь>`,
  /// дальше по одной записи `тип\tчтение\tсимлинк\tскрытый\tимя`. Имя стоит
  /// последним, поэтому табы и переводы строк внутри имени не ломают разбор.
  /// Тип: `D` — каталог, `F` — файл, `L` — симлинк не на каталог, `O` — прочее.
  ///
  /// [windows] влияет только на вычисление [parent]. Бросает [FormatException],
  /// если хост вернул пустой или битый вывод.
  factory HostDirectory.fromWire(String wire, {required bool windows}) {
    final records = wire.split('\u0000');
    String? root;
    final entries = <HostDirEntry>[];
    for (final record in records) {
      if (record.isEmpty) continue;
      final fields = record.split('\t');
      if (root == null) {
        if (fields.length == 2 && fields.first == '@@@') {
          root = fields[1];
          continue;
        }
        // Старый или неполный ответ: считаем первую строку путём, чтобы не
        // потерять навигацию из-за одного лишнего префикса.
        root = record;
        continue;
      }
      if (fields.length < 5) continue;
      final name = fields.sublist(4).join('\t');
      if (name.isEmpty || name == '.' || name == '..') continue;
      final kind = fields.first;
      entries.add(
        HostDirEntry(
          name: name,
          path: joinPath(root, name),
          isDirectory: kind == 'D',
          isLink: fields[2] == '1',
          isHidden: fields[3] == '1',
          isReadable: fields[1] == '1',
        ),
      );
    }
    if (root == null || root.isEmpty) {
      throw const FormatException('empty directory listing');
    }
    entries.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return byName != 0 ? byName : a.name.compareTo(b.name);
    });
    return HostDirectory(
      path: root,
      parent: parentOf(root, windows: windows),
      entries: List<HostDirEntry>.unmodifiable(entries),
    );
  }

  /// Канонический путь каталога. Симлинки и `~` раскрыты силами Host.
  final String path;

  /// Родительский каталог. null — это корень (или диск Windows).
  final String? parent;

  /// Прямые потомки, каталоги идут перед файлами, внутри группы — по имени.
  final List<HostDirEntry> entries;

  Map<String, Object?> toJson() => {
    'path': path,
    'parent': parent,
    'entries': [for (final entry in entries) entry.toJson()],
  };

  /// Соединяет канонический каталог с именем записи. Разделитель всегда `/`:
  /// так его отдаёт и POSIX `pwd -P`, и Windows-скрипт после нормализации.
  static String joinPath(String parent, String name) =>
      parent.endsWith('/') ? '$parent$name' : '$parent/$name';

  /// Родитель канонического пути. null — корень POSIX, корень диска Windows
  /// или корень общей папки `//server/share`. Для относительного пути родитель
  /// тоже может быть null: навигация вверх тогда недоступна, пока хост не
  /// вернёт канонический путь.
  static String? parentOf(String path, {required bool windows}) {
    final normalized = path.replaceAll(r'\', '/');
    if (normalized.isEmpty) return null;
    var trimmed = normalized.length > 1
        ? normalized.replaceFirst(RegExp(r'/+$'), '')
        : normalized;
    if (trimmed.isEmpty) trimmed = '/';
    if (trimmed == '/') return null;
    if (windows) {
      if (RegExp(r'^[A-Za-z]:$').hasMatch(trimmed)) return null;
      final share = RegExp(r'^//([^/]+)/([^/]+)(?:(/.*))?$')
          .firstMatch(trimmed);
      if (share != null) {
        // Выше общей папки уходить нельзя: `//server` — не путь.
        final root = '//${share.group(1)}/${share.group(2)}';
        final parts = (share.group(3) ?? '')
            .split('/')
            .where((part) => part.isNotEmpty)
            .toList();
        if (parts.isEmpty) return null;
        parts.removeLast();
        return parts.isEmpty ? root : '$root/${parts.join('/')}';
      }
    }
    final parts = trimmed.split('/');
    if (parts.length < 2) return null;
    parts.removeLast();
    final parent = parts.join('/');
    if (parent.isEmpty) return '/';
    if (windows && RegExp(r'^[A-Za-z]:$').hasMatch(parent)) {
      return '$parent/';
    }
    return parent;
  }
}
