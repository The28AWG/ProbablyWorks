import 'dart:convert';

import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/shell_quote.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/workspace_search_pattern.dart';

/// Командные билдеры host-инструментов по ОС. Файловые операции — это команды,
/// а не методы рантайма.
class ShellAdapter {
  const ShellAdapter(this.os);

  final HostOs os;

  bool get _windows => os == HostOs.windows;

  /// Компилирует операцию в команду этой ОС. Ветки исчерпывающие: без ветки операция не скомпилируется.
  /// Stdin операции (содержимое для [WriteFileOp]) передаёт рантайм, а не команда.
  String compile(HostOp op) => switch (op) {
    HostInfoOp() => hostInfo(),
    ListDirOp(:final path) => listDir(path),
    BrowseDirOp(:final path) => browseDir(path),
    ReadFileOp(
      :final path,
      :final offset,
      :final byteOffset,
      :final limit,
      :final chunkBytes,
      :final lineBytes,
    ) =>
      readFile(
        path,
        offset: offset,
        byteOffset: byteOffset,
        limit: limit,
        chunkBytes: chunkBytes,
        lineBytes: lineBytes,
      ),
    ReadRawOp(:final path) => readFileOrEmpty(path),
    ReadHeadOp(:final path, :final maxBytes) => readHead(
      path,
      maxBytes: maxBytes,
    ),
    ScanSkillsOp(:final dirs, :final maxBytes) => scanSkills(
      dirs,
      maxBytes: maxBytes,
    ),
    GrepOp(:final pattern, :final path) => grep(pattern, path),
    WhichOp(:final name) => which(name),
    StatOp(:final path) => stat(path),
    DeleteFileOp(:final path) => deleteFile(path),
    MovePathOp(:final from, :final to, :final overwrite) => movePath(
      from,
      to,
      overwrite: overwrite,
    ),
    CopyPathOp(:final from, :final to, :final overwrite) => copyPath(
      from,
      to,
      overwrite: overwrite,
    ),
    MakeDirOp(:final path) => makeDir(path),
    SearchWorkspaceOp(
      :final query,
      :final maxDepth,
      :final maxResults,
      :final includeHidden,
    ) =>
      searchWorkspace(
        query,
        maxDepth: maxDepth,
        maxResults: maxResults,
        includeHidden: includeHidden,
      ),
    GlobOp(:final pattern, :final root) => glob(pattern, root),
    RealpathOp(:final path) => realpath(path),
    CanonicalPathOp(:final path) => canonicalPath(path),
    FirstFileOp(:final paths) => firstFile(paths),
    WriteFileOp(:final path, :final backupPath, :final expectedMtime) =>
      writeFile(path, backupPath: backupPath, expectedMtime: expectedMtime),
  };

  /// Запускает исполняемый файл с аргументами без shell-интерполяции.
  /// Каждый аргумент квотируется отдельно: строка команды не склеивается из ввода модели.
  String runArgv(String executable, List<String> args) {
    if (_windows) {
      final parts = [psQuote(executable), ...args.map(psQuote)].join(' ');
      return powershell('& $parts');
    }
    return [shQuote(executable), ...args.map(shQuote)].join(' ');
  }

  /// Тип и mtime пути: `file <mtime>` или `dir <mtime>` (см. [StatResult]). Пути нет — ненулевой код.
  String stat(String path) => _windows
      ? powershell(
          '\$i = Get-Item -LiteralPath ${psQuote(path)} -Force -ErrorAction SilentlyContinue; '
          'if (-not \$i) { exit 1 }; '
          "\$k = if (\$i.PSIsContainer) { 'dir' } else { 'file' }; "
          '[Console]::Out.Write(\$k + " " + \$i.LastWriteTimeUtc.Ticks)',
        )
      : _posixStat(quotePath(path));

  String _posixStat(String p) =>
      'if [ -d $p ]; then echo "dir \$(${_posixMtime(p)})"; '
      'elif [ -e $p ]; then echo "file \$(${_posixMtime(p)})"; '
      'else false; fi';

  /// Удаление файла или симлинка. Каталог отвергается до `rm`.
  String deleteFile(String path) {
    if (_windows) {
      return powershell(
        '\$p = ${psQuote(path)}; '
        'if (-not (Test-Path -LiteralPath \$p)) { exit 1 }; '
        'if (Test-Path -LiteralPath \$p -PathType Container) { '
        '[Console]::Error.WriteLine("is a directory"); exit 1 }; '
        'Remove-Item -LiteralPath \$p -Force -ErrorAction Stop',
      );
    }
    final p = quotePath(path);
    return 'if [ ! -e $p ] && [ ! -L $p ]; then echo "No such file or directory" >&2; exit 1; fi; '
        'if [ -d $p ] && [ ! -L $p ]; then echo "Is a directory" >&2; exit 1; fi; '
        'rm -f -- $p';
  }

