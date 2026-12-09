import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/test_support/pipe_pty_launcher.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/workspace/host_directory_service.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/data/virtual_host_provisioner.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_agent/host/host_op.dart';
import 'package:pw_agent/host/host_runtime.dart';
import 'package:pw_agent/host/host_runtime_factory.dart';
import 'package:pw_agent/host/ssh_connection_pool.dart';

/// Рантайм, у которого команда даже не запускается: так выглядит недоступный
/// SSH-хост, когда соединение отклонено до старта команды.
final class _UnreachableRuntime implements HostRuntime {
  @override
  HostOs get os => HostOs.posix;

  @override
  bool get hasTerminal => false;

  @override
  Stream<ExecEvent> run(String command, {String? cwd, Uint8List? stdin}) =>
      Stream.value(
        const ExecDone(spawnFailed: true, message: 'connection refused'),
      );

  @override
  Stream<ExecEvent> perform(HostOp op, {String? cwd, Uint8List? stdin}) =>
      run('');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('runtime is not used beyond run');
}

/// Подменяет рантайм любого хоста недоступным.
final class _UnreachableRuntimes extends HostRuntimeFactory {
  _UnreachableRuntimes(super._pool, super._pty, super._virtual);

  @override
  HostRuntime forHost(Host host) => _UnreachableRuntime();
}

void main() {
  late AppDatabase db;
  late HostRepository hosts;
  late VirtualHostProvisioner provisioner;
  late HostDirectoryService directories;
  late MemorySecretStore secrets;
  late SettingsRepository settings;

  setUp(() async {
    db = openInMemoryDatabase();
    secrets = MemorySecretStore();
    settings = SettingsRepository(db);
    await settings.preload();
    hosts = HostRepository(db, secrets);
    provisioner = VirtualHostProvisioner(db);
    final runtimes = HostRuntimeFactory(
      SshConnectionPool(hosts, secrets, settings, HostKeyConfirmations()),
      const PipePtyLauncher(),
      provisioner,
    );
    directories = HostDirectoryService(hosts, runtimes);
  });

  tearDown(() => db.close());

  /// Виртуальный хост с папкой проекта в домашнем каталоге.
  Future<Host> sandbox() async {
    final host = Host(
      id: 'sandbox',
      name: 'sandbox',
      kind: HostKind.virtual,
      defaultWorkspace: '/home/agent/projects',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    await hosts.save(host);
    await provisioner.provision(host);
    final fs = provisioner.fsOf(host.id);
    await fs.mkdir('/home/agent/projects/src', recursive: true);
    await fs.mkdir('/home/agent/projects/.git', recursive: true);
    await fs.mkdir('/home/agent/projects/secret');
    await fs.writeBytes(
      '/home/agent/projects/readme.md',
      Uint8List.fromList(utf8.encode('# readme')),
    );
    await fs.chmod('/home/agent/projects/secret', 0);
    return host;
  }

  test('начинает с папки хоста и отдаёт записи без доступа', () async {
    final host = await sandbox();

    final directory = await directories.browse(host.id);

    expect(directory.path, '/home/agent/projects');
    expect(directory.parent, '/home/agent');
    expect(
      [for (final entry in directory.entries) entry.name],
      ['.git', 'secret', 'src', 'readme.md'],
    );
    expect(directory.entries.first.isHidden, isTrue);
    final secret = directory.entries[1];
    expect(secret.isDirectory, isTrue);
    expect(secret.isReadable, isFalse);
  });

  test('канонизирует явный путь и читает вложенный каталог', () async {
    final host = await sandbox();

    final directory = await directories.browse(
      host.id,
      path: '/home/agent/projects/src',
    );

    expect(directory.path, '/home/agent/projects/src');
    expect(directory.entries, isEmpty);
  });

  test('открытие каталога без прав возвращает permission_denied', () async {
    final host = await sandbox();

    await expectLater(
      directories.browse(host.id, path: '/home/agent/projects/secret'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'permission_denied',
        ),
      ),
    );
  });

  test('отсутствующий путь возвращает path_not_found', () async {
    final host = await sandbox();

    await expectLater(
      directories.browse(host.id, path: '/home/agent/projects/none'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'path_not_found',
        ),
      ),
    );
  });

  test('файл вместо папки возвращает not_a_directory', () async {
    final host = await sandbox();

    await expectLater(
      directories.browse(host.id, path: '/home/agent/projects/readme.md'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'not_a_directory',
        ),
      ),
    );
  });

  test('недоступный хост возвращает host_unavailable, а не таймаут', () async {
    final host = await sandbox();
    final unreachable = HostDirectoryService(
      hosts,
      _UnreachableRuntimes(
        SshConnectionPool(hosts, secrets, settings, HostKeyConfirmations()),
        const PipePtyLauncher(),
        provisioner,
      ),
    );

    await expectLater(
      unreachable.browse(host.id),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'host_unavailable',
        ),
      ),
    );
  });
}
