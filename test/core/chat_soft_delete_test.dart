import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';

void main() {
  late AppDatabase db;
  late ChatRepository chats;
  final now = DateTime.utc(2026, 11, 30, 12);

  setUp(() async {
    db = openInMemoryDatabase();
    chats = ChatRepository(db);
    await HostRepository(db, MemorySecretStore()).ensureLocalHost(now);
    await chats.saveChat(
      Chat(
        id: 'root',
        hostId: 'local',
        title: 'Основной',
        createdAt: now,
        updatedAt: now,
      ),
    );
    await chats.saveChat(
      Chat(
        id: 'child',
        hostId: 'local',
        title: 'Субагент',
        kind: ChatKind.subagent,
        parentChatId: 'root',
        rootChatId: 'root',
        depth: 1,
        createdAt: now,
        updatedAt: now,
      ),
    );
  });

  tearDown(() => db.close());

  test('soft delete hides the tree and restore brings it back', () async {
    final marked = await chats.softDeleteChat('root', now);
    expect(marked, unorderedEquals(['root', 'child']));

    expect(await chats.chat('root'), isNull);
    expect(await chats.chatIds(), isEmpty);
    expect(await chats.allChats(), isEmpty);
    expect(await chats.allChats(includeDeleted: true), hasLength(2));
    expect(await chats.watchChats().first, isEmpty);
    expect(await chats.unreadTotal(), 0);

    expect(await chats.restoreChats(marked), 2);
    expect((await chats.chat('root'))?.title, 'Основной');
    expect(await chats.watchChats().first, hasLength(1));
  });

  test(
    'soft delete does not revive a child with its own undo window',
    () async {
      expect(await chats.softDeleteChat('child', now), ['child']);

      final marked = await chats.softDeleteChat('root', now);
      expect(marked, ['root'], reason: 'у ребёнка уже есть своё удаление');

      expect(await chats.restoreChats(marked), 1);
      expect(await chats.chat('root'), isNotNull);
      expect(await chats.chat('child'), isNull);
    },
  );

  test('hard delete removes a soft-deleted tree', () async {
    await chats.softDeleteChat('root', now);
    final tree = await chats.chatAndDescendants('root', includeDeleted: true);
    expect(tree, hasLength(2));

    await chats.deleteChat('root');
    expect(await chats.allChats(includeDeleted: true), isEmpty);
  });
}