  /// Перенос пути. [overwrite] = false не даёт заменить существующую цель.
  String movePath(String from, String to, {required bool overwrite}) {
    if (_windows) {
      return powershell(
        '\$from = ${psQuote(from)}; \$to = ${psQuote(to)}; '
        'if (-not (Test-Path -LiteralPath \$from)) { exit 1 }; '
        'if ((Test-Path -LiteralPath \$to) -and -not ${overwrite ? r'$true' : r'$false'}) { '
        '[Console]::Error.WriteLine("target exists"); exit 1 }; '
        'Move-Item -LiteralPath \$from -Destination \$to -Force -ErrorAction Stop',
      );
    }
    final f = quotePath(from);
    final t = quotePath(to);
    final guard = overwrite
        ? ''
        : 'if [ -e $t ] || [ -L $t ]; then echo "target exists" >&2; exit 1; fi; ';
    return 'if [ ! -e $f ] && [ ! -L $f ]; then echo "No such file or directory" >&2; exit 1; fi; '
        'if [ -d $t ] && [ ! -L $t ]; then echo "target is a directory" >&2; exit 1; fi; '
        '$guard mv -f -- $f $t';
  }

  /// Копирование обычного файла. Каталоги не поддерживаются: для них нужен `-r`.
  String copyPath(String from, String to, {required bool overwrite}) {
    if (_windows) {
      return powershell(
        '\$from = ${psQuote(from)}; \$to = ${psQuote(to)}; '
        'if (-not (Test-Path -LiteralPath \$from -PathType Leaf)) { '
        '[Console]::Error.WriteLine("not a readable regular file"); exit 1 }; '
        'if ((Test-Path -LiteralPath \$to) -and -not ${overwrite ? r'$true' : r'$false'}) { '
        '[Console]::Error.WriteLine("target exists"); exit 1 }; '
        'Copy-Item -LiteralPath \$from -Destination \$to -Force -ErrorAction Stop',
      );
    }
    final f = quotePath(from);
    final t = quotePath(to);
    final guard = overwrite
        ? ''
        : 'if [ -e $t ] || [ -L $t ]; then echo "target exists" >&2; exit 1; fi; ';
    return 'if [ ! -f $f ] || [ ! -r $f ]; then echo "not a readable regular file" >&2; exit 1; fi; '
        'if [ -d $t ] && [ ! -L $t ]; then echo "target is a directory" >&2; exit 1; fi; '
        '$guard cp -p -- $f $t';
  }

  /// Создание каталога со всеми родителями.
  String makeDir(String path) => _windows
      ? powershell(
          'New-Item -ItemType Directory -Force -Path ${psQuote(path)} | Out-Null',
        )
      : 'mkdir -p -- ${quotePath(path)}';

  /// Поиск файлов и каталогов по подпоследовательности имени.
  ///
  /// Глубина и число результатов ограничены вызывающим кодом. Скрытые
  /// каталоги пропускаются целиком, чтобы `find` не уходил в `.git`; при
  /// `includeHidden` они тоже просматриваются. Вывод сортируется по глубине:
  /// файлы ближе к корню workspace должны попадать в ответ первыми.
  String searchWorkspace(
    String query, {
    required int maxDepth,
    required int maxResults,
    required bool includeHidden,
  }) {
    final pattern = WorkspaceSearchPattern.glob(query);
    final depth = maxDepth < 1 ? 1 : maxDepth;
    final limit = maxResults < 1 ? 1 : maxResults;
    final pathQuery = query.contains('/');
    final matchFlag = pathQuery ? '-ipath' : '-iname';
    final noise = WorkspaceSearchPattern.noiseDirectories;
    final pruneNoise = [for (final name in noise) '-name ${shQuote(name)}']
        .join(' -o ');
    final hiddenPrune = includeHidden ? '' : "-name '.?*' -prune -o ";
    final findBase =
        'find . -mindepth 1 -maxdepth $depth '
        '\\( $pruneNoise \\) -prune -o '
        '$hiddenPrune';
    final matcher = '$matchFlag ${shQuote(pattern)} -print';

    if (_windows) {
      return _searchWorkspaceWindows(
        query,
        maxDepth: depth,
        maxResults: limit,
        includeHidden: includeHidden,
      );
    }
    // Каталоги печатаются с `/`: по этому признаку сервис отличает их от файлов.
    const sed = r"sed 's#$#/#'";
    const awk = r"""awk -F/ '{print NF-1 "\t" $0}'""";
    return '{ '
        '$findBase -type d $matcher | $sed; '
        '$findBase \\( -type f -o -type l \\) $matcher; '
        '} | $awk | sort -n -k1,1 | cut -f2- | head -n $limit';
  }

