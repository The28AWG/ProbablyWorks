import 'dart:collection';

/// Одно событие, которое сервер запомнил для повтора после обрыва.
///
/// Хранится доменное событие, а не готовый JSON: персонализация (`current` у
/// устройства, `own` у карточки, фильтр возможностей) зависит от экрана,
/// который переподключается. При повторе событие кодируется заново под эту
/// сессию теми же правилами, что и живой поток.
final class SseJournalEntry {
  const SseJournalEntry({
    required this.seq,
    required this.event,
    required this.at,
    required this.chatId,
    required this.heavy,
  });

  /// Сквозной номер события в рамках запуска сервера.
  final int seq;

  /// Доменное событие в исходном виде.
  final Object event;

  /// Момент записи; по нему журнал ограничивает возраст.
  final DateTime at;

  /// Чат события для фильтрации повтора по подпискам. `null` — глобальное.
  final String? chatId;

  /// Тяжёлое событие конкретного чата. Такие события нужны только экранам,
  /// где чат открыт, и повтор тоже должен это учитывать.
  final bool heavy;
}

/// Решение о том, можно ли продолжить поток с запрошенного номера.
sealed class SseReplayPlan {
  const SseReplayPlan();
}

/// Пропущенные события нашлись в журнале.
final class SseReplayAvailable extends SseReplayPlan {
  const SseReplayAvailable(this.entries);

  /// События в исходном порядке, только с номером больше запрошенного.
  final List<SseJournalEntry> entries;
}

/// Продолжить нельзя: клиент должен перечитать снимки.
final class SseReplayReset extends SseReplayPlan {
  const SseReplayReset(this.reason);

  /// `instance_changed`, `expired`, `unknown`, `invalid` или `unavailable`.
  /// Строка уходит наружу как есть, чтобы клиент мог объяснить сброс в журнале.
  final String reason;
}

/// Кольцевой журнал событий для повтора SSE.
///
/// Журнал один на запуск сервера и пополняется даже без подключённых окон:
/// иначе события, случившиеся во время обрыва, некуда было бы взять. При
/// повторе события заново кодируются под конкретную сессию, поэтому журнал
/// не хранит персонализированные данные и не может отдать чужое.
///
/// Тяжёлые дельты ответа не журналируются: повтор отдал бы половину текста, а
/// свежий `turnSnapshot` на переподключении даёт целую картину. Номер они всё
/// равно занимают, чтобы `Last-Event-ID` не выглядел отставшим от собственного
/// последнего события.
final class SseEventJournal {
  SseEventJournal({
    this.maxEntries = defaultMaxEntries,
    this.maxAge = defaultMaxAge,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// Сколько событий хранить. Дельты сюда не попадают.
  static const defaultMaxEntries = 1000;

  /// Сколько времени событие остаётся пригодным для повтора.
  static const defaultMaxAge = Duration(minutes: 5);

  final int maxEntries;
  final Duration maxAge;
  final DateTime Function() _now;
  final ListQueue<SseJournalEntry> _entries = ListQueue();

  /// Номера уже записанных событий по identity объекта.
  ///
  /// Expando слабый: событие, которое не попало в журнал и уже не нужно
  /// живым потокам, не держится в памяти только из-за номера.
  final _seqs = Expando<int>('sseEventSeq');

  /// Последний выданный номер, включая дельты и синтетические события.
  int _lastSeq = 0;

  /// Самый большой номер, вытесненный из журнала. Если клиент видел событие
  /// не новее этого значения, всё, что после, ещё здесь.
  int _evictedThrough = 0;

  /// Сколько записей сейчас в журнале; для тестов и диагностики.
  int get length => _entries.length;

  /// Последний выданный номер, включая небуферизованные события.
  int get lastSeq => _lastSeq;

  /// Номер, до которого журнал уже потерял записи.
  int get evictedThrough => _evictedThrough;

  /// Выдаёт следующий номер. Используется для событий вне общего потока
  /// (например, снимок шага при подключении).
  int nextSeq() => ++_lastSeq;

  /// Номер, уже выданный [event], или `null`.
  int? seqOf(Object event) => _seqs[event];

  /// Запоминает событие и выдаёт ему номер.
  ///
  /// [replayable] `false` для дельт: номер нужен, запись в журнал — нет.
  /// Возвращает выданный номер.
  int record(
    Object event, {
    required bool replayable,
    required String? chatId,
    required bool heavy,
  }) {
    final seq = nextSeq();
    _seqs[event] = seq;
    if (replayable) {
      _entries.add(
        SseJournalEntry(
          seq: seq,
          event: event,
          at: _now(),
          chatId: chatId,
          heavy: heavy,
        ),
      );
      _trim();
    }
    return seq;
  }

  /// Возвращает план продолжения с номера [lastSeq].
  ///
  /// `null` означает, что клиент не просил продолжение: это не ошибка, а
  /// обычное новое подключение. Решение о сбросе принимает вызывающий код по
  /// наличию заголовка, поэтому здесь `null` трактуется как пустой журнал.
  SseReplayPlan resumeFrom(int? lastSeq) {
    if (lastSeq == null) return const SseReplayAvailable([]);
    _trim();
    // Номер из будущего или из другого запуска сервера: продолжать нельзя.
    if (lastSeq > _lastSeq) {
      return const SseReplayReset('unknown');
    }
    // Записи после lastSeq могли быть вытеснены: молча пропустить их нельзя.
    if (lastSeq < _evictedThrough) {
      return const SseReplayReset('expired');
    }
    return SseReplayAvailable([
      for (final entry in _entries)
        if (entry.seq > lastSeq) entry,
    ]);
  }

  /// Очищает журнал вместе с нумерацией.
  void clear() {
    _entries.clear();
    _lastSeq = 0;
    _evictedThrough = 0;
  }

  /// Убирает записи старше [maxAge] и лишние по количеству.
  void _trim() {
    final cutoff = _now().subtract(maxAge);
    while (_entries.isNotEmpty) {
      final first = _entries.first;
      final tooMany = _entries.length > maxEntries;
      final tooOld = first.at.isBefore(cutoff);
      if (!tooMany && !tooOld) break;
      _entries.removeFirst();
      if (first.seq > _evictedThrough) _evictedThrough = first.seq;
    }
  }
}
