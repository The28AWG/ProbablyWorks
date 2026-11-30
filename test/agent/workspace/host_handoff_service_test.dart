import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/test_support/pipe_pty_launcher.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/workspace/host_handoff_service.dart';
import 'package:pw_agent/agent/workspace/workspace_copier.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/project_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/data/virtual_host_provisioner.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_agent/host/host_runtime_factory.dart';
import 'package:pw_agent/host/ssh_connection_pool.dart';

final _at = DateTime.utc(2026, 3, 1);

Host _host(String id) => Host(
  id: id,
  name: id,
  kind: HostKind.virtual,
  createdAt: _at,
  updatedAt: _at,
);

Chat _chat(String id, String hostId, {String? workspace}) => Chat(
  id: id,
  hostId: hostId,
  title: id,
  workspace: workspace,
  createdAt: _at,
  updatedAt: _at,
);

void main() {
  late AppDatabase db;
  late ChatRepository chats;
  late HostRepository hosts;
  late ProjectLifecycleService projects;
  late VirtualHostProvisioner provisioner;
  late HostHandoffService service;

  setUp(() async {
    db = openInMemoryDatabase();
    final settings = SettingsRepository(db);
    await settings.preload();
    final secrets = MemorySecretStore();
    hosts = HostRepository(db, secrets);
    chats = ChatRepository(db);
    projects = ProjectLifecycleService(
      db,
      ProjectRepository(db),
      hosts,
      HostRuntimeFactory(
        SshConnectionPool(hosts, secrets, settings, HostKeyConfirmations()),
        const PipePtyLauncher(),
        VirtualHostProvisioner(db),
      ),
    );
    provisioner = VirtualHostProvisioner(db);
    service = HostHandoffService(
      hosts,
      chats,
      projects,
      HostRuntimeFactory(
        SshConnectionPool(hosts, secrets, settings, HostKeyConfirmations()),
        const PipePtyLauncher(),
        provisioner,
      ),
      const WorkspaceCopier(),
    );
  });

  tearDown(() => db.close());

  Future<Host> virtual(String id) async {
    final host = _host(id);
    await hosts.save(host);
    await provisioner.provision(host);
    return host;
  }

  Future<void> seed(VirtualHostProvisioner provisioner, Host host) async {
    final fs = provisioner.fsOf(host.id);
    await fs.mkdir('/work/repo/.git', recursive: true);
    await fs.writeBytes(
      '/work/repo/main.dart',
      Uint8List.fromList(utf8.encode('void main() {}')),
    );
    await fs.writeBytes(
      '/work/repo/.git/HEAD',
      Uint8List.fromList(utf8.encode('ref: refs/heads/main')),
    );
    await fs.writeBytes(
      '/work/repo/dirty.txt',
      Uint8List.fromList(utf8.encode('uncommitted')),
    );
  }

  test('moves the chat with its workspace to another host', () async {
    final source = await virtual('source');
    final target = await virtual('target');
    await seed(provisioner, source);
    final sourceChat = _chat('c1', source.id, workspace: '/work/repo');
    await chats.saveChat(sourceChat);

    final preview = await service.preview(
      chat: sourceChat,
      targetHostId: target.id,
    );
    expect(preview.issue, isNull);
    expect(preview.workspaceTransfer, isTrue);
    expect(preview.targetWorkspace, '/work/repo');

    final result = await service.handoff(
      chat: sourceChat,
      targetHostId: target.id,
    );

    expect(result.workspaceCopied, isTrue);
    expect(result.chat.hostId, target.id);
    expect(result.chat.workspace, '/work/repo');
    expect(result.chat.projectId, isNotNull);
    final saved = await chats.chat('c1');
    expect(saved?.hostId, target.id);
    expect(saved?.projectId, result.chat.projectId);

    final targetFs = provisioner.fsOf(target.id);
    expect(
      utf8.decode(await targetFs.readBytes('/work/repo/main.dart')),
      'void main() {}',
    );
    expect(
      utf8.decode(await targetFs.readBytes('/work/repo/.git/HEAD')),
      'ref: refs/heads/main',
    );
    expect(
      utf8.decode(await targetFs.readBytes('/work/repo/dirty.txt')),
      'uncommitted',
    );
  });

  test('moves a chat without a workspace without copying files', () async {
    final source = await virtual('source');
    final target = await virtual('target');
    final sourceChat = _chat('c1', source.id);
    await chats.saveChat(sourceChat);

    final preview = await service.preview(
      chat: sourceChat,
      targetHostId: target.id,
    );
    expect(preview.issue, isNull);
    expect(preview.workspaceTransfer, isFalse);

    final result = await service.handoff(
      chat: sourceChat,
      targetHostId: target.id,
    );

    expect(result.workspaceCopied, isFalse);
    expect(result.chat.hostId, target.id);
    expect(result.chat.workspace, isNull);
  });

  test('rejects the home directory as a target', () async {
    final source = await virtual('source');
    final target = await virtual('target');
    await seed(provisioner, source);
    final sourceChat = _chat('c1', source.id, workspace: '/work/repo');
    await chats.saveChat(sourceChat);

    final preview = await service.preview(
      chat: sourceChat,
      targetHostId: target.id,
      targetWorkspace: '/home/agent',
    );

    expect(preview.issue, HostHandoffIssue.targetUnsafe);
  });

  test('uses the documented wire names for issues', () {
    const preview = HostHandoffPreview(
      chatId: 'c1',
      sourceHostId: 'local',
      targetHostId: 'ssh1',
      sourceWorkspace: '/work/repo',
      targetWorkspace: '/work/repo',
      sourceExists: true,
      targetExists: true,
      targetEmpty: false,
      workspaceTransfer: true,
      maxBytes: 1024,
      issue: HostHandoffIssue.targetNotEmpty,
    );

    expect(preview.toJson()['issue'], 'workspace_target_not_empty');
    expect(
      HostHandoffIssue.parse('workspace_target_not_empty'),
      HostHandoffIssue.targetNotEmpty,
    );
    // Старое имя enum тоже читается: сервер и клиент могут обновиться не
    // одновременно.
    expect(
      HostHandoffIssue.parse('targetNotEmpty'),
      HostHandoffIssue.targetNotEmpty,
    );
  });

  test('blocks a non-empty target before copying', () async {
    final source = await virtual('source');
    final target = await virtual('target');
    await seed(provisioner, source);
    final targetFs = provisioner.fsOf(target.id);
    await targetFs.mkdir('/work/repo', recursive: true);
    await targetFs.writeBytes(
      '/work/repo/foreign.txt',
      Uint8List.fromList(utf8.encode('someone else')),
    );
    final sourceChat = _chat('c1', source.id, workspace: '/work/repo');
    await chats.saveChat(sourceChat);

    final preview = await service.preview(
      chat: sourceChat,
      targetHostId: target.id,
    );
    expect(preview.issue, HostHandoffIssue.targetNotEmpty);

    await expectLater(
      service.handoff(chat: sourceChat, targetHostId: target.id),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'workspace_target_not_empty',
        ),
      ),
    );
    final saved = await chats.chat('c1');
    expect(saved?.hostId, source.id);
  });
}
