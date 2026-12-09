import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/host/host_capture.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/local_host_runtime.dart';
import 'package:pw_agent/host/virtual/virtual_op_executor.dart';
import 'package:virtual_host/virtual_host.dart';

/// Паритет виртуального исполнителя с реальным POSIX-скриптом [LocalHostRuntime] на Linux.
///
/// Одни и те же файлы кладутся в настоящий временный каталог и в виртуальную ФС под тем же абсолютным
/// путём. Каждая операция выполняется в обоих местах, а код выхода и вывод сравниваются. Так проверяется
/// то, что инструменты реально разбирают: текст, а не внутренняя модель.
///
/// Пропускается вне Linux: скрипты рассчитаны на POSIX-утилиты (awk, cmp, stat -c).
void main() {
  final skip = Platform.isLinux ? false : 'паритет проверяется только на Linux';

  group('паритет с POSIX-скриптами', () {
    late Directory temp;
    late String base;
    late LocalHostRuntime real;
    late VirtualFs fs;
    late VirtualOpExecutor virtual;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('pw_parity');
      base = temp.resolveSymbolicLinksSync();
      real = LocalHostRuntime(os: HostOs.posix);
      fs = VirtualFs(InMemoryVfsStore(), clock: () => 1700000000);
      virtual = VirtualOpExecutor(fs, const VirtualProfile());
    });

    tearDown(() => temp.deleteSync(recursive: true));

    /// Пишет файл и в реальную ФС, и в виртуальную. Mtime реального файла приводится к [_mtime].
    Future<void> file(String relative, List<int> bytes) async {
      final realFile = File('$base/$relative')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes)
        ..setLastModifiedSync(
          DateTime.fromMillisecondsSinceEpoch(_mtime * 1000, isUtc: true),
        );
      await fs.mkdir(realFile.parent.path, recursive: true);
      await fs.writeBytes('$base/$relative', Uint8List.fromList(bytes));
    }

    /// Создаёт пустой каталог в обеих файловых системах.
    Future<void> dir(String relative) async {
      Directory('$base/$relative').createSync(recursive: true);
      await fs.mkdir('$base/$relative', recursive: true);
    }

    /// Сравнивает результат реальной команды и виртуальной по коду выхода и обоим потокам.
    /// Возвращает описание расхождения или null, если результаты совпали.
    ///
    /// [normalizeOutput] нужен для операций, чей текстовый формат намеренно
    /// отличается префиксом: `find` печатает `./`, а виртуальный Host — путь
    /// от корня workspace.
    Future<String?> parityMismatch(
      HostOp op, {
      Uint8List? stdin,
      String? cwd,
      bool compareStderr = true,
      bool sortLines = false,
      String Function(String output)? normalizeOutput,
    }) async {
      final actual = await captureOp(real, op, cwd: cwd ?? base, stdin: stdin);
      final expected = await virtual.execute(
        op,
        cwd: cwd ?? base,
        stdin: stdin,
      );
      final expectedOut = utf8.decode(expected.stdout, allowMalformed: true);
      final expectedErr = utf8.decode(expected.stderr, allowMalformed: true);
      final actualOut = normalizeOutput?.call(actual.stdout) ?? actual.stdout;
      final expectedNormalized =
          normalizeOutput?.call(expectedOut) ?? expectedOut;
      final differences = [
        if (expected.exitCode != actual.exitCode)
          'код выхода: виртуальный ${expected.exitCode}, реальный ${actual.exitCode}',
        if (sortLines
            ? _sorted(expectedNormalized) != _sorted(actualOut)
            : expectedNormalized != actualOut)
          'вывод: виртуальный «$expectedOut», реальный «${actual.stdout}»',
        if (compareStderr && expectedErr != actual.stderr)
          'stderr: виртуальный «$expectedErr», реальный «${actual.stderr}»',
      ];
      if (differences.isEmpty) return null;
      return '${op.label}: ${differences.join('; ')}';
    }

    test('stat файла, каталога и отсутствующего пути', () async {
      await file('s/f.txt', [1, 2, 3]);
      // Создание файла меняет mtime каталога, поэтому фиксируем его отдельно.
      await Process.run('touch', ['-d', '@$_mtime', '$base/s']);
      expect(await parityMismatch(StatOp('$base/s/f.txt')), isNull);
      expect(await parityMismatch(StatOp('$base/s')), isNull);
      expect(await parityMismatch(StatOp('$base/none')), isNull);
    });

    test('make_dir создаёт каталог и родителей', () async {
      final op = MakeDirOp('$base/mk/a/b');
      expect(await parityMismatch(op), isNull);
      expect(Directory('$base/mk/a/b').existsSync(), isTrue);
      expect(await fs.stat('$base/mk/a/b'), isNotNull);
      // Повторный вызов идемпотентен, как `mkdir -p`.
      final repeated = await parityMismatch(op);
      expect(repeated, isNull);
    });

    test('delete_file удаляет файл и отвергает отсутствующий путь', () async {
      await file('del/a.txt', [1, 2, 3]);
      expect(await parityMismatch(DeleteFileOp('$base/del/a.txt')), isNull);
      expect(File('$base/del/a.txt').existsSync(), isFalse);
      final missingAgain = await parityMismatch(
        DeleteFileOp('$base/del/a.txt'),
      );
      expect(missingAgain, isNull);
    });

    test('move_path переносит файл и уважает overwrite', () async {
      await file('mv/a.txt', [1, 2, 3]);
      expect(
        await parityMismatch(MovePathOp('$base/mv/a.txt', '$base/mv/b.txt')),
        isNull,
      );
      expect(await File('$base/mv/b.txt').readAsBytes(), [1, 2, 3]);

      await file('mv/c.txt', [4]);
      expect(
        await parityMismatch(MovePathOp('$base/mv/c.txt', '$base/mv/b.txt')),
        isNull,
      );
      expect(
        await parityMismatch(
          MovePathOp('$base/mv/c.txt', '$base/mv/b.txt', overwrite: true),
        ),
        isNull,
      );
    });

    test('copy_path копирует файл и уважает overwrite', () async {
      await file('cp/a.txt', [1, 2, 3]);
      expect(
        await parityMismatch(CopyPathOp('$base/cp/a.txt', '$base/cp/b.txt')),
        isNull,
      );
      expect(await File('$base/cp/b.txt').readAsBytes(), [1, 2, 3]);

      await file('cp/c.txt', [4]);
      expect(
        await parityMismatch(CopyPathOp('$base/cp/c.txt', '$base/cp/b.txt')),
        isNull,
      );
      expect(
        await parityMismatch(
          CopyPathOp('$base/cp/c.txt', '$base/cp/b.txt', overwrite: true),
        ),
        isNull,
      );
    });

    test('glob ищет файлы по имени, а не по содержимому', () async {
      await file('gl/a.txt', [1]);
      await file('gl/sub/b.txt', [2]);
      await file('gl/sub/c.md', [3]);
      expect(await parityMismatch(GlobOp('*.txt', '$base/gl')), isNull);
      expect(await parityMismatch(GlobOp('*.md', '$base/gl')), isNull);
    });

    test('firstFile возвращает первый файл из списка по порядку', () async {
      await file('ff/b.txt', [1]);
      await file('ff/c.txt', [1]);
      expect(
        await parityMismatch(
          FirstFileOp([
            '$base/ff',
            '$base/ff/none',
            '$base/ff/b.txt',
            '$base/ff/c.txt',
          ]),
        ),
        isNull,
      );
      expect(
        await parityMismatch(FirstFileOp(['$base/ff', '$base/ff/none'])),
        isNull,
      );
    });

    test('ls -la: список записей совпадает, тип и имя', () async {
      await file('ls/a.txt', [1]);
      await file('ls/dir/inner.txt', [1, 2]);
      final actual = await captureOp(real, ListDirOp('$base/ls'), cwd: base);
      final expected = await virtual.execute(ListDirOp('$base/ls'), cwd: base);
      expect(expected.exitCode, actual.exitCode);
      expect(
        _lsSignature(utf8.decode(expected.stdout)),
        _lsSignature(actual.stdout),
      );
      final missing = await virtual.execute(ListDirOp('$base/none'), cwd: base);
      expect(missing.exitCode, 2);
    });

    test('browse_dir: каталог, файл и скрытая папка совпадают', () async {
      await file('bd/a.txt', [1]);
      await dir('bd/sub');
      await dir('bd/.git');
      await file('bd/target.txt', [1]);
      Link('$base/bd/link-file').createSync('$base/bd/target.txt');
      await fs.symlink('$base/bd/target.txt', '$base/bd/link-file');
      Link('$base/bd/link-dir').createSync('$base/bd/sub');
      await fs.symlink('$base/bd/sub', '$base/bd/link-dir');
      Link('$base/bd/dangling').createSync('$base/bd/missing');
      await fs.symlink('$base/bd/missing', '$base/bd/dangling');
      final actual = await captureOp(real, BrowseDirOp('$base/bd'), cwd: base);
      final expected = await virtual.execute(
        BrowseDirOp('$base/bd'),
        cwd: base,
      );
      expect(expected.exitCode, actual.exitCode);
      final actualDirectory = HostDirectory.fromWire(
        actual.stdout,
        windows: false,
      );
      final expectedDirectory = HostDirectory.fromWire(
        utf8.decode(expected.stdout),
        windows: false,
      );
      expect(
        _browseSignature(expectedDirectory),
        _browseSignature(actualDirectory),
      );
    });

    test('browse_dir: отсутствующий путь и файл дают одинаковый код', () async {
      await file('bd2/file.txt', [1]);
      expect(await parityMismatch(BrowseDirOp('$base/none')), isNull);
      expect(await parityMismatch(BrowseDirOp('$base/bd2/file.txt')), isNull);
    });

    group('read_file', () {
      setUp(() async {
        await file(
          'rf/plain.txt',
          utf8.encode('line one\nline two\nhéllo wörld\n'),
        );
        await file('rf/noeol.txt', utf8.encode('a\nb'));
        await file('rf/empty.txt', const []);
        await file('rf/long.txt', utf8.encode('${'ж' * 20}\nshort\n'));
        await file('rf/bin.dat', [0x41, 0, 0x42, 0x0a]);
      });

      ReadFileOp read(
        String name, {
        int offset = 1,
        int byteOffset = 0,
        int limit = 2000,
        int chunkBytes = 60000,
        int lineBytes = 2000,
      }) => ReadFileOp(
        '$base/rf/$name',
        offset: offset,
        byteOffset: byteOffset,
        limit: limit,
        chunkBytes: chunkBytes,
        lineBytes: lineBytes,
      );

      // Операции строятся внутри теста: [base] задаётся в setUp, а не при описании группы.
      final cases = <(String, ReadFileOp Function())>[
        ('весь файл', () => read('plain.txt')),
        ('файл без перевода строки', () => read('noeol.txt')),
        ('пустой файл', () => read('empty.txt')),
        ('смещение за концом', () => read('plain.txt', offset: 99)),
        ('лимит строк', () => read('plain.txt', limit: 1)),
        ('лимит байтов', () => read('plain.txt', chunkBytes: 10)),
        ('строка режется по lineBytes', () => read('long.txt', lineBytes: 7)),
        (
          'резка внутри многобайтового символа',
          () => read('long.txt', lineBytes: 5),
        ),
        (
          'продолжение с byte_offset',
          () => read('long.txt', byteOffset: 8, lineBytes: 7),
        ),
        (
          'продолжение с середины строки и смещения',
          () => read('long.txt', offset: 1, byteOffset: 30),
        ),
      ];
      for (final (title, op) in cases) {
        test(title, () async => expect(await parityMismatch(op()), isNull));
      }

      test(
        'бинарный файл: одинаковая ошибка',
        () async => expect(await parityMismatch(read('bin.dat')), isNull),
      );
      test(
        'отсутствующий файл: одинаковая ошибка',
        () async => expect(await parityMismatch(read('none.txt')), isNull),
      );
      test(
        'каталог вместо файла: одинаковая ошибка',
        () async => expect(await parityMismatch(read('')), isNull),
      );
    });

    test(
      'cat (ReadRawOp) и head -c (ReadHeadOp) совпадают с реальными',
      () async {
        await file('raw/a.txt', utf8.encode('hello world\n'));
        expect(
          await parityMismatch(
            ReadRawOp('$base/raw/a.txt'),
            compareStderr: false,
          ),
          isNull,
        );
        expect(
          await parityMismatch(
            ReadRawOp('$base/raw/none'),
            compareStderr: false,
          ),
          isNull,
        );
        expect(
          await parityMismatch(
            ReadHeadOp('$base/raw/a.txt', maxBytes: 5),
            compareStderr: false,
          ),
          isNull,
        );
        expect(
          await parityMismatch(
            ReadHeadOp('$base/raw/none', maxBytes: 5),
            compareStderr: false,
          ),
          isNull,
        );
      },
    );

    test('scan skills: порядок, скрытые каталоги и код выхода', () async {
      await file('sk/dir/beta/SKILL.md', utf8.encode('beta body'));
      await file(
        'sk/dir/alpha/SKILL.md',
        utf8.encode('alpha body that is long'),
      );
      await file('sk/dir/.hidden/SKILL.md', utf8.encode('hidden'));
      await file('sk/dir/plain.txt', utf8.encode('not a skill'));
      expect(
        await parityMismatch(ScanSkillsOp(['$base/sk/dir'], maxBytes: 10)),
        isNull,
      );
      expect(
        await parityMismatch(ScanSkillsOp(['$base/sk/missing'], maxBytes: 10)),
        isNull,
      );
      expect(
        await parityMismatch(
          ScanSkillsOp(['$base/sk/dir', '$base/sk/missing'], maxBytes: 10),
        ),
        isNull,
      );
    });

    group('grep', () {
      setUp(() async {
        await file('g/one.txt', utf8.encode('foo bar\nbaz\nfoo\n'));
        await file('g/sub/two.txt', utf8.encode('nothing\nfoo!\nx{2}\n'));
        await file('g/.git/config', utf8.encode('foo in git'));
        await file('g/bin.dat', [0x66, 0x6f, 0x6f, 0, 0x0a]);
      });

      for (final pattern in [
        'foo',
        'fo\\|ba',
        '^b',
        'x{2}',
        'o\\{2\\}',
        '[[:digit:]]',
        'ba.',
      ]) {
        test('каталог, шаблон «$pattern»', () async {
          expect(
            await parityMismatch(GrepOp(pattern, '$base/g'), sortLines: true),
            isNull,
          );
        });
      }

      test('одиночный файл печатается без имени', () async {
        expect(await parityMismatch(GrepOp('foo', '$base/g/one.txt')), isNull);
      });

      test('отсутствующий путь: одинаковый stderr и код', () async {
        expect(await parityMismatch(GrepOp('foo', '$base/none')), isNull);
      });
    });

    group('write_file', () {
      WriteFileOp write(String name, {String? expectedMtime, String? backup}) =>
          WriteFileOp(
            '$base/w/$name',
            backupPath: backup ?? '$base/w/$name.pw-bak',
            expectedMtime: expectedMtime,
          );

      test('новый файл создаётся вместе с каталогами', () async {
        final bytes = Uint8List.fromList(utf8.encode('created\n'));
        expect(
          await parityMismatch(write('deep/new.txt'), stdin: bytes),
          isNull,
        );
        expect(File('$base/w/deep/new.txt').readAsStringSync(), 'created\n');
        expect(
          utf8.decode(await fs.readBytes('$base/w/deep/new.txt')),
          'created\n',
        );
      });

      test('перезапись при совпадении mtime делает backup', () async {
        await file('w/a.txt', utf8.encode('old'));
        final bytes = Uint8List.fromList(utf8.encode('new'));
        expect(
          await parityMismatch(
            write('a.txt', expectedMtime: '$_mtime'),
            stdin: bytes,
          ),
          isNull,
        );
        expect(File('$base/w/a.txt').readAsStringSync(), 'new');
        expect(File('$base/w/a.txt.pw-bak').readAsStringSync(), 'old');
        expect(utf8.decode(await fs.readBytes('$base/w/a.txt.pw-bak')), 'old');
      });

      test('файл изменился после чтения: запись отклоняется', () async {
        await file('w/b.txt', utf8.encode('keep'));
        expect(
          await parityMismatch(
            write('b.txt', expectedMtime: '${_mtime - 1}'),
            stdin: Uint8List.fromList(utf8.encode('lost')),
          ),
          isNull,
        );
        expect(File('$base/w/b.txt').readAsStringSync(), 'keep');
      });

      test('файл появился, а ожидали отсутствие: запись отклоняется', () async {
        await file('w/c.txt', utf8.encode('here'));
        expect(
          await parityMismatch(
            write('c.txt'),
            stdin: Uint8List.fromList(utf8.encode('lost')),
          ),
          isNull,
        );
      });

      test('файл без права записи: запись отклоняется', () async {
        await file('w/ro.txt', utf8.encode('ro'));
        await Process.run('chmod', ['444', '$base/w/ro.txt']);
        await fs.chmod('$base/w/ro.txt', 292); // 0444
        expect(
          await parityMismatch(
            write('ro.txt', expectedMtime: '$_mtime'),
            stdin: Uint8List.fromList(utf8.encode('x')),
          ),
          isNull,
        );
        expect(File('$base/w/ro.txt').readAsStringSync(), 'ro');
      });
    });

    group('search_workspace', () {
      setUp(() async {
        await file('ws/README.md', [1]);
        await file('ws/readme', [1]);
        await file('ws/docs/README.MD', [1]);
        await file('ws/src/app.dart', [1]);
        await file('ws/src/app_test.dart', [1]);
        await file('ws/src/.hidden-readme.md', [1]);
        await file('ws/.env', [1]);
        await file('ws/.github/workflows/ci.yml', [1]);
        await file('ws/node_modules/pkg/README.md', [1]);
        await file('ws/build/README.md', [1]);
        await dir('ws/src/empty');
        await dir('ws/d1/d2/emptydir');
        // Глубина 7 и 8: именно здесь расходились фильтры `find` и виртуального Host.
        await file('ws/d1/d2/d3/d4/d5/d6/f6.txt', [1]);
        await file('ws/d1/d2/d3/d4/d5/d6/d7/f7.txt', [1]);
        await file('ws/d1/d2/d3/d4/d5/d6/d7/d8/f8.txt', [1]);
      });

      /// `find` печатает пути с `./`, виртуальный Host — без него.
      String withoutDotSlash(String output) => output
          .split('\n')
          .map((line) => line.replaceFirst('./', ''))
          .join('\n');

      for (final query in [
        '',
        'rdm',
        'f6',
        'd7',
        '.env',
        'src/app',
        './src/app',
      ]) {
        for (final depth in [2, 6]) {
          for (final hidden in [false, true]) {
            test(
              'запрос «$query», глубина $depth, скрытые: $hidden',
              () async => expect(
                await parityMismatch(
                  SearchWorkspaceOp(
                    query: query,
                    maxDepth: depth,
                    maxResults: 200,
                    includeHidden: hidden,
                  ),
                  sortLines: true,
                  normalizeOutput: withoutDotSlash,
                ),
                isNull,
              ),
            );
          }
        }
      }

      test('workspace — симлинк: вложенные пути сохраняют каталоги', () async {
        await file('target/nested/x.dart', [1]);
        Link('$base/link').createSync('$base/target');
        await fs.symlink('$base/target', '$base/link');
        expect(
          await parityMismatch(
            const SearchWorkspaceOp(
              query: '',
              maxDepth: 2,
              maxResults: 200,
              includeHidden: false,
            ),
            cwd: '$base/link',
            sortLines: true,
            normalizeOutput: withoutDotSlash,
          ),
          isNull,
        );
      });
    });
  }, skip: skip);

  test(
    'виртуальный исполнитель: which отдаёт только известные апплеты',
    () async {
      final fs = VirtualFs(InMemoryVfsStore(), clock: () => 1700000000);
      final executor = VirtualOpExecutor(
        fs,
        const VirtualProfile(),
        commands: {'echo'},
      );
      final found = await executor.execute(const WhichOp('echo'));
      expect(utf8.decode(found.stdout), '/bin/echo\n');
      final missing = await executor.execute(const WhichOp('nope'));
      expect(missing.exitCode, 1);
      expect(missing.stdout, isEmpty);
    },
  );
}