  /// PowerShell-вариант [searchWorkspace]. `-Depth` ограничивает обход, а
  /// фильтрация по сегментам пути повторяет правила POSIX-версии.
  ///
  /// `Get-ChildItem -Depth N` печатает содержимое корня и N уровней
  /// подкаталогов, то есть элементы уровней 1..N+1. `find -maxdepth N` включает
  /// ровно N уровней. Поэтому в PowerShell передаётся `maxDepth - 1`: иначе
  /// Windows показывал бы на один уровень больше Linux и SSH.
  String _searchWorkspaceWindows(
    String query, {
    required int maxDepth,
    required int maxResults,
    required bool includeHidden,
  }) {
    final regex = WorkspaceSearchPattern.regex(query);
    final noise = WorkspaceSearchPattern.noiseDirectories;
    final pathQuery = query.contains('/');
    final noiseList = noise.map(psQuote).join(',');
    final depth = maxDepth < 1 ? 0 : maxDepth - 1;
    final hiddenCheck = includeHidden
        ? ''
        : r'''$hidden = $false;
      foreach ($part in ($rel -split '/')) {
        if ($part.Length -gt 1 -and $part.StartsWith('.')) { $hidden = $true; break }
      }
      if ($hidden) { return }''';
    return powershell(
      '\$root = (Get-Location).Path; '
      '\$regex = ${psQuote(regex)}; '
      '\$noise = @($noiseList); '
      '\$pathQuery = ${pathQuery ? r'$true' : r'$false'}; '
      '\$includeHidden = ${includeHidden ? r'$true' : r'$false'}; '
      'Get-ChildItem -LiteralPath \$root -Force -Recurse -Depth $depth '
      '-ErrorAction SilentlyContinue | '
      'ForEach-Object { '
      '\$rel = \$_.FullName.Substring(\$root.Length).TrimStart("\\", "/").Replace("\\", "/"); '
      'if (\$rel.Length -eq 0) { return }; '
      '\$parts = \$rel -split "/"; '
      'if (\$parts | Where-Object { \$noise -contains \$_ }) { return }; '
      '$hiddenCheck '
      '\$hay = if (\$pathQuery) { \$rel } else { \$_.Name }; '
      'if (\$hay -notmatch \$regex) { return }; '
      '\$depth = (\$rel -split "/").Count - 1; '
      '[pscustomobject]@{ rel = \$rel; depth = \$depth; dir = \$_.PSIsContainer } '
      '} | Sort-Object depth, rel | Select-Object -First $maxResults | '
      'ForEach-Object { if (\$_.dir) { \$_.rel + "/" } else { \$_.rel } }',
    );
  }

  /// Поиск файлов по имени под каталогом. Это не поиск по содержимому.
  String glob(String pattern, String root) {
    if (_windows) {
      return powershell(
        '$_consoleUtf8'
        '\$root = ${psQuote(root)}; '
        'if (-not (Test-Path -LiteralPath \$root -PathType Container)) { exit 1 }; '
        'Get-ChildItem -LiteralPath \$root -Recurse -File -Filter ${psQuote(pattern)} '
        '-ErrorAction SilentlyContinue | Sort-Object FullName | '
        'ForEach-Object { \$_.FullName }',
      );
    }
    final r = quotePath(root);
    final p = shQuote(pattern);
    return 'if [ ! -d $r ]; then echo "not a directory" >&2; exit 1; fi; '
        'find $r -type f -name $p -print | sort';
  }

  /// Канонический путь файла или каталога. `~` и существующие симлинки раскрываются.
  /// Хвоста может не быть: от существующего предка остаётся его каноническая форма,
  /// недостающие компоненты дописываются как есть. Так `link/new` и цель ссылки
  /// получают один ключ ещё до `mkdir`.
  String canonicalPath(String path) => _windows
      ? powershell(
          '$_consoleUtf8${_canonicalPs.replaceAll('__PATH__', psQuote(path))}',
        )
      : _posixCanonical.replaceAll('__PATH__', quotePath(path));

  /// `readlink -f` требует существующий путь, кроме последнего компонента.
  /// Цикл поднимается, пока не найдёт узел или симлинк, и дописывает снятый хвост.
  static const _posixCanonical = r'''
set -f
p=__PATH__
suffix=
while true; do
  if [ -e "$p" ] || [ -L "$p" ]; then
    base=$(readlink -f -- "$p") || exit 1
    printf '%s%s\n' "$base" "$suffix"
    exit 0
  fi
  case "$p" in
    */*) ;;
    *) printf '%s%s\n' "$p" "$suffix"; exit 0 ;;
  esac
  name=${p##*/}
  parent=${p%/*}
  if [ -z "$parent" ]; then parent=/; fi
  if [ "$parent" = "$p" ]; then
    printf '%s%s\n' "$p" "$suffix"
    exit 0
  fi
  suffix="/$name$suffix"
  p=$parent
done
''';

  static const _canonicalPs = r'''
$ErrorActionPreference = 'Stop'
$p = __PATH__
if ($p -eq '~') {
  if (-not $env:USERPROFILE) { exit 1 }
  $p = $env:USERPROFILE
} elseif ($p.StartsWith('~/') -or $p.StartsWith('~\')) {
  if (-not $env:USERPROFILE) { exit 1 }
  $p = Join-Path $env:USERPROFILE $p.Substring(2)
}
if (-not [IO.Path]::IsPathRooted($p)) {
  $p = Join-Path (Get-Location).ProviderPath $p
}
$suffix = ''
while ($true) {
  if (Test-Path -LiteralPath $p) {
    $base = (Resolve-Path -LiteralPath $p).ProviderPath
    [Console]::Out.WriteLine((($base + $suffix) -replace '\\', '/'))
    exit 0
  }
  $parent = Split-Path -Path $p -Parent
  if ([string]::IsNullOrEmpty($parent) -or $parent -eq $p) {
    [Console]::Out.WriteLine((($p + $suffix) -replace '\\', '/'))
    exit 0
  }
  $name = Split-Path -Path $p -Leaf
  $suffix = '/' + $name + $suffix
  $p = $parent
}
''';

