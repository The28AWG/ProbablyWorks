import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';

void main() {
  group('ChatOutbox persistence', () {
    test('a queued message with bytes survives a new store instance', () async {
      final settings = MemoryClientSettings();
      final outbox = ChatOutbox(settings);
      await outbox.enqueue(
        _message(
          attachments: [
            AttachmentRef(
              name: 'photo.png',
              mode: AttachmentMode.file,
              mimeType: 'image/png',
              sizeBytes: 3,
              bytes: Uint8List.fromList([1, 2, 3]),
            ),
          ],
        ),
      );

      // Новый экземпляр поверх того же хранилища — как после перезапуска.
      final restored = ChatOutbox(MemoryClientSettings({...settings.values}));
      await restored.loaded;
      final actions = restored.actionsFor('p1', chatId: 'c1');
      expect(actions, hasLength(1));
      final attachment = actions.single.attachments.single;
      expect(attachment.name, 'photo.png');
      expect(attachment.bytes, [1, 2, 3]);
      expect(actions.single.clientMessageId, 'm1');
    });

    test(
      'a queued message keeps its intent across a new store instance',
      () async {
        final settings = MemoryClientSettings();
        final outbox = ChatOutbox(settings);
        await outbox.enqueue(_message(promptKind: QueuedPromptKind.queue));

        final restored = ChatOutbox(MemoryClientSettings({...settings.values}));
        await restored.loaded;

        expect(
          restored.actionsFor('p1', chatId: 'c1').single.promptKind,
          QueuedPromptKind.queue,
        );
      },
    );

    test('an attachment with bytes keeps its server id', () async {
      final settings = MemoryClientSettings();
      final outbox = ChatOutbox(settings);
      await outbox.enqueue(
        _message(
          attachments: [
            AttachmentRef(
              name: 'photo.png',
              mode: AttachmentMode.file,
              id: 'upload-1',
              mimeType: 'image/png',
              sizeBytes: 3,
              bytes: Uint8List.fromList([1, 2, 3]),
            ),
          ],
        ),
      );

      final restored = ChatOutbox(MemoryClientSettings({...settings.values}));
      await restored.loaded;
      final attachment = restored
          .actionsFor('p1', chatId: 'c1')
          .single
          .attachments
          .single;
      // id вместе с байтами: восстановление не должно оставлять ссылку
      // на серверное содержимое потерянной.
      expect(attachment.id, 'upload-1');
      expect(attachment.bytes, [1, 2, 3]);
    });

    test('a corrupted entry does not remove the rest', () async {
      final settings = MemoryClientSettings({
        ClientSettingsKeys.chatOutbox:
            '{"version":1,"actions":[{"kind":"unknown"},'
            '{"id":"a","profileId":"p1","chatId":"c1","kind":"message",'
            '"createdAt":"2026-01-01T00:00:00Z","title":"t","text":"t",'
            '"clientMessageId":"m1"}]}',
      });
      final outbox = ChatOutbox(settings);
      await outbox.loaded;
      expect(outbox.actionsFor('p1'), hasLength(1));
    });
  });

  group('ChatOutbox flush', () {
    test('a message is sent exactly once and removed', () async {
      final api = _FakeChatApi();
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_message());

      await outbox.flush(api, profileId: 'p1');
      await outbox.flush(api, profileId: 'p1');

      expect(api.sessionApi.submits, ['m1']);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a queued message keeps its intent when replayed', () async {
      final api = _FakeChatApi();
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_message(promptKind: QueuedPromptKind.queue));

      await outbox.flush(api, profileId: 'p1');

      expect(api.sessionApi.receivedKinds, [QueuedPromptKind.queue]);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a lost response is retried with the same id without a duplicate', () async {
      final api = _FakeChatApi()..sessionApi.failNextSubmit = true;
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_message());

      await outbox.flush(api, profileId: 'p1');
      final pending = outbox.actionsFor('p1').single;
      expect(pending.state, PendingActionState.pending);
      expect(pending.attempts, 1);

      api.sessionApi.failNextSubmit = false;
      await outbox.flush(api, profileId: 'p1');

      // Сервер получил один и тот же id дважды, но записал сообщение один раз.
      expect(api.sessionApi.receivedIds, ['m1', 'm1']);
      expect(api.sessionApi.messages, 1);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a vanished queue item cancels the action with a reason', () async {
      final api = _FakeChatApi();
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_queueRemove());

      await outbox.flush(api, profileId: 'p1');

      final action = outbox.actionsFor('p1').single;
      expect(action.state, PendingActionState.cancelled);
      expect(action.cancelReason, PendingCancelReason.queueItemGone);
    });

    test('a queue item is re-read before it is removed', () async {
      final api = _FakeChatApi()
        ..sessionApi.queueItems = [const QueuedPrompt.user('do it', id: 'q1')];
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_queueRemove());

      await outbox.flush(api, profileId: 'p1');

      expect(api.sessionApi.taken, ['q1']);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a closed approval card is not resolved after reconnect', () async {
      final api = _FakeChatApi();
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_approval());

      await outbox.flush(api, profileId: 'p1');

      expect(api.interactions.resolved, isEmpty);
      final action = outbox.actionsFor('p1').single;
      expect(action.state, PendingActionState.cancelled);
      expect(action.cancelReason, PendingCancelReason.cardGone);
    });

    test('a live approval card is resolved after reconnect', () async {
      final api = _FakeChatApi()
        ..interactions.serverCards = [
          const ApprovalRequest(
            id: 'a1',
            chatId: 'c1',
            toolName: 'write_file',
            summary: 'a.txt',
            reason: 'ask',
          ),
        ];
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_approval());

      await outbox.flush(api, profileId: 'p1');

      expect(api.interactions.resolved, ['a1']);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('a card missing from the client cache is re-read before deciding', () async {
      // После перезапуска кэш карточек пуст, пока чат не открыт: снимок с
      // сервера должен восполнить его, иначе живая карточка выглядит закрытой.
      final api = _FakeChatApi()
        ..interactions.serverCards = [
          const ApprovalRequest(
            id: 'a1',
            chatId: 'c1',
            toolName: 'write_file',
            summary: 'a.txt',
            reason: 'ask',
          ),
        ];
      expect(api.interactions.cards, isEmpty);

      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_approval());

      await outbox.flush(api, profileId: 'p1');

      expect(api.interactions.refreshed, ['c1']);
      expect(api.interactions.resolved, ['a1']);
      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('an action for a deleted chat is forgotten', () async {
      final api = _FakeChatApi()..sessionApi.goneNextSubmit = true;
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_message());

      await outbox.flush(api, profileId: 'p1');

      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('actions of a deleted chat are forgotten', () async {
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_message());
      await outbox.forgetChats('p1', ['c1']);

      expect(outbox.actionsFor('p1'), isEmpty);
    });

    test('the latest intent for one queue item wins', () async {
      final outbox = ChatOutbox(MemoryClientSettings());
      await outbox.enqueue(_queueRemove());
      await outbox.enqueue(_queuePromote());

      final actions = outbox.actionsFor('p1');
      expect(actions, hasLength(1));
      expect(actions.single.kind, PendingActionKind.queuePromote);

      await outbox.dismiss('p1', actions.single.id);
      expect(outbox.actionsFor('p1'), isEmpty);
    });
  });
}

