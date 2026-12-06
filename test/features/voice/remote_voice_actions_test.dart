import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/voice/data/remote_voice_actions.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

void main() {
  group('RemoteVoiceActions.appendDraft', () {
    test('appends text and keeps attachments and mentions', () async {
      final attachment = const AttachmentRef(
        name: 'notes.txt',
        mode: AttachmentMode.attach,
        content: 'old',
      );
      final mention = const MentionRef(
        kind: MentionKind.file,
        path: 'lib/main.dart',
        start: 0,
        end: 3,
      );
      final store = _Store(
        _chat(
          draft: ChatDraft(
            text: 'Старый текст',
            attachments: [attachment],
            mentions: [mention],
          ),
          draftRevision: 4,
        ),
      );
      final actions = RemoteVoiceActions(_Agent(), _ChatApi(store));

      await actions.appendDraft('c1', 'Новая строка');

      expect(store.savedTexts, ['Старый текст\nНовая строка']);
      expect(store.lastExpectedRevision, 4);
      expect(store.lastDraft?.attachments, [attachment]);
      expect(store.lastDraft?.mentions, [mention]);
    });

    test('retries once after a draft conflict', () async {
      final store = _Store(_chat(draft: const ChatDraft(text: 'A')))
        ..conflicts = 1
        ..textAfterConflict = 'Печатали на десктопе';
      final actions = RemoteVoiceActions(_Agent(), _ChatApi(store));

      await actions.appendDraft('c1', 'B');

      expect(store.savedTexts, ['Печатали на десктопе\nB']);
      expect(store.reads, 2);
    });

    test('reports a second conflict instead of overwriting', () async {
      final store = _Store(_chat(draft: const ChatDraft(text: 'A')))
        ..conflicts = 2;
      final actions = RemoteVoiceActions(_Agent(), _ChatApi(store));

      await expectLater(
        actions.appendDraft('c1', 'B'),
        throwsA(isA<AgentApiException>()),
      );
      expect(store.savedTexts, isEmpty);
    });
  });
}

Chat _chat({required ChatDraft draft, int draftRevision = 0}) => Chat(
  id: 'c1',
  hostId: 'h1',
  title: 'Chat',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  draft: draft,
  draftRevision: draftRevision,
);

final class _Agent implements AgentApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ChatApi implements ChatApi {
  _ChatApi(this.chatStore);

  @override
  final ChatStore chatStore;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Store implements ChatStore {
  _Store(this.value);

  Chat value;
  int conflicts = 0;
  String? textAfterConflict;
  int reads = 0;
  List<String> savedTexts = [];
  ChatDraft? lastDraft;
  int? lastExpectedRevision;

  @override
  Future<Chat?> chat(String id) async {
    reads++;
    return value;
  }

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async {
    if (conflicts > 0) {
      conflicts--;
      if (textAfterConflict case final text?) {
        value = value.copyWith(
          draft: ChatDraft(text: text),
          draftRevision: value.draftRevision + 1,
        );
      }
      throw const AgentApiException(409, 'draft_conflict', 'conflict');
    }
    savedTexts = [...savedTexts, draft.text];
    lastDraft = draft;
    lastExpectedRevision = expectedRevision;
    value = value.copyWith(
      draft: draft,
      draftRevision: value.draftRevision + 1,
    );
    return value.draftRevision;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