  /// Канонический путь существующего каталога. `cd` и `pwd -P` раскрывают `~` и симлинки.
  /// Для отсутствующего пути команда завершается ошибкой: вызывающий берёт лексическую форму.
  String realpath(String path) => _windows
      ? powershell(
          '\$p = ${psQuote(path)}; '
          'if (-not (Test-Path -LiteralPath \$p)) { exit 1 }; '
          '[Console]::Out.Write((Resolve-Path -LiteralPath \$p).ProviderPath)',
        )
      : 'if [ -d ${quotePath(path)} ]; then cd -- ${quotePath(path)} && pwd -P; else false; fi';

  /// Первый существующий файл из списка. Порядок списка — порядок проверки; вывод — путь найденного файла.
  String firstFile(List<String> paths) {
    if (_windows) {
      final list = [for (final p in paths) psQuote(p)].join(',');
      return powershell(
        'foreach (\$p in @($list)) { if (Test-Path -LiteralPath \$p -PathType Leaf) { [Console]::Out.Write(\$p); exit 0 } }; exit 1',
      );
    }
    // Вложенные if без exit: первый путь проверяется самым внешним условием.
    var script = 'false';
    for (final p in paths.reversed) {
      final quoted = quotePath(p);
      script = 'if [ -f $quoted ]; then echo $quoted; else $script; fi';
    }
    return script;
  }

  String hostInfo() => _windows
      ? powershell('$_consoleUtf8$_hostInfoPs')
      : 'uname -a 2>/dev/null; echo "user=\$(id -un 2>/dev/null)"; echo "cwd=\$(pwd)"; echo "shell=\${SHELL:-sh}"';

  static const _hostInfoPs = r'''
'os=' + [Environment]::OSVersion.VersionString
'user=' + [Environment]::UserName
'cwd=' + (Get-Location).Path
''';

  /// Квотирование пути для posix: `~` и `~/...` раскрываются через `$HOME`, остальное — в одинарных кавычках.
  String quotePath(String value) {
    if (value == '~') return '"\$HOME"';
    if (value.startsWith('~/')) {
      return '"\$HOME"/${shQuote(value.replaceFirst('~', ''))}';
    }
    return shQuote(value);
  }

  /// Смена каталога: `cd /d "..."` в cmd, `cd` с раскрытием `~` в posix.
  String cd(String path) =>
      _windows ? 'cd /d ${_winPath(path)}' : 'cd ${quotePath(path)}';

  /// Список каталога. На Windows через PowerShell: `dir` пишет имена в OEM-кодировке, а не в UTF-8.
  String listDir(String path) => _windows
      ? powershell(
          '$_consoleUtf8${_listDirPs.replaceAll('__PATH__', psQuote(path))}',
        )
      : 'ls -la -- ${quotePath(path)}';

  static const _listDirPs = r'''
Get-ChildItem -Force -LiteralPath __PATH__ -ErrorAction Stop |
  ForEach-Object { '{0} {1,12} {2}' -f $_.LastWriteTime.ToString('yyyy-MM-dd HH:mm'), $(if ($_.PSIsContainer) { '<dir>' } else { $_.Length }), $_.Name }
''';

  /// Каталог для файлового менеджера. Формат вывода описан у [BrowseDirOp].
  ///
  /// На POSIX имена перебирает сама оболочка: глобы `./*`, `./.[!.]*` и
  /// `./..?*` покрывают все записи, включая скрытые, не запуская процесс на
  /// каждый файл. Ошибки кодируются маркером `PW_BROWSE:`, чтобы локализация
  /// `cd` не влияла на разбор.
  String browseDir(String path) => _windows
      ? powershell(
          '$_consoleUtf8${_browseDirPs.replaceAll('__PATH__', psQuote(path))}',
        )
      : _browseDirPosix.replaceAll('__PATH__', quotePath(path));

  static const _browseDirPosix = r'''
p=__PATH__
if [ ! -e "$p" ] && [ ! -L "$p" ]; then echo 'PW_BROWSE:not_found' >&2; exit 10; fi
if [ ! -d "$p" ]; then echo 'PW_BROWSE:not_a_directory' >&2; exit 11; fi
if [ ! -r "$p" ] || [ ! -x "$p" ]; then echo 'PW_BROWSE:permission_denied' >&2; exit 12; fi
cd -- "$p" || { echo 'PW_BROWSE:permission_denied' >&2; exit 12; }
printf '@@@\t%s\000' "$(pwd -P)" || exit 13
for f in ./* ./.[!.]* ./..?*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  n=${f#./}
  if [ -d "$f" ]; then k=D; elif [ -L "$f" ]; then k=L; elif [ -f "$f" ]; then k=F; else k=O; fi
  if [ -L "$f" ]; then s=1; else s=0; fi
  case "$n" in .*) h=1;; *) h=0;; esac
  if [ -d "$f" ]; then
    if [ -r "$f" ] && [ -x "$f" ]; then r=1; else r=0; fi
  else
    if [ -r "$f" ]; then r=1; else r=0; fi
  fi
  printf '%s\t%s\t%s\t%s\t%s\000' "$k" "$r" "$s" "$h" "$n"
done
exit 0
''';

