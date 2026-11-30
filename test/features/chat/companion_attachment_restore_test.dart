import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Пользователь мог продиктовать текст и приложить фото с телефона. Если
/// серверное окно загрузки уже истекло, отправка не должна терять сообщение:
/// блок возвращает текст и вложения в поле и показывает причину.
void main() {
  test('an expired phone attachment keeps the composed message', () async {
    final drafts = ChatDraftStore.unbound();
    final chat = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'Chat',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );
    final attachment = AttachmentRef(
      name: 'note.txt',
      mode: AttachmentMode.attach,
      id: 'upload-1',
      sizeBytes: 6,
    );
    final bloc = ChatBloc(
      _UnavailableHub(),
      LiveOutputBus(),
      drafts,
      initialState: ChatState(
        chatId: chat.id,
        chat: chat,
        unsaved: true,
        draft: 'hello',
        attachments: [attachment],
      ),
    );
    addTearDown(bloc.close);

    final failed = bloc.stream.firstWhere((state) => state.failure != null);
    bloc.add(
      ChatSubmitted('hello', attachments: [attachment], clientMessageId: 'm1'),
    );
    final state = await failed;

    expect(state.draft, 'hello');
    expect(state.attachments.single.id, 'upload-1');
    expect(state.failure, isNotEmpty);
    expect(drafts.of(chat.id).attachments.single.id, 'upload-1');
  });
}

/// Хаб, у которого сервер уже потерял загруженный с телефона файл.
final class _UnavailableHub implements ChatApi {
  final _session = _UnavailableSession();

  @override
  final ChatStore chatStore = _CreateChats();

  @override
  final ProjectsStore projects = _AttachProjects();

  @override
  final ProjectStore projectStore = _NoProject();

  @override
  final InteractionsStore broker = _EmptyInteractions();

  @override
  ChatSessionApi session(String chatId) => _session;

  @override
  Future<AppLimits> limits() async => AppLimits.defaults;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in this test');
}

final class _UnavailableSession implements ChatSessionApi {
  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) async => throw const AgentApiException(
    409,
    'attachment_unavailable',
    'the uploaded attachment has expired; attach the file again',
  );

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatSessionApi is not used in this test');
}

final class _CreateChats implements ChatStore {
  @override
  Future<void> createChat(Chat chat) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatStore is not used in this test');
}

final class _AttachProjects implements ProjectsStore {
  @override
  Future<Chat> attach(Chat chat) async => chat;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsStore is not used in this test');
}

final class _NoProject implements ProjectStore {
  @override
  Future<Project?> forChat(String chatId) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectStore is not used in this test');
}

final class _EmptyInteractions implements InteractionsStore {
  @override
  Stream<ApprovalRequest> get approvalRequests => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editFileChangesRequests =>
      const Stream.empty();

  @override
  Stream<InteractionResolution> get resolutions => const Stream.empty();

  @override
  Stream<InteractionDraftChange> get interactionDrafts => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('InteractionsStore is not used in this test');
}
