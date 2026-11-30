import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/cleanup/chat_deletion_service.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/undo/action_undo_service.dart';
import 'package:pw_agent/core/data/action_journal_repository.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';

void main() {
  late AppDatabase db;
  late ChatRepository chats;
  late SettingsRepository settings;
  late ActionJournalRepository journal;
  late ActionUndoService undo;
  late _FakeQueueHost queueHost;
  var now = DateTime.utc(2026, 11, 30, 12);

  setUp(() async {
    db = openInMemoryDatabase();
    chats = ChatRepository(db);
    settings = SettingsRepository(db);
    journal = ActionJournalRepository(db);
    await settings.preload();
    await HostRepository(db, MemorySecretStore()).ensureLocalHost(now);
    await chats.saveChat(
      Chat(
        id: 'c1',
        hostId: 'local',
        title: 'Рабочий чат',
        createdAt: now,
        updatedAt: now,
      ),
    );
    queueHost = _FakeQueueHost();
    undo = ActionUndoService(
      journal,
      chats,
      settings,
      _FakeDeletion(chats),
      queueHost,
    )..overrideClock(() => now);
  });

  tearDown(() async {
    undo.dispose();
    await db.close();
  });

  test('chat deletion can be undone during the window', () async {
    final marked = await chats.softDeleteChat('c1', now);
    final action = await undo.recordChatDelete(
      rootId: 'c1',
      markedIds: marked,
      title: 'Рабочий чат',
    );

    expect(action?.kind, ActionUndoKind.chatDelete);
    expect(await chats.chat('c1'), isNull);
    expect((await undo.pending()).single.id, action!.id);

    await undo.undo(action.id);

    expect(await chats.chat('c1'), isNotNull);
    expect(await undo.pending(), isEmpty);
  });

  test('queue removal is restored at the same position', () async {
    final item = const QueuedPrompt.user('исправь тест', id: 'q1');
    final action = await undo.recordQueueRemove(
      chatId: 'c1',
      item: item,
      position: 0,
    );

    await undo.undo(action!.id);

    expect(queueHost.chatId, 'c1');
    expect(queueHost.position, 0);
    expect(queueHost.item?.text, 'исправь тест');
  });

  test('settings snapshot restores the previous value', () async {
    await settings.write('titleModel', 'new-model');
    final action = await undo.recordSettingChange(
      targetId: 'titleModel',
      previous: {'value': 'old-model'},
    );

    await undo.undo(action!.id);

    expect(await settings.read('titleModel'), 'old-model');
  });

  test('settings group restores every key', () async {
    await settings.write('model', 'new-model');
    await settings.write('reasoning', 'high');
    final action = await undo.recordSettingChange(
      targetId: ActionUndoService.settingsKeysTarget(['model', 'reasoning']),
      previous: {
        'values': {'model': 'old-model', 'reasoning': 'low'},
      },
    );

    await undo.undo(action!.id);

    expect(await settings.read('model'), 'old-model');
    expect(await settings.read('reasoning'), 'low');
  });

  test('queue snapshot keeps attachment bytes', () async {
    final bytes = Uint8List.fromList([1, 2, 3, 4]);
    final item = QueuedPrompt.user(
      'посмотри файл',
      id: 'q2',
      attachments: [
        AttachmentRef(
          name: 'scan.pdf',
          mode: AttachmentMode.file,
          mimeType: 'application/pdf',
          sizeBytes: bytes.length,
          bytes: bytes,
        ),
      ],
    );
    final action = await undo.recordQueueRemove(
      chatId: 'c1',
      item: item,
      position: 0,
    );

    await undo.undo(action!.id);

    final restored = queueHost.item!.attachments.single;
    expect(restored.name, 'scan.pdf');
    expect(restored.bytes, bytes);
  });

  test('newer attention problem is not overwritten by undo', () async {
    final old = DateTime.utc(2026, 11, 30, 11);
    await chats.recordAttention(
      'c1',
      ChatAttentionTurn.failed,
      occurredAt: old,
    );
    final record = await chats.attentionRecord('c1');
    final action = await undo.recordAttentionDismiss(
      chatId: 'c1',
      title: 'Рабочий чат',
      record: record!,
    );

    // Пока окно открыто, ход снова упал: отмена не должна затереть новый итог.
    final fresh = old.add(const Duration(seconds: 10));
    await chats.recordAttention(
      'c1',
      ChatAttentionTurn.budget,
      occurredAt: fresh,
    );
    await undo.undo(action!.id);

    final current = await chats.attentionRecord('c1');
    expect(current?.turn, ChatAttentionTurn.budget);
    expect(current?.occurredAt.isAtSameMomentAs(fresh), isTrue);
  });

  test('soft delete records the snapshot and can be undone', () async {
    final marked = await undo.softDeleteChat('c1', title: 'Рабочий чат');

    expect(marked, ['c1']);
    expect(await chats.chat('c1'), isNull);
    final pending = await undo.pending();
    expect(pending.single.kind, ActionUndoKind.chatDelete);

    await undo.undo(pending.single.id);

    expect(await chats.chat('c1'), isNotNull);
  });

  test('expired action is rejected and its journal entry is cleared', () async {
    final action = await undo.recordSettingChange(
      targetId: 'titleModel',
      previous: {'value': 'old-model'},
    );
    now = now.add(const Duration(seconds: 31));

    await expectLater(
      undo.undo(action!.id),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.code,
          'code',
          'action_expired',
        ),
      ),
    );
    expect(await journal.byId(action.id), isNull);
  });

  test('undone journal entry is removed after the window', () async {
    final action = await undo.recordSettingChange(
      targetId: 'titleModel',
      previous: {'value': 'old-model'},
    );
    await undo.undo(action!.id);
    expect(await journal.byId(action.id), isNotNull);

    now = now.add(const Duration(seconds: 31));
    await undo.pending();

    expect(await journal.byId(action.id), isNull);
  });
}

/// Очередь в тесте заменена записывающим хостом.
final class _FakeQueueHost implements QueuedPromptRestoreHost {
  String? chatId;
  QueuedPrompt? item;
  int? position;

  @override
  Future<bool> restoreQueuedPrompt(
    String chatId,
    QueuedPrompt item, {
    int? position,
  }) async {
    this.chatId = chatId;
    this.item = item;
    this.position = position;
    return true;
  }
}

/// Удаление в этих тестах не выполняет побочных эффектов: проверяется журнал
/// и отмена. Разметка дерева делегируется репозиторию.
final class _FakeDeletion implements ChatDeletionService {
  _FakeDeletion(this._chats);

  final ChatRepository _chats;

  @override
  Future<List<String>> markDeleted(String chatId, {DateTime? at}) =>
      _chats.softDeleteChat(chatId, (at ?? DateTime.now()).toUtc());

  /// Побочные эффекты проверяются в ChatDeletionService, здесь не нужны.
  @override
  Future<void> afterSoftDelete(String rootId, List<String> marked) =>
      Future<void>.value();

  @override
  Future<List<String>> purge(String chatId) async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('deletion is not expected in this test');
}