  static const _browseDirPs = r'''
$ErrorActionPreference = 'Stop'
$p = __PATH__
if (-not (Test-Path -LiteralPath $p)) { [Console]::Error.WriteLine('PW_BROWSE:not_found'); exit 10 }
if (-not (Test-Path -LiteralPath $p -PathType Container)) { [Console]::Error.WriteLine('PW_BROWSE:not_a_directory'); exit 11 }
try { $items = @(Get-ChildItem -Force -LiteralPath $p -ErrorAction Stop) }
catch { [Console]::Error.WriteLine('PW_BROWSE:permission_denied'); exit 12 }
$resolved = (Resolve-Path -LiteralPath $p).ProviderPath -replace '\\', '/'
[Console]::Out.Write("@@@`t$resolved`0")
foreach ($item in $items) {
  $isDir = [bool]$item.PSIsContainer
  $isLink = $null -ne $item.LinkType
  if ($isDir) { $kind = 'D' } elseif ($isLink) { $kind = 'L' } else { $kind = 'F' }
  if ($isLink) { $link = '1' } else { $link = '0' }
  if (($item.Attributes -band [IO.FileAttributes]::Hidden) -ne 0) { $hidden = '1' } else { $hidden = '0' }
  $readable = '1'
  if ($isDir) {
    try {
      $entries = [IO.Directory]::EnumerateFileSystemEntries($item.FullName).GetEnumerator()
      try { [void]$entries.MoveNext() } finally { $entries.Dispose() }
    } catch { $readable = '0' }
  }
  [Console]::Out.Write("$kind`t$readable`t$link`t$hidden`t$($item.Name)`0")
}
''';

  /// Чтение текстового файла по строкам. Вывод: заголовок с числом строк и байтов, строки с номерами
  /// и хвост с точными аргументами продолжения. Строки и байты считает сам Host, поэтому файл любого
  /// размера читается без загрузки целиком в модель. Бинарные файлы (есть байт NUL) не читаются.
  ///
  /// Курсор: строка [offset] (с 1), не больше [limit] строк и [chunkBytes] байтов за вызов.
  /// Строка длиннее [lineBytes] режется; продолжение — через [byteOffset] (байт внутри строки [offset]).
  /// Ошибки скрипта read_file. Текст одинаковый на POSIX и Windows, и парсер вывода узнаёт его по этим строкам.
  static const readFileNotReadableMessage = 'not a readable regular file';
  static const readFileBinaryMessage = 'binary file, cannot be read as text';

  /// Границы символов UTF-8 соблюдаются, поэтому курсор всегда указывает на начало символа.
  String readFile(
    String path, {
    required int offset,
    required int byteOffset,
    required int limit,
    required int chunkBytes,
    required int lineBytes,
  }) {
    if (_windows) {
      final script = _readFilePs
          .replaceAll('__PATH__', psQuote(path))
          .replaceAll('__OFFSET__', '$offset')
          .replaceAll('__BYTEOFFSET__', '$byteOffset')
          .replaceAll('__LIMIT__', '$limit')
          .replaceAll('__CHUNKBYTES__', '$chunkBytes')
          .replaceAll('__LINEBYTES__', '$lineBytes')
          .replaceAll('__NOTREADABLE__', readFileNotReadableMessage)
          .replaceAll('__BINARY__', readFileBinaryMessage);
      return powershell(script);
    }
    final p = quotePath(path);
    return 'if [ ! -f $p ] || [ ! -r $p ]; then echo "$readFileNotReadableMessage" >&2; false; '
        "elif LC_ALL=C tr -d '\\000' < $p | cmp -s - $p; then "
        'LC_ALL=C awk -v off=$offset -v boff=$byteOffset -v lim=$limit '
        '-v chunk=$chunkBytes -v lcap=$lineBytes -v size="\$(wc -c < $p)" '
        "'$_readFileAwk' $p; "
        'else echo "$readFileBinaryMessage" >&2; false; fi';
  }

