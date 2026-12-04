import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Кладёт AOT-сборку демона в готовый bundle приложения.
///
/// Fastforge вызывает этот скрипт как pre-hook после `flutter build` и до
/// упаковки. `dart build cli` нужен вместо `dart compile exe`: у `sqlite3` и
/// `flutter_pty2` есть build hooks, а `dart compile` их не поддерживает.
///
/// Результат сохраняет раскладку `daemon/bin` + `daemon/lib`: загрузчик
/// нативных ассетов ищет библиотеки относительно `../lib` от бинарника.
Future<void> main() async {
  final platform = Platform.environment['PLATFORM'];
  final buildOutput = Platform.environment['BUILD_OUTPUT_DIRECTORY'];
  if (platform == null || platform.isEmpty) {
    stderr.writeln('prepare_daemon: PLATFORM is not set');
    exitCode = 2;
    return;
  }
  if (buildOutput == null || buildOutput.isEmpty) {
    stderr.writeln('prepare_daemon: BUILD_OUTPUT_DIRECTORY is not set');
    exitCode = 2;
    return;
  }

  final projectRoot = Directory.current;
  final target = p.join(
    projectRoot.path,
    'packages',
    'pw_server',
    'bin',
    'pw_server.dart',
  );
  if (!File(target).existsSync()) {
    stderr.writeln('prepare_daemon: $target not found');
    exitCode = 2;
    return;
  }

  final buildDirectory = Directory(buildOutput);
  final destination = _destination(platform, buildDirectory);
  final temp = Directory.systemTemp.createTempSync('probably_works_daemon_');
  try {
    stdout.writeln('Building daemon for $platform...');
    final result = await Process.run(Platform.resolvedExecutable, [
      'build',
      'cli',
      '--target',
      target,
      '-o',
      temp.path,
    ], workingDirectory: projectRoot.path);
    if (result.exitCode != 0) {
      stderr
        ..writeln('prepare_daemon: dart build cli failed')
        ..write(result.stdout)
        ..write(result.stderr);
      exitCode = result.exitCode;
      return;
    }
    if (Platform.environment['PROBABLY_WORKS_PACKAGE_VERBOSE'] == '1') {
      stdout
        ..write(result.stdout)
        ..write(result.stderr);
    }

    final bundle = Directory(p.join(temp.path, 'bundle'));
    if (!bundle.existsSync()) {
      stderr.writeln('prepare_daemon: ${bundle.path} was not created');
      exitCode = 1;
      return;
    }
    _copyBundle(bundle, destination);
    _copySherpaLibraries(projectRoot, destination, platform);
    _copyLicense(projectRoot, buildDirectory, platform);
    _writeBuildInfo(projectRoot, buildDirectory, platform);
    if (Platform.isMacOS) await _signMacos(buildDirectory);
    stdout.writeln('Daemon bundled at ${destination.path}');
  } on Object catch (error, stackTrace) {
    stderr
      ..writeln('prepare_daemon: $error')
      ..writeln(stackTrace);
    exitCode = 1;
  } finally {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  }
}

/// Каталог `daemon` внутри bundle GUI или `.app` на macOS.
Directory _destination(String platform, Directory buildOutput) {
  if (platform != 'macos') {
    return Directory(p.join(buildOutput.path, 'daemon'));
  }
  final apps = buildOutput
      .listSync()
      .whereType<Directory>()
      .where((entity) => entity.path.endsWith('.app'))
      .toList();
  if (apps.length != 1) {
    throw StateError(
      'Expected one .app in ${buildOutput.path}, found ${apps.length}',
    );
  }
  return Directory(p.join(apps.single.path, 'Contents', 'MacOS', 'daemon'));
}

