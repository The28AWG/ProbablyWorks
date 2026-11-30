import 'package:pw_server/src/api/sse_replay.dart';
import 'package:test/test.dart';

void main() {
  test('numbers every event and returns only replayable ones', () {
    final journal = SseEventJournal();
    final first = Object();
    final delta = Object();
    final second = Object();

    expect(
      journal.record(first, replayable: true, chatId: 'c1', heavy: false),
      1,
    );
    // Дельта занимает номер, но не место в журнале.
    expect(
      journal.record(delta, replayable: false, chatId: 'c1', heavy: true),
      2,
    );
    expect(
      journal.record(second, replayable: true, chatId: 'c1', heavy: false),
      3,
    );

    expect(journal.seqOf(first), 1);
    expect(journal.seqOf(delta), 2);
    expect(journal.seqOf(second), 3);
    expect(journal.lastSeq, 3);

    final plan = journal.resumeFrom(1) as SseReplayAvailable;
    expect(plan.entries.map((entry) => entry.seq), [3]);
    expect(plan.entries.single.event, same(second));
  });

  test('resets when the requested sequence was evicted', () {
    final journal = SseEventJournal(maxEntries: 2);
    for (var i = 0; i < 3; i++) {
      journal.record(Object(), replayable: true, chatId: null, heavy: false);
    }

    expect(journal.length, 2);
    expect(journal.evictedThrough, 1);
    // Клиент видел событие 1, значит всё после него ещё в журнале.
    final available = journal.resumeFrom(1) as SseReplayAvailable;
    expect(available.entries.map((entry) => entry.seq), [2, 3]);
    // А более старое место уже не восстановить.
    expect((journal.resumeFrom(0) as SseReplayReset).reason, 'expired');
  });

  test('resets for a sequence from the future', () {
    final journal = SseEventJournal()
      ..record(Object(), replayable: true, chatId: null, heavy: false);
    expect((journal.resumeFrom(99) as SseReplayReset).reason, 'unknown');
  });

  test('drops events older than the replay window', () {
    var now = DateTime.utc(2026, 11, 30, 12);
    final journal = SseEventJournal(
      maxAge: const Duration(minutes: 5),
      now: () => now,
    )..record(Object(), replayable: true, chatId: null, heavy: false);
    expect(journal.length, 1);

    now = now.add(const Duration(minutes: 6));
    expect(journal.resumeFrom(0), isA<SseReplayReset>());
    expect(journal.length, 0);
  });

  test('clear starts numbering from scratch', () {
    final journal = SseEventJournal()
      ..record(Object(), replayable: true, chatId: null, heavy: false)
      ..clear();
    expect(journal.lastSeq, 0);
    expect(journal.length, 0);
    expect(journal.nextSeq(), 1);
  });
}