  /// Тот же алгоритм, что и в [_readFilePs]: байтовый курсор, режим LC_ALL=C.
  static const _readFileAwk = r'''
BEGIN {
  for (i = 128; i < 192; i++) cont[sprintf("%c", i)] = 1
  nextLine = off; nextByte = boff; nextLen = 0
}
NR < off || stop { next }
{
  line = $0; len = length(line); b = (NR == off) ? boff : 0
  while (b < len && (substr(line, b + 1, 1) in cont)) b++
  rest = len - b; take = 0
  if (rest > 0) {
    take = rest
    if (take > lcap) take = lcap
    if (take > chunk - used) take = chunk - used
    if (b + take < len) {
      while (take > 0 && (substr(line, b + take + 1, 1) in cont)) take--
    }
    if (take <= 0) { stop = 1; next }
  }
  prefix = (b == 0) ? NR ": " : NR " (from byte " b "): "
  out = out prefix substr(line, b + 1, take) "\n"
  used += take; shown++
  if (b + take < len) {
    nextLine = NR; nextByte = b + take; nextLen = len; stop = 1
  } else {
    nextLine = NR + 1; nextByte = 0
    if (shown >= lim || used >= chunk) stop = 1
  }
}
END {
  printf "[file: %d lines, %d bytes]\n", NR, size + 0
  if (off > NR) { printf "[offset %d is beyond the end of the file (%d lines)]\n", off, NR; exit }
  printf "%s", out
  if (nextLine > NR) print "[end of file]"
  else if (nextByte == 0) printf "[more: continue with offset=%d]\n", nextLine
  else printf "[line %d is cut at byte %d of %d bytes: continue with offset=%d byte_offset=%d]\n", nextLine, nextByte, nextLen, nextLine, nextByte
}
''';

  static const _readFilePs = r'''
$p = __PATH__
if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { [Console]::Error.WriteLine('__NOTREADABLE__'); exit 1 }
$d = [IO.File]::ReadAllBytes($p)
if ([Array]::IndexOf($d, [byte]0) -ge 0) { [Console]::Error.WriteLine('__BINARY__'); exit 1 }
$off = __OFFSET__; $boff = __BYTEOFFSET__; $lim = __LIMIT__; $chunk = __CHUNKBYTES__; $lcap = __LINEBYTES__
$n = $d.Length
$enc = [Text.Encoding]::UTF8
$body = New-Object IO.MemoryStream
$lineNo = 0; $pos = 0; $used = 0; $shown = 0; $stop = $false
$nextLine = $off; $nextByte = 0; $nextLen = 0
while ($pos -lt $n) {
  $i = [Array]::IndexOf($d, [byte]10, $pos)
  $e = if ($i -lt 0) { $n } else { $i }
  $s = $pos; $pos = $e + 1; $lineNo++
  if ($lineNo -lt $off -or $stop) { continue }
  $len = $e - $s
  $b = if ($lineNo -eq $off) { $boff } else { 0 }
  if ($b -gt $len) { $b = $len }
  while ($b -lt $len -and (($d[$s + $b] -band 0xC0) -eq 0x80)) { $b++ }
  $rest = $len - $b; $take = 0
  if ($rest -gt 0) {
    $take = [Math]::Min([Math]::Min($rest, $lcap), $chunk - $used)
    if ($b + $take -lt $len) {
      while ($take -gt 0 -and (($d[$s + $b + $take] -band 0xC0) -eq 0x80)) { $take-- }
    }
    if ($take -le 0) { $stop = $true; continue }
  }
  $prefix = if ($b -eq 0) { "$lineNo: " } else { "$lineNo (from byte $b): " }
  $pb = $enc.GetBytes($prefix); $body.Write($pb, 0, $pb.Length)
  $body.Write($d, $s + $b, $take); $body.WriteByte(10)
  $used += $take; $shown++
  if ($b + $take -lt $len) {
    $nextLine = $lineNo; $nextByte = $b + $take; $nextLen = $len; $stop = $true
  } else {
    $nextLine = $lineNo + 1; $nextByte = 0
    if ($shown -ge $lim -or $used -ge $chunk) { $stop = $true }
  }
}
$total = $lineNo
$out = New-Object IO.MemoryStream
function Put([string]$t) { $bytes = $enc.GetBytes($t); $out.Write($bytes, 0, $bytes.Length) }
Put "[file: $total lines, $n bytes]`n"
if ($off -gt $total) {
  Put "[offset $off is beyond the end of the file ($total lines)]`n"
} else {
  $arr = $body.ToArray(); $out.Write($arr, 0, $arr.Length)
  if ($nextLine -gt $total) { Put "[end of file]`n" }
  elseif ($nextByte -eq 0) { Put "[more: continue with offset=$nextLine]`n" }
  else { Put "[line $nextLine is cut at byte $nextByte of $nextLen bytes: continue with offset=$nextLine byte_offset=$nextByte]`n" }
}
$o = [Console]::OpenStandardOutput()
$bytes = $out.ToArray(); $o.Write($bytes, 0, $bytes.Length); $o.Flush()
''';

  String readFileOrEmpty(String path) => _windows
      ? 'type ${_winPath(path)}'
      : 'cat -- ${quotePath(path)} 2>/dev/null';

  /// Поиск по содержимому: `file:line:text`, не больше 300 строк. Хвост сообщает, что результаты обрезаны.
  /// Каталог `.git` пропускается. Регистр учитывается на обеих ОС; регулярное выражение — грубо
  /// то же (BRE на POSIX, .NET на Windows).
  String grep(String pattern, String path) {
    if (_windows) {
      return powershell(
        '$_consoleUtf8${_grepPs.replaceAll('__PATH__', psQuote(path)).replaceAll('__PATTERN__', psQuote(pattern))}',
      );
    }
    final p = quotePath(path);
    return 'if [ ! -e $p ]; then echo "no such file or directory" >&2; false; else '
        'grep -rIn --exclude-dir=.git -m 200 -e ${shQuote(pattern)} -- $p 2>/dev/null '
        "| awk 'NR <= 300 { print } NR == 301 { print \"[more matches not shown: narrow the pattern or path]\" }'; fi";
  }

