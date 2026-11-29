import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/core/settings/chat_anchor_store.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';

ClientHandoffRequestView _request({
  int? anchorSeq,
  ClientWorkspace? workspace,
}) {
  final at = DateTime.utc(2026, 11, 29);
  return ClientHandoffRequestView(
    id: 'h1',
    chatId: 'c1',
    chatTitle: 'Chat',
    fromSessionId: 'source',
    fromDeviceName: 'Mac',
    toSessionId: 'target',
    mode: ClientHandoffMode.move,
    anchorSeq: anchorSeq,
    workspace: workspace,
    createdAt: at,
    expiresAt: at.add(const Duration(minutes: 2)),
  );
}

void main() {
  test('accepting a handoff saves the source position for the chat', () async {
    final settings = MemoryClientSettings();
    final api = _HandoffAgent(_request(anchorSeq: 17));
    final cubit = ChatListCubit(
      api,
      ChatDraftStore.unbound(),
      settings: settings,
    );
    addTearDown(() async {
      await cubit.close();
      await api.dispose();
    });
    await pumpEventQueue();
    expect(cubit.state.incomingHandoff?.id, 'h1');

    expect(await cubit.acceptHandoff('h1'), isTrue);

    expect(api.accepted, ['h1']);
    // Целевой ChatBloc читает якорь из настроек при загрузке чата и откроет
    // ленту там, где остановился источник.
    final store = ChatAnchorStore(settings);
    expect(await store.read('c1'), 17);
  });

  test('the target position is saved before the server confirms', () async {
    final settings = MemoryClientSettings();
    final api = _HandoffAgent(
      _request(anchorSeq: 17),
      // Событие `handoffAccepted` может прийти раньше ответа HTTP. Живой
      // ChatBloc читает якорь по событию, поэтому запись должна быть уже в
      // настройках к моменту подтверждения.
      readAnchor: (chatId) => ChatAnchorStore(settings).read(chatId),
    );
    final cubit = ChatListCubit(
      api,
      ChatDraftStore.unbound(),
      settings: settings,
    );
    addTearDown(() async {
      await cubit.close();
      await api.dispose();
    });
    await pumpEventQueue();

    expect(await cubit.acceptHandoff('h1'), isTrue);
    expect(api.anchorAtAccept, 17);
  });

  test('a rejected handoff restores the previous position', () async {
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c1': '5',
    });
    final api = _HandoffAgent(
      _request(anchorSeq: 17),
      acceptError: const AgentApiException(
        409,
        'handoff_unavailable',
        'the handoff request is no longer available',
      ),
    );
    final cubit = ChatListCubit(
      api,
      ChatDraftStore.unbound(),
      settings: settings,
    );
    addTearDown(() async {
      await cubit.close();
      await api.dispose();
    });
    await pumpEventQueue();

    expect(await cubit.acceptHandoff('h1'), isFalse);
    // Отказ не должен сдвигать локальную ленту на чужое место.
    expect(await ChatAnchorStore(settings).read('c1'), 5);
  });

  test('workspace handoff anchors the handed-off chat', () async {
    final settings = MemoryClientSettings();
    final api = _HandoffAgent(
      _request(
        anchorSeq: 9,
        workspace: const ClientWorkspace(
          chats: [
            ClientWorkspaceChat(id: 'c1', title: 'Chat'),
            ClientWorkspaceChat(id: 'c2', title: 'Other'),
          ],
          activeChatId: 'c2',
        ),
      ),
    );
    final cubit = ChatListCubit(
      api,
      ChatDraftStore.unbound(),
      settings: settings,
    );
    addTearDown(() async {
      await cubit.close();
      await api.dispose();
    });
    await pumpEventQueue();

    expect(await cubit.acceptHandoff('h1'), isTrue);

    final store = ChatAnchorStore(settings);
    // `anchorSeq` относится к переданному чату, а не к активному чату
    // рабочей области: чужая позиция не должна попасть в c2.
    expect(await store.read('c1'), 9);
    expect(await store.read('c2'), isNull);
  });

  test('handoff request reads this device anchor', () async {
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c1': '23',
    });
    final api = _HandoffAgent(_request());
    final cubit = ChatListCubit(
      api,
      ChatDraftStore.unbound(),
      settings: settings,
    );
    addTearDown(() async {
      await cubit.close();
      await api.dispose();
    });
    await pumpEventQueue();

    final problem = await cubit.handoffTo(
      'c1',
      'target',
      mode: ClientHandoffMode.move,
    );

    expect(problem, isNull);
    expect(api.requestedAnchor, 23);
  });
}

/// Агент с передачей чата: остальные методы списку чатов здесь не нужны.
final class _HandoffAgent implements AgentApi, ClientHandoffApi {
  _HandoffAgent(this.request, {this.readAnchor, this.acceptError});

  final ClientHandoffRequestView request;

  /// Чтение сохранённого якоря в момент подтверждения.
  final Future<int?> Function(String chatId)? readAnchor;

  /// Ошибка подтверждения. Null — сервер принимает запрос.
  final Object? acceptError;

  final accepted = <String>[];
  int? requestedAnchor;

  /// Значение якоря в настройках к моменту подтверждения.
  int? anchorAtAccept;

  @override
  Stream<List<Chat>> watchChats() => const Stream.empty();

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  Stream<List<Host>> watchHosts() => const Stream.empty();

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  bool get supportsHandoff => true;

  @override
  bool get supportsWorkspace => true;

  @override
  Stream<ClientHandoffEvent> get handoffEvents => const Stream.empty();

  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async =>
      ClientHandoffSnapshot(pending: [request], revision: 1);

  @override
  Future<void> acceptHandoff(String handoffId) async {
    if (acceptError case final error?) throw error;
    anchorAtAccept = await readAnchor?.call(request.chatId);
    accepted.add(handoffId);
  }

  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) async {
    requestedAnchor = anchorSeq;
    return request;
  }

  @override
  Future<void> declineHandoff(String handoffId) => Future<void>.value();

  @override
  Future<void> cancelHandoff(String handoffId) => Future<void>.value();

  Future<void> dispose() => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not available in this test');
}
