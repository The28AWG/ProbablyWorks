import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';

void main() {
  test('clears the list when the backend goes offline', () async {
    final statuses = StreamController<AgentStatus>.broadcast();
    final chats = StreamController<List<Chat>>.broadcast();
    final hosts = StreamController<List<Host>>.broadcast();
    final api = _FakeAgent(statuses.stream, chats.stream, hosts.stream);
    final cubit = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(() async {
      await cubit.close();
      await statuses.close();
      await chats.close();
      await hosts.close();
    });

    final chat = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'Chat',
      createdAt: DateTime.utc(2026, 11, 13),
      updatedAt: DateTime.utc(2026, 11, 13),
    );
    chats.add([chat]);
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.chats, hasLength(1));

    statuses.add(AgentStatus.offline);
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.chats, isEmpty);
  });

  test('keeps the list when the transport can resume the stream', () async {
    final statuses = StreamController<AgentStatus>.broadcast();
    final chats = StreamController<List<Chat>>.broadcast();
    final hosts = StreamController<List<Host>>.broadcast();
    final api = _FakeAgent(statuses.stream, chats.stream, hosts.stream)
      ..canResumeStream = true;
    final cubit = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(() async {
      await cubit.close();
      await statuses.close();
      await chats.close();
      await hosts.close();
    });

    chats.add([
      Chat(
        id: 'c1',
        hostId: 'local',
        title: 'Chat',
        createdAt: DateTime.utc(2026, 11, 13),
        updatedAt: DateTime.utc(2026, 11, 13),
      ),
    ]);
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.chats.single.title, 'Chat');

    // Короткий обрыв: журнал SSE догонит пропущенное, список не мигает пустым.
    statuses.add(AgentStatus.offline);
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.chats, hasLength(1));
  });

  test('reads the pending task count and survives a failure', () async {
    final statuses = StreamController<AgentStatus>.broadcast();
    final chats = StreamController<List<Chat>>.broadcast();
    final hosts = StreamController<List<Host>>.broadcast();
    final api = _FakeAgent(statuses.stream, chats.stream, hosts.stream);
    final cubit = ChatListCubit(api, ChatDraftStore.unbound());
    addTearDown(() async {
      await cubit.close();
      await statuses.close();
      await chats.close();
      await hosts.close();
    });

    api.pendingTasks = 2;
    expect(await cubit.pendingScheduledTasks('c1'), 2);

    // Не удалось прочитать: вызывающая сторона решает сама, вопрос не задаём.
    api.pendingTasksFailed = true;
    expect(await cubit.pendingScheduledTasks('c1'), isNull);
  });

  test('deleting a chat keeps drafts for the undo window', () async {
    final drafts = ChatDraftStore.unbound()
      ..update('c1', const ChatDraft(text: 'root'))
      ..update('s1', const ChatDraft(text: 'subagent'));
    final api = _FakeAgent(
      const Stream.empty(),
      const Stream.empty(),
      const Stream.empty(),
    )..deletedIds = const ['c1', 's1'];
    final cubit = ChatListCubit(api, drafts);
    addTearDown(cubit.close);

    await cubit.delete('c1');

    // Удаление обратимо: черновик и отложенные действия должны пережить
    // окно undo и вернуться вместе с чатом.
    expect(drafts.of('c1').text, 'root');
    expect(drafts.of('s1').text, 'subagent');
  });
}

final class _FakeAgent implements AgentApi, StreamResumeApi {
  _FakeAgent(this._statuses, this._chats, this._hosts);

  final Stream<AgentStatus> _statuses;
  final Stream<List<Chat>> _chats;
  final Stream<List<Host>> _hosts;

  @override
  bool canResumeStream = false;

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => _statuses;

  @override
  Stream<List<Chat>> watchChats() => _chats;

  @override
  Stream<List<Host>> watchHosts() => _hosts;

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  int pendingTasks = 0;
  bool pendingTasksFailed = false;
  List<String> deletedIds = const ['c1'];

  @override
  Future<int> pendingScheduledTasks(
    String chatId, {
    String? untilMessageId,
  }) async {
    if (pendingTasksFailed) throw StateError('count unavailable');
    return pendingTasks;
  }

  @override
  Future<List<String>> deleteChat(
    String chatId, {
    ActionOrigin? origin,
  }) async => deletedIds;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