  static const _grepPs = r'''
if (-not (Test-Path -LiteralPath __PATH__)) { [Console]::Error.WriteLine('no such file or directory'); exit 1 }
$r = @(Get-ChildItem -LiteralPath __PATH__ -Recurse -File -Force -ErrorAction SilentlyContinue |
  Where-Object { $_.FullName -notmatch '[\\/]\.git[\\/]' } |
  Select-String -Pattern __PATTERN__ -CaseSensitive -ErrorAction SilentlyContinue |
  Select-Object -First 301)
$r | Select-Object -First 300 | ForEach-Object { '{0}:{1}:{2}' -f $_.Path, $_.LineNumber, $_.Line }
if ($r.Count -gt 300) { '[more matches not shown: narrow the pattern or path]' }
''';

  String which(String name) =>
      _windows ? 'where ${_winPath(name)}' : 'command -v ${shQuote(name)}';

  /// Первые [maxBytes] файла. На Windows читает текст в UTF-8 и обрезает по символам.
  String readHead(String path, {required int maxBytes}) => _windows
      ? powershell(
          '$_consoleUtf8'
          '\$t = [IO.File]::ReadAllText(${psQuote(path)}); '
          'if (\$t.Length -gt $maxBytes) { \$t = \$t.Substring(0, $maxBytes) }; '
          '[Console]::Out.Write(\$t)',
        )
      : 'head -c $maxBytes -- ${quotePath(path)}';

  /// Тела SKILL.md из каталогов skills. Формат вывода: `@@@ <путь>` и затем текст файла.
  String scanSkills(List<String> dirs, {required int maxBytes}) {
    if (_windows) {
      final list = [for (final d in dirs) psQuote(d)].join(',');
      return powershell(
        '$_consoleUtf8'
        'foreach (\$d in @($list)) { '
        'if (Test-Path -LiteralPath \$d -PathType Container) { '
        'Get-ChildItem -LiteralPath \$d -Directory -ErrorAction SilentlyContinue | ForEach-Object { '
        '\$f = Join-Path \$_.FullName "SKILL.md"; '
        'if (Test-Path -LiteralPath \$f -PathType Leaf) { '
        '\$t = [IO.File]::ReadAllText(\$f); '
        'if (\$t.Length -gt $maxBytes) { \$t = \$t.Substring(0, $maxBytes) }; '
        '[Console]::Out.Write("@@@ " + \$f + "`n" + \$t + "`n") } } } }',
      );
    }
    final globs = [for (final dir in dirs) '${quotePath(dir)}/*/SKILL.md']
        .join(' ');
    // Последняя отсутствующая папка не должна делать весь скан неуспешным:
    // `for` возвращает код последней итерации, а не общий результат.
    return 'for f in $globs; do [ -f "\$f" ] && { echo "@@@ \$f"; head -c $maxBytes "\$f"; echo; }; done; exit 0';
  }

  static const _consoleUtf8 =
      '[Console]::OutputEncoding = [Text.Encoding]::UTF8; ';

  /// mtime: секунды на POSIX, тики на Windows. На POSIX `-L`: для симлинка берётся mtime цели, а не ссылки.
  String statMtime(String path) => _windows
      ? powershell(
          '(Get-Item -LiteralPath ${psQuote(path)}).LastWriteTimeUtc.Ticks',
        )
      : _posixMtime(quotePath(path));

  String _posixMtime(String target) =>
      'stat -L -c %Y -- $target 2>/dev/null || stat -L -f %m -- $target';

  /// PowerShell-скрипт в `-EncodedCommand` (UTF-16LE, base64): не зависит от кавычек cmd и shell.
  String powershell(String script) {
    final units = script.codeUnits;
    final bytes = <int>[];
    for (final unit in units) {
      bytes
        ..add(unit & 0xff)
        ..add(unit >> 8);
    }
    return 'powershell -NoProfile -NonInteractive -EncodedCommand ${base64.encode(bytes)}';
  }

  /// Запись файла. Содержимое передаётся на stdin процесса (см. `HostRuntime.run`), а не в команде,
  /// поэтому размер файла ограничен только местом на диске и памятью.
  ///
  /// Защиты: [expectedMtime] — значение [statMtime], снятое ДО чтения файла. Если файл изменился
  /// (например, пока пользователь подтверждал правку), запись не выполняется. null означает,
  /// что файла не должно быть. Старая версия копируется в [backupPath]; если копия не создалась,
  /// запись тоже не выполняется.
  String writeFile(
    String path, {
    required String backupPath,
    String? expectedMtime,
  }) {
    if (_windows) {
      final target = path.replaceAll('/', '\\');
      final cut = target.lastIndexOf('\\');
      final dir = cut <= 0 ? '.' : target.replaceRange(cut, null, '');
      final guard = expectedMtime == null
          ? _psAbsentGuard
          : _psMtimeGuard.replaceAll('__MTIME__', expectedMtime);
      return powershell(
        _writeFilePs
            .replaceAll('__GUARD__', guard)
            .replaceAll('__TARGET__', psQuote(target))
            .replaceAll('__DIR__', psQuote(dir))
            .replaceAll(
              '__BACKUP__',
              psQuote(backupPath.replaceAll('/', '\\')),
            ),
      );
    }
    return _posixWrite(
      path,
      backupPath: backupPath,
      expectedMtime: expectedMtime,
    );
  }