PendingAction _message({
  List<AttachmentRef> attachments = const [],
  QueuedPromptKind promptKind = QueuedPromptKind.steer,
}) => PendingAction.message(
  id: 'action-1',
  profileId: 'p1',
  chatId: 'c1',
  createdAt: DateTime.utc(2026),
  text: 'hello',
  clientMessageId: 'm1',
  promptKind: promptKind,
  attachments: attachments,
);

PendingAction _queueRemove() => PendingAction.queueRemove(
  id: 'action-q1',
  profileId: 'p1',
  chatId: 'c1',
  createdAt: DateTime.utc(2026),
  itemId: 'q1',
  text: 'do it',
);

PendingAction _queuePromote() => PendingAction.queuePromote(
  id: 'action-q2',
  profileId: 'p1',
  chatId: 'c1',
  createdAt: DateTime.utc(2026, 1, 2),
  itemId: 'q1',
  text: 'do it',
);

PendingAction _approval() => PendingAction.approval(
  id: 'action-a1',
  profileId: 'p1',
  chatId: 'c1',
  createdAt: DateTime.utc(2026),
  requestId: 'a1',
  decision: const ApprovalDecision.allowOnce(),
  title: 'write_file',
);

final class _FakeChatApi implements ChatApi {
  final sessionApi = _FakeSession();
  final interactions = _FakeInteractions();