/// Копирует `bundle/bin` и `bundle/lib`, сохраняя относительные пути.
void _copyBundle(Directory source, Directory destination) {
  if (destination.existsSync()) destination.deleteSync(recursive: true);
  for (final name in ['bin', 'lib']) {
    final from = Directory(p.join(source.path, name));
    if (!from.existsSync()) {
      throw StateError('${from.path} is missing in the daemon build');
    }
    final to = Directory(p.join(destination.path, name))
      ..createSync(recursive: true);
    for (final entity in from.listSync(recursive: true)) {
      final relative = p.relative(entity.path, from: from.path);
      final target = p.join(to.path, relative);
      if (entity is Directory) {
        Directory(target).createSync(recursive: true);
      } else if (entity is File) {
        Directory(p.dirname(target)).createSync(recursive: true);
        entity.copySync(target);
      }
    }
  }
  if (!Platform.isWindows) {
    final executable = File(p.join(destination.path, 'bin', 'pw_server'));
    if (!executable.existsSync()) {
      throw StateError('${executable.path} is missing after copy');
    }
    final chmod = Process.runSync('chmod', ['755', executable.path]);
    if (chmod.exitCode != 0) {
      throw StateError('chmod failed: ${chmod.stderr}');
    }
  }
}

/// Копирует нативный рантайм sherpa-onnx в headless-сборку.
///
/// `dart build cli` собирает Dart-код и хуки sqlite3/pty, но FFI-плагин
/// sherpa_onnx — это CMake-плагин Flutter, а не build hook. Без этих файлов
/// демон упадёт при первом запуске диктовки. Библиотеки кладутся в
/// `daemon/lib` (Linux/macOS) или `daemon/bin` (Windows: загрузчик ищет DLL
/// рядом с exe).
void _copySherpaLibraries(
  Directory projectRoot,
  Directory destination,
  String platform,
) {
  final package = _packageRoot(projectRoot, 'sherpa_onnx_$platform');
  if (package == null) {
    throw StateError('sherpa_onnx_$platform is missing from package_config');
  }
  if (platform == 'linux') {
    final arch = Abi.current() == Abi.linuxArm64 ? 'aarch64' : 'x64';
    _copyNativeDirectory(
      Directory(p.join(package.path, 'linux', arch)),
      Directory(p.join(destination.path, 'lib')),
      required: ['libsherpa-onnx-c-api.so', 'libonnxruntime.so'],
    );
    return;
  }
  if (platform == 'windows') {
    final arch = Abi.current() == Abi.windowsArm64 ? 'arm64' : 'x64';
    _copyNativeDirectory(
      Directory(p.join(package.path, 'windows', arch)),
      Directory(p.join(destination.path, 'bin')),
      required: ['sherpa-onnx-c-api.dll', 'onnxruntime.dll'],
    );
    return;
  }
  if (platform == 'macos') {
    final source = Directory(
      p.join(
        package.path,
        'macos',
        'sherpa_onnx_macos',
        'sherpa-onnx.xcframework',
      ),
    );
    final target = Directory(
      p.join(
        destination.path,
        'lib',
        'sherpa_onnx_macos',
        'sherpa-onnx.xcframework',
      ),
    );
    if (!source.existsSync()) {
      throw StateError('${source.path} is missing');
    }
    if (target.existsSync()) target.deleteSync(recursive: true);
    _copyDirectory(source, target);
  }
}

/// Копирует все файлы каталога и проверяет обязательные библиотеки.
void _copyNativeDirectory(
  Directory source,
  Directory target, {
  required List<String> required,
}) {
  if (!source.existsSync()) throw StateError('${source.path} is missing');
  target.createSync(recursive: true);
  for (final entity in source.listSync()) {
    if (entity is! File) continue;
    entity.copySync(p.join(target.path, p.basename(entity.path)));
  }
  for (final name in required) {
    if (!File(p.join(target.path, name)).existsSync()) {
      throw StateError('$name is missing in ${target.path}');
    }
  }
}

void _copyDirectory(Directory source, Directory target) {
  for (final entity in source.listSync(recursive: true)) {
    final relative = p.relative(entity.path, from: source.path);
    final path = p.join(target.path, relative);
    if (entity is Directory) {
      Directory(path).createSync(recursive: true);
    } else if (entity is File) {
      Directory(p.dirname(path)).createSync(recursive: true);
      entity.copySync(path);
    }
  }
}

