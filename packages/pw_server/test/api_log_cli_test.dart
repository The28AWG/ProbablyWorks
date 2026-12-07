import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory temp;
  late String logFile;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('pw_api_log_cli');
    logFile = p.join(temp.path, 'api-access.log');
    File(logFile).writeAsStringSync(
      [
        jsonEncode(_entry(status: 200, durationMs: 10)),
        jsonEncode(
          _entry(status: 500, durationMs: 20, error: 'internal_error'),
        ),
        jsonEncode(_entry(status: 401, durationMs: 5, auth: 'invalid')),
        jsonEncode(_entry(status: 200, durationMs: 2000)),
      ].join('\n'),
    );
  });

  tearDown(() {
    temp.deleteSync(recursive: true);
  });

  test('problems finds errors, unauthorized and slow requests', () {
    final result = _run(['problems', '--file=$logFile', '--slow-ms=1000']);

    expect(result.exitCode, 0, reason: result.stderr);
    expect(result.stdout, contains('Проблемных записей: 3'));
  });

  test('filter returns matching JSONL', () {
    final result = _run([
      'filter',
      '--file=$logFile',
      '--status=401',
      '--json',
    ]);

    expect(result.exitCode, 0, reason: result.stderr);
    final lines = (result.stdout as String).trim().split('\n');
    expect(lines, hasLength(1));
    expect(jsonDecode(lines.single)['status'], 401);
  });

  test('summary shows all entries', () {
    final result = _run(['summary', '--file=$logFile', '--top=1']);

    expect(result.exitCode, 0, reason: result.stderr);
    expect(result.stdout, contains('Записей: 4'));
  });
}

ProcessResult _run(List<String> args) => Process.runSync(_dartExecutable(), [
  'run',
  'bin/api_log.dart',
  ...args,
], workingDirectory: _packageDirectory().path);

/// Каталог пакета `pw_server`, из которого запускается `bin/api_log.dart`.
///
/// При `dart test` из каталога пакета это текущий каталог. При
/// `flutter test packages/pw_server/test` из корня репозитория текущим
/// остаётся корень, поэтому ищем пакет рядом с ним.
Directory _packageDirectory() {
  var directory = Directory.current;
  while (true) {
    if (File(p.join(directory.path, 'bin', 'api_log.dart')).existsSync()) {
      return directory;
    }
    final nested = Directory(p.join(directory.path, 'packages', 'pw_server'));
    if (File(p.join(nested.path, 'bin', 'api_log.dart')).existsSync()) {
      return nested;
    }
    final parent = directory.parent;
    if (parent.path == directory.path) return Directory.current;
    directory = parent;
  }
}

/// Dart VM, а не `flutter_tester`.
///
/// Под `flutter test` [Platform.resolvedExecutable] указывает на
/// `flutter_tester`: запуск `flutter_tester run bin/api_log.dart` поднимает
/// тестовый раннер и ждёт ввода, из-за чего тест зависает. CLI-тесту нужен
/// настоящий `dart`; ищем его в SDK рядом с Flutter, а при обычном `dart test`
/// сразу используем текущий исполняемый файл.
String _dartExecutable() {
  final resolved = Platform.resolvedExecutable;
  if (p.basenameWithoutExtension(resolved) != 'flutter_tester') return resolved;
  final name = Platform.isWindows ? 'dart.exe' : 'dart';
  var directory = Directory(p.dirname(resolved));
  while (true) {
    final candidate = File(p.join(directory.path, 'bin', name));
    if (candidate.existsSync()) return candidate.path;
    final parent = directory.parent;
    if (parent.path == directory.path) break;
    directory = parent;
  }
  return name;
}

Map<String, Object?> _entry({
  required int status,
  required int durationMs,
  String auth = 'ok',
  String? error,
}) => {
  'ts': '2026-11-12T10:00:00.000Z',
  'event': 'api.request',
  'requestId': 'abc',
  'method': 'GET',
  'path': '/api/v1/chats',
  'status': status,
  'durationMs': durationMs,
  'remote': '127.0.0.1',
  'auth': auth,
  'token': null,
  'error': error,
};
