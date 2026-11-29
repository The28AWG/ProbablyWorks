import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/mention_text_controller.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Новый чат нельзя создать без связи, а экран успевает очистить поле сразу
/// после отправки. Блок обязан вернуть текст и `draftId`, иначе обещание
/// баннера «текст остался в поле» ложно, а набранное теряется.
void main() {
  test(
    'an offline new chat keeps the text the composer already cleared',
    () async {
      final drafts = ChatDraftStore.unbound();
      final chat = Chat(
        id: 'new-1',
        hostId: 'local',
        title: 'New',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );
      final bloc = ChatBloc(
        _OfflineHub(),
        LiveOutputBus(),
        drafts,
        initialState: ChatState(chatId: chat.id, chat: chat, unsaved: true),
      );
      addTearDown(bloc.close);

      // Повторяем цикл экрана: поле уведомляет блок об изменениях, а блок
      // переписывает контроллер, когда меняется `draftId` (см. ChatView).
      final controller = MentionTextController(text: 'вопрос');
      addTearDown(controller.dispose);
      var appliedDraftId = -1;
      controller.addListener(
        () => bloc.add(
          ChatDraftEdited(controller.text, mentions: controller.mentions),
        ),
      );
      final sub = bloc.stream.listen((state) {
        if (state.draftId == appliedDraftId) return;
        appliedDraftId = state.draftId;
        controller.resetDraft(state.draft, state.mentions);
      });
      addTearDown(sub.cancel);

      final failed = bloc.stream.firstWhere((s) => s.failureNewChatOffline);
      bloc.add(const ChatSubmitted('вопрос', clientMessageId: 'new-1'));
      // ChatView._submit очищает контроллер сразу после отправки события.
      controller.resetDraft('', const []);
      await failed;
      await pumpEventQueue();

      expect(bloc.state.failureNewChatOffline, isTrue);
      expect(bloc.state.draft, 'вопрос');
      expect(controller.text, 'вопрос');
      expect(drafts.of(chat.id).text, 'вопрос');
    },
  );
}

/// Hub, у которого создание чата падает до сервера, как при пропавшей сети.
final class _OfflineHub implements ChatApi {
  @override
  ProjectsStore get projects => _OfflineProjects();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in this test');
}

final class _OfflineProjects implements ProjectsStore {
  @override
  Future<Chat> attach(Chat chat) async => throw http.ClientException('offline');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsStore is not used in this test');
}