  @override
  ChatSessionApi session(String chatId) => sessionApi;

  @override
  InteractionsStore get broker => interactions;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

final class _FakeSession implements ChatSessionApi {
  final submits = <String?>[];
  final receivedIds = <String?>[];
  final receivedKinds = <QueuedPromptKind>[];
  final taken = <String>[];
  var messages = 0;
  var failNextSubmit = false;
  var goneNextSubmit = false;
  var queueItems = <QueuedPrompt>[];

  @override
  Future<void> submit(
    String text, {
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
    bool sendNow = false,
    QueuedPromptKind kind = QueuedPromptKind.steer,
    String? clientMessageId,
  }) async {
    receivedIds.add(clientMessageId);
    receivedKinds.add(kind);
    if (goneNextSubmit) {
      goneNextSubmit = false;
      throw const AgentApiException(404, 'chat_not_found', 'chat is gone');
    }
    if (failNextSubmit) {
      failNextSubmit = false;
      // Сервер уже записал сообщение, но ответ не дошёл.
      if (!submits.contains(clientMessageId)) {
        submits.add(clientMessageId);
        messages++;
      }
      throw http.ClientException('connection lost');
    }
    if (submits.contains(clientMessageId)) return;
    submits.add(clientMessageId);
    messages++;
  }

  @override
  Future<void> restoreUnanswered() => Future<void>.value();

  @override
  List<QueuedPrompt> get queue => queueItems;

  @override
  int get queueRevision => 1;

  @override
  Future<bool> promoteQueued(
    String itemId, {
    required int expectedRevision,
  }) async => queueItems.any((item) => item.id == itemId);

  @override
  Future<QueuedPrompt?> takeQueued(
    String itemId, {
    required int expectedRevision,
    bool undoable = true,
    ActionOrigin? origin,
  }) async {
    final item = queueItems.where((entry) => entry.id == itemId).firstOrNull;
    if (item == null) return null;
    queueItems = [
      for (final entry in queueItems)
        if (entry.id != itemId) entry,
    ];
    taken.add(itemId);
    return item;
  }

  @override
  bool get isRunning => false;

  @override
  TurnSnapshot get turnSnapshot => const TurnSnapshot();

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatSessionApi is not used in this test');
}

/// Кэш карточек как у удалённого клиента: живые события и снимок с сервера
/// наполняют разные поля, а `refresh` — единственный способ перечитать снимок.
final class _FakeInteractions implements InteractionsStore {
  final resolved = <String>[];
  final refreshed = <String>[];
  var serverCards = <ApprovalRequest>[];
  var cards = <ApprovalRequest>[];

  @override
  Future<void> refresh(String chatId) async {
    refreshed.add(chatId);
    cards = [...serverCards];
  }

  @override
  List<ApprovalRequest> pendingApprovals(String chatId) => cards;

  @override
  Future<void> resolveApproval(
    String requestId,
    ApprovalDecision decision,
  ) async {
    resolved.add(requestId);
    cards = [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('InteractionsStore is not used in this test');
}