  /// Атомарная запись: содержимое пишется во временный файл в каталоге цели, затем `mv` подменяет цель
  /// целиком. Новый inode, и при обрыве записи цель не обрезается. Симлинк разрешается, запись идёт
  /// в его цель, сама ссылка остаётся. Права и владелец переносятся с оригинала. Жёсткие ссылки
  /// не поддерживаются: `mv` отвязал бы их от файла, поэтому запись отказывается.
  /// Проверка mtime выполняется дважды: до бэкапа и непосредственно перед `mv`.
  String _posixWrite(
    String path, {
    required String backupPath,
    String? expectedMtime,
  }) {
    final p = quotePath(path);
    final b = quotePath(backupPath);
    final targetMtime = _posixMtime(r'"$T"');
    final check = expectedMtime == null
        ? r'[ ! -e "$T" ] || fail "file appeared after it was read"'
        : '[ -f "\$T" ] && [ "\$($targetMtime)" = ${shQuote(expectedMtime)} ] || fail "file changed after it was read"';
    return [
      r'fail() { echo "$1; nothing was written" >&2; exit 1; }',
      'meta=',
      'T=$p',
      r'if [ -L "$T" ]; then T=$(readlink -f -- "$T") && [ -n "$T" ] || fail "cannot resolve the symbolic link"; fi',
      r'mkdir -p -- "$(dirname -- "$T")" || fail "cannot create the directory"',
      'check() { $check; }',
      'check',
      r'if [ -f "$T" ]; then',
      r'  [ -w "$T" ] || fail "file is not writable"',
      r'  [ "$(stat -c %h -- "$T" 2>/dev/null || stat -f %l -- "$T")" = 1 ] || fail "file has other hard links, and an atomic write would break them"',
      r'  meta=$(stat -c %a:%u:%g -- "$T" 2>/dev/null || stat -f %Lp:%u:%g -- "$T") || fail "cannot read the file attributes"',
      '  cp -p -- "\$T" $b || fail "backup failed"',
      'fi',
      r'tmp=$(dirname -- "$T")/.$(basename -- "$T").pw-tmp.$$',
      r'''trap 'rm -f -- "$tmp"' EXIT''',
      r'( set -C; cat > "$tmp" ) || fail "cannot create the temporary file (the directory is not writable or the disk is full)"',
      r'if [ -n "$meta" ]; then',
      r'  mode=${meta%%:*}; rest=${meta#*:}; uid=${rest%%:*}; gid=${meta##*:}',
      r'  chmod "$mode" -- "$tmp" || fail "cannot set the file mode"',
      r'  [ "$(stat -c %u:%g -- "$tmp" 2>/dev/null || stat -f %u:%g -- "$tmp")" = "$uid:$gid" ] || chown "$uid:$gid" -- "$tmp" || fail "cannot keep the file owner"',
      'fi',
      'check',
      r'mv -f -- "$tmp" "$T" || fail "cannot replace the file (permissions or sticky directory)"',
    ].join('\n');
  }

  static const _psAbsentGuard =
      r'''if (Test-Path -LiteralPath $p) { [Console]::Error.WriteLine('file appeared after it was read; nothing was written'); exit 1 }''';

  static const _psMtimeGuard =
      r'''if (-not (Test-Path -LiteralPath $p -PathType Leaf) -or (Get-Item -LiteralPath $p).LastWriteTimeUtc.Ticks -ne __MTIME__) { [Console]::Error.WriteLine('file changed after it was read; nothing was written'); exit 1 }''';

  /// Атомарная запись: временный файл в каталоге цели, затем File.Replace (старая версия уходит
  /// в бэкап, права и ACL цели сохраняются) или File.Move для нового файла.
  static const _writeFilePs = r'''
$p = __TARGET__
$dir = __DIR__
$tmp = Join-Path $dir ('.' + [IO.Path]::GetFileName($p) + '.pw-tmp.' + [Guid]::NewGuid().ToString('N'))
__GUARD__
New-Item -ItemType Directory -Force -Path $dir | Out-Null
$in = [Console]::OpenStandardInput()
$ms = New-Object IO.MemoryStream
$in.CopyTo($ms)
try {
  [IO.File]::WriteAllBytes($tmp, $ms.ToArray())
  __GUARD__
  if (Test-Path -LiteralPath $p -PathType Leaf) { [IO.File]::Replace($tmp, $p, __BACKUP__) } else { [IO.File]::Move($tmp, $p) }
} finally {
  if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
}
''';

  String _winPath(String value) => '"${value.replaceAll('"', '')}"';
}
