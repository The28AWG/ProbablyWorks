import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/voice/data/remote_voice_actions.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';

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

    test('переживает смену эпохи и переносит диктовку', () async {
      final store = _CrdtStore(_chat(draft: const ChatDraft(text: 'hello')));
      final actions = RemoteVoiceActions(_Agent(), _ChatApi(store));

      await actions.appendDraft('c1', 'voice');

      expect(store.merges, 2);
      expect(store.crdt.epoch, 1);
      expect(store.crdt.text, contains('voice'));
      expect(store.crdt.text, contains('X'));
    });

    test('сжатие истории в том же ответе не дублирует диктовку', () async {
      final store = _CrdtStore(_chat(draft: const ChatDraft(text: 'hello')))
        ..compactBeforeMerge = false
        ..compactAfterMerge = true;
      final actions = RemoteVoiceActions(_Agent(), _ChatApi(store));

      await actions.appendDraft('c1', 'voice');

      // Сервер слил фрагмент и сразу пересобрал историю: подтверждение не
      // должно превращаться в повторную вставку поверх уже слитого текста.
      expect(store.merges, 1);
      expect(store.crdt.epoch, 1);
      expect('voice'.allMatches(store.crdt.text), hasLength(1));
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

/// Backend с CRDT, который перед первым слиянием пересобирает историю.
final class _CrdtStore implements ChatStore, DraftCrdtPersistence {
  _CrdtStore(this.value) : crdt = DraftCrdtState.fromText(value.draft.text) {
    value = value.copyWith(
      draftCrdt: crdt,
      draftCrdtRevision: revision,
      draftRevision: draftRevision,
    );
  }

  Chat value;
  DraftCrdtState crdt;
  var revision = 0;
  var draftRevision = 0;
  var merges = 0;
  var compactBeforeMerge = true;

  /// Сжать историю в том же ответе, который слил присланное состояние.
  var compactAfterMerge = false;

  @override
  Future<Chat?> chat(String id) async => value.copyWith(
    draftCrdt: crdt,
    draftCrdtRevision: revision,
    draftRevision: draftRevision,
  );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    merges++;
    if (compactBeforeMerge) {
      // Другое устройство дописало « X» и отправило сообщение/сжало
      // историю до прихода диктовки.
      compactBeforeMerge = false;
      crdt = DraftCrdtState.fromText('hello X', epoch: 1);
      revision++;
      draftRevision++;
    }
    final before = crdt;
    final accepted = state.epoch >= crdt.epoch;
    final DraftCrdtState merged;
    if (state.epoch < crdt.epoch) {
      merged = crdt;
    } else if (state.epoch > crdt.epoch) {
      merged = state;
    } else {
      merged = crdt.merge(state);
    }
    final next = compactAfterMerge ? merged.compacted() : merged;
    crdt = next.needsCompaction(1024) ? next.compacted() : next;
    final stateChanged = crdt != before;
    final textChanged = crdt.text != value.draft.text;
    if (stateChanged) revision++;
    if (textChanged) draftRevision++;
    value = value.copyWith(
      draft: ChatDraft(text: crdt.text),
      draftCrdt: crdt,
      draftCrdtRevision: revision,
      draftRevision: draftRevision,
    );
    return DraftCrdtMergeResult(
      revision: revision,
      draftRevision: draftRevision,
      state: crdt,
      text: crdt.text,
      stateChanged: stateChanged,
      textChanged: textChanged,
      accepted: accepted,
    );
  }

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async => throw StateError('full snapshot fallback is not expected');

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