Directory? _packageRoot(Directory projectRoot, String name) {
  final file = File(
    p.join(projectRoot.path, '.dart_tool', 'package_config.json'),
  );
  if (!file.existsSync()) return null;
  final decoded = jsonDecode(file.readAsStringSync());
  if (decoded is! Map) return null;
  for (final entry in decoded['packages'] as List? ?? const []) {
    if (entry is! Map || entry['name'] != name) continue;
    final root = Uri.tryParse('${entry['rootUri']}');
    if (root == null) return null;
    final resolved = Uri.file(file.path).resolveUri(root);
    if (resolved.scheme != 'file') return null;
    return Directory.fromUri(resolved);
  }
  return null;
}

/// Кладёт LICENSE рядом с GUI, чтобы лицензия попала в установочный пакет.
///
/// На macOS файл должен лечь внутрь `.app/Contents/Resources` до подписи,
/// иначе codesign не увидит его в бандле.
void _copyLicense(
  Directory projectRoot,
  Directory buildDirectory,
  String platform,
) {
  final license = File(p.join(projectRoot.path, 'LICENSE'));
  if (!license.existsSync()) {
    throw StateError('${license.path} is missing');
  }
  if (platform != 'macos') {
    license.copySync(p.join(buildDirectory.path, 'LICENSE'));
    return;
  }
  final resources = Directory(
    p.join(_singleApp(buildDirectory).path, 'Contents', 'Resources'),
  )..createSync(recursive: true);
  license.copySync(p.join(resources.path, 'LICENSE'));
}

/// Пишет версию сборки рядом с GUI.
///
/// `version.json` есть не на всех платформах, а `check_bundle` должен
/// сравнивать bundle с `pubspec.yaml` везде. На macOS файл кладётся в
/// `Contents/Resources` до подписи.
void _writeBuildInfo(
  Directory projectRoot,
  Directory buildDirectory,
  String platform,
) {
  final pubspec = File(p.join(projectRoot.path, 'pubspec.yaml'));
  final match = RegExp(
    r'^version:\s*(\S+)',
    multiLine: true,
  ).firstMatch(pubspec.readAsStringSync());
  if (match == null) {
    throw StateError('${pubspec.path}: version is missing');
  }
  final parts = match.group(1)!.split('+');
  final contents = jsonEncode({
    'version': parts.first,
    'build_number': parts.length > 1 ? parts[1] : '0',
    'platform': platform,
  });
  if (platform == 'macos') {
    final resources = Directory(
      p.join(_singleApp(buildDirectory).path, 'Contents', 'Resources'),
    )..createSync(recursive: true);
    File(p.join(resources.path, 'build-info.json')).writeAsStringSync(contents);
    return;
  }
  File(p.join(buildDirectory.path, 'build-info.json'))
      .writeAsStringSync(contents);
}

Directory _singleApp(Directory buildDirectory) {
  final apps = buildDirectory
      .listSync()
      .whereType<Directory>()
      .where((entity) => entity.path.endsWith('.app'))
      .toList();
  if (apps.length != 1) {
    throw StateError(
      'Expected one .app in ${buildDirectory.path}, found ${apps.length}',
    );
  }
  return apps.single;
}

/// Переподписывает `.app`: добавленный после Xcode бинарник ломает подпись.
///
/// Без `PROBABLY_WORKS_CODESIGN_IDENTITY` используется ad-hoc подпись — она
/// годится для локальной установки, но не для распространения.
Future<void> _signMacos(Directory buildOutput) async {
  final apps = buildOutput
      .listSync()
      .whereType<Directory>()
      .where((entity) => entity.path.endsWith('.app'))
      .toList();
  if (apps.length != 1) return;
  final identity =
      Platform.environment['PROBABLY_WORKS_CODESIGN_IDENTITY'] ?? '-';
  final result = await Process.run('codesign', [
    '--force',
    '--deep',
    '--sign',
    identity,
    apps.single.path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('codesign failed: ${result.stderr}');
  }
  stdout.writeln('Signed ${apps.single.path} with $identity');
}
