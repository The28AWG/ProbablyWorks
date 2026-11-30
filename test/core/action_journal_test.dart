import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/core/data/action_journal_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';

void main() {
  late AppDatabase db;
  late ActionJournalRepository journal;
  final now = DateTime.utc(2026, 11, 30, 12);

  setUp(() {
    db = openInMemoryDatabase();
    journal = ActionJournalRepository(db);
  });

  tearDown(() => db.close());

  ActionJournalEntry entry(
    String id, {
    ActionUndoKind kind = ActionUndoKind.settingChange,
    String targetId = 'titleModel',
    Duration ttl = const Duration(seconds: 30),
    ActionOrigin? origin,
  }) => ActionJournalEntry(
    action: ActionUndo(
      id: id,
      kind: kind,
      targetId: targetId,
      title: targetId,
      createdAt: now,
      expiresAt: now.add(ttl),
      origin: origin,
    ),
    payload: const {'value': 'old'},
  );

  test('pending returns live actions and filters expired ones', () async {
    await journal.record(entry('live'));
    await journal.record(
      entry('expired', targetId: 'other', ttl: const Duration(seconds: -1)),
    );

    final pending = await journal.pending(now);
    expect([for (final item in pending) item.action.id], ['live']);
    expect((await journal.expired(now)).single.action.id, 'expired');
  });

  test('new action on the same target supersedes the previous one', () async {
    await journal.record(entry('first'));
    await journal.record(entry('second'));

    final pending = await journal.pending(now);
    expect([for (final item in pending) item.action.id], ['second']);
    // Прежняя запись удаляется, а не остаётся отменённой: иначе таблица
    // росла бы с каждой настройкой.
    expect(await journal.byId('first'), isNull);
  });

  test(
    'markUndone is idempotent and keeps the record for a clear error',
    () async {
      await journal.record(entry('done'));
      await journal.markUndone('done', at: now);
      await journal.markUndone('done', at: now);

      expect(await journal.pending(now), isEmpty);
      expect((await journal.byId('done'))?.isUndone, isTrue);
    },
  );

  test('deleteFinished removes undone entries after the window', () async {
    await journal.record(entry('done'));
    await journal.markUndone('done', at: now);

    expect(
      await journal.deleteFinished(now.add(const Duration(seconds: 31))),
      1,
    );
    expect(await journal.byId('done'), isNull);
  });

  test('origin is stored without the raw session id', () async {
    await journal.record(
      entry(
        'origin',
        origin: ActionOrigin(
          actor: ActionActor.user,
          sessionFingerprint: '12ab',
          deviceKey: 'device',
          deviceName: 'Telephone',
          at: now,
        ),
      ),
    );
    final saved = (await journal.pending(now)).single.action;
    expect(saved.origin?.deviceName, 'Telephone');
    expect(saved.origin?.sessionFingerprint, '12ab');
  });
}
