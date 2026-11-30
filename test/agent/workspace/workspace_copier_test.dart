import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/workspace/workspace_copier.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/host/host_runtime.dart';
import 'package:pw_agent/host/local_host_runtime.dart';
import 'package:pw_agent/host/virtual/virtual_host_runtime.dart';
import 'package:virtual_host/virtual_host.dart';

/// Свежий виртуальный хост: тот же tar и find, что у POSIX, но без файлов
/// на машине теста.
Future<VirtualHostRuntime> _virtualRuntime() async {
  final fs = VirtualFs(InMemoryVfsStore(), clock: () => 1700000000);
  await seedVirtualHost(fs, const VirtualProfile(hostname: 'box'));
  return VirtualHostRuntime(
    fs: fs,
    profile: const VirtualProfile(hostname: 'box'),
    applets: standardApplets,
  );
}

void main() {
  late Directory source;
  late Directory targetParent;
  late String target;
  late WorkspaceCopier copier;
  late LocalHostRuntime runtime;

  setUp(() async {
    source = await Directory.systemTemp.createTemp('pw-handoff-source-');
    targetParent = await Directory.systemTemp.createTemp('pw-handoff-target-');
    target = '${targetParent.path}/repo';
    copier = const WorkspaceCopier();
    runtime = LocalHostRuntime(os: HostOs.posix);
  });

  tearDown(() async {
    await source.delete(recursive: true);
    await targetParent.delete(recursive: true);
  });

  test('copies files, git metadata and uncommitted content', () async {
    await Directory('${source.path}/lib').create();
    await File('${source.path}/lib/main.dart').writeAsString('void main() {}');
    await Directory('${source.path}/.git').create();
    await File('${source.path}/.git/HEAD')
        .writeAsString('ref: refs/heads/feature');
    await File('${source.path}/dirty.txt').writeAsString('not committed');

    final inspection = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );
    expect(inspection.issue, isNull);
    expect(inspection.targetExists, isFalse);

    final result = await copier.copy(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );

    expect(result.bytes, greaterThan(0));
    expect(result.createdTarget, isTrue);
    expect(result.targetWorkspace, target);
    expect(
      await File('$target/lib/main.dart').readAsString(),
      'void main() {}',
    );
    expect(
      await File('$target/.git/HEAD').readAsString(),
      'ref: refs/heads/feature',
    );
    expect(await File('$target/dirty.txt').readAsString(), 'not committed');
  });

  test('refuses a non-empty target instead of overwriting it', () async {
    await File('${source.path}/file.txt').writeAsString('source');
    await Directory(target).create();
    await File('$target/foreign.txt').writeAsString('someone else');

    final inspection = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );

    expect(inspection.issue, HostHandoffIssue.targetNotEmpty);
    expect(await File('$target/foreign.txt').readAsString(), 'someone else');
  });

  test(
    'follows a symlink to a non-empty target and refuses it',
    skip: Platform.isWindows ? 'symlinks need extra privileges' : false,
    () async {
      await File('${source.path}/file.txt').writeAsString('source');
      final real = Directory('${targetParent.path}/real')..createSync();
      await File('${real.path}/foreign.txt').writeAsString('someone else');
      Link(target).createSync(real.path);

      final inspection = await copier.inspect(
        sourceRuntime: runtime,
        targetRuntime: runtime,
        sourceHostId: 'local',
        targetHostId: 'remote',
        sourceWorkspace: source.path,
        targetWorkspace: target,
      );

      expect(inspection.targetWorkspace, real.path);
      expect(inspection.issue, HostHandoffIssue.targetNotEmpty);
      await expectLater(
        copier.copy(
          sourceRuntime: runtime,
          targetRuntime: runtime,
          sourceHostId: 'local',
          targetHostId: 'remote',
          sourceWorkspace: source.path,
          targetWorkspace: target,
        ),
        throwsA(
          isA<WorkspaceCopyException>().having(
            (error) => error.code,
            'code',
            'workspace_target_not_empty',
          ),
        ),
      );
      expect(
        await File('${real.path}/foreign.txt').readAsString(),
        'someone else',
      );
    },
  );

  test('accepts an existing empty target', () async {
    await File('${source.path}/file.txt').writeAsString('source');
    await Directory(target).create();

    final inspection = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );

    expect(inspection.issue, isNull);
    expect(inspection.targetExists, isTrue);
    expect(inspection.targetEmpty, isTrue);
  });

  test('reports a missing source and a linked git worktree', () async {
    final missing = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: '${source.path}/missing',
      targetWorkspace: target,
    );
    expect(missing.issue, HostHandoffIssue.sourceMissing);

    await File('${source.path}/.git').writeAsString('gitdir: /elsewhere');
    final linked = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'remote',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );
    expect(linked.issue, HostHandoffIssue.linkedWorktree);
  });

  test('refuses to copy from and to the same host', () async {
    await File('${source.path}/file.txt').writeAsString('source');

    final inspection = await copier.inspect(
      sourceRuntime: runtime,
      targetRuntime: runtime,
      sourceHostId: 'local',
      targetHostId: 'local',
      sourceWorkspace: source.path,
      targetWorkspace: target,
    );

    expect(inspection.issue, HostHandoffIssue.sameHost);
  });

  test('works between virtual hosts', () async {
    final sourceRuntime = await _virtualRuntime();
    final targetRuntime = await _virtualRuntime();
    await sourceRuntime
        .run(
          'mkdir -p repo/.git && '
          'echo "void main() {}" > repo/main.dart && '
          'echo "ref: refs/heads/main" > repo/.git/HEAD',
        )
        .drain<void>();

    await copier.copy(
      sourceRuntime: sourceRuntime,
      targetRuntime: targetRuntime,
      sourceHostId: 'virtual-a',
      targetHostId: 'virtual-b',
      sourceWorkspace: '/home/agent/repo',
      targetWorkspace: '/home/agent/repo',
    );

    final read = await targetRuntime
        .run('cat /home/agent/repo/main.dart /home/agent/repo/.git/HEAD')
        .toList();
    final text = [
      for (final event in read)
        if (event is ExecStdout) ...event.bytes,
    ];
    expect(String.fromCharCodes(text), contains('void main() {}'));
    expect(String.fromCharCodes(text), contains('refs/heads/main'));
  });
}