/// Общий mtime фикстур в секундах Unix. Совпадает с часами [VirtualFs] в тестах.
const _mtime = 1700000000;

/// Отсортированные непустые строки: для поиска по каталогу, где порядок обхода не задан.
String _sorted(String text) {
  final lines = text.split('\n')..removeWhere((line) => line.isEmpty);
  return (lines..sort()).join('\n');
}

/// Сигнатура списка файлового менеджера: путь, тип и доступ без порядка, который
/// у оболочки и виртуальной ФС может отличаться.
List<String> _browseSignature(HostDirectory directory) {
  final rows = [
    for (final entry in directory.entries)
      '${entry.path}|${entry.isDirectory}|${entry.isLink}|${entry.isHidden}|${entry.isReadable}',
  ]..sort();
  return [directory.path, 'parent=${directory.parent}', ...rows];
}

/// Сигнатура `ls -la`: тип записи и имя для каждой строки, без `total`, прав, дат и владельцев.
List<String> _lsSignature(String text) {
  final rows = <String>[];
  for (final line in text.split('\n')) {
    if (line.isEmpty || line.startsWith('total')) continue;
    final parts = line.split(RegExp(r'\s+'));
    rows.add('${parts.first[0]} ${parts.last}');
  }
  rows.sort();
  return rows;
}
