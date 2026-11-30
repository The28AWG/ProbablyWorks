import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/test_support/seeded_chat_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/host_handoff_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/project.dart';

ChatState _state() => ChatState(
  chatId: 'c',
  project: Project(
    id: 'p-old',
    hostId: 'local',
    name: 'repo',
    workspace: '/work/repo',
    workspaceKey: '/work/repo',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
  chat: Chat(
    id: 'c',
    hostId: 'local',
    workspace: '/work/repo',
    revision: 4,
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
);

void main() {
  test('applies a completed host handoff without a second relocate', () async {
    final hub = _HostHandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_state(), hub: hub);
    addTearDown(bloc.close);

    expect(bloc.supportsHostHandoff, isTrue);
    final result = await bloc.handoffHost(
      'ssh1',
      targetWorkspace: '/work/repo',
    );

    expect(result.chat.hostId, 'ssh1');
    final moved = await bloc.stream.firstWhere(
      (state) => state.chat?.hostId == 'ssh1',
    );
    expect(moved.chat?.workspace, '/work/repo');
    expect(moved.project, isNull);
    expect(hub.relocates, 0);
  });

  test('passes the current revision and target path to the server', () async {
    final hub = _HostHandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_state(), hub: hub);
    addTearDown(bloc.close);

    await bloc.handoffHost('ssh1', targetWorkspace: '/srv/repo');

    expect(hub.expectedRevision, 4);
    expect(hub.targetWorkspace, '/srv/repo');
  });

  test('surfaces the server error to the caller', () async {
    final hub = _HostHandoffHub()
      ..failure = const AgentApiException(
        409,
        'workspace_target_not_empty',
        'the target workspace is not empty',
      );
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_state(), hub: hub);
    addTearDown(bloc.close);

    await expectLater(
      bloc.handoffHost('ssh1'),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'workspace_target_not_empty',
        ),
      ),
    );
    expect(bloc.state.chat?.hostId, 'local');
  });
}

final class _HostHandoffHub implements ChatReconnectApi, HostHandoffApi {
  final _reconnects = StreamController<void>.broadcast();
  final _projectStore = _NullProjectStore();

  AgentApiException? failure;
  int? expectedRevision;
  String? targetWorkspace;
  var relocates = 0;

  Future<void> dispose() => _reconnects.close();

  @override
  bool get supportsHostHandoff => true;

  @override
  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  }) async => HostHandoffPreview(
    chatId: chatId,
    sourceHostId: 'local',
    targetHostId: targetHostId,
    sourceWorkspace: '/work/repo',
    targetWorkspace: targetWorkspace ?? '/work/repo',
    sourceExists: true,
    targetExists: false,
    targetEmpty: null,
    workspaceTransfer: true,
    maxBytes: 1024,
  );

  @override
  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    if (failure case final error?) throw error;
    this.expectedRevision = expectedRevision;
    this.targetWorkspace = targetWorkspace;
    return HostHandoffResult(
      chat: Chat(
        id: chatId,
        hostId: targetHostId,
        workspace: targetWorkspace ?? '/work/repo',
        revision: (expectedRevision ?? 0) + 1,
        title: 'Chat',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      ),
      workspaceCopied: true,
      workspace: targetWorkspace ?? '/work/repo',
      bytes: 42,
    );
  }

  @override
  ProjectStore get projectStore => _projectStore;

  @override
  ProjectsStore get projects {
    relocates++;
    throw UnimplementedError('the bloc must not relocate after handoff');
  }

  @override
  Stream<void> get reconnects => _reconnects.stream;

  @override
  Stream<void> get resumes => const Stream<void>.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

final class _NullProjectStore implements ProjectStore {
  @override
  Future<Project?> byId(String id) async => null;

  @override
  Future<Project?> forChat(String chatId) async => null;
}
