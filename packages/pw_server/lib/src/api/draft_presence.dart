/// Курсор одного окна в общем черновике.
///
/// Присутствие живёт только в памяти процесса: это подсказка «где печатает
/// другой экран», а не данные черновика. После перезапуска сервера курсоры
/// исчезают, а текст остаётся в CRDT.
final class DraftPresenceEntry {
  const DraftPresenceEntry({
    required this.chatId,
    required this.sessionId,
    required this.deviceName,
    required this.offset,
    required this.selectionEnd,
    required this.updatedAt,
  });

  final String chatId;
  final String sessionId;
  final String deviceName;
  final int offset;
  final int? selectionEnd;
  final DateTime updatedAt;

  DraftPresenceEntry copyWith({
    String? chatId,
    String? sessionId,
    String? deviceName,
    int? offset,
    int? selectionEnd,
    DateTime? updatedAt,
  }) => DraftPresenceEntry(
    chatId: chatId ?? this.chatId,
    sessionId: sessionId ?? this.sessionId,
    deviceName: deviceName ?? this.deviceName,
    offset: offset ?? this.offset,
    selectionEnd: selectionEnd ?? this.selectionEnd,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

/// Курсоры по чатам. Одна запись на сессию: повторный сдвиг каретки заменяет
/// прежнюю, а не копит историю.
final class DraftPresenceRegistry {
  DraftPresenceRegistry({this.ttl = const Duration(seconds: 20)});

  final Duration ttl;
  final _byChat = <String, Map<String, DraftPresenceEntry>>{};

  /// Есть ли уже хотя бы один курсор этого чата.
  ///
  /// Нужно, чтобы проверять существование чата только на первом PUT окна, а не
  /// на каждом сдвиге каретки.
  bool containsChat(String chatId) => _byChat.containsKey(chatId);

  /// Обновляет курсор и сообщает, было ли это первое появление окна в чате.
  ///
  /// Новому окну нужно увидеть уже стоящие каретки, а не ждать, пока сосед
  /// сдвинется. Поэтому первый PUT рассылает весь живой набор, а последующие —
  /// только изменившуюся запись.
  ({DraftPresenceEntry entry, bool isNew}) update({
    required String chatId,
    required String sessionId,
    required String deviceName,
    required int offset,
    int? selectionEnd,
    required DateTime now,
  }) {
    final entry = DraftPresenceEntry(
      chatId: chatId,
      sessionId: sessionId,
      deviceName: deviceName,
      offset: offset,
      selectionEnd: selectionEnd,
      updatedAt: now,
    );
    final map = _byChat.putIfAbsent(chatId, () => {});
    final isNew = !map.containsKey(sessionId);
    map[sessionId] = entry;
    return (entry: entry, isNew: isNew);
  }

  /// Живые курсоры чата. Устаревшие записи не отдаются и удаляются: окно
  /// могло закрыться без отдельного «до свидания».
  List<DraftPresenceEntry> of(String chatId, DateTime now) {
    final map = _byChat[chatId];
    if (map == null) return const [];
    map.removeWhere((_, entry) => now.difference(entry.updatedAt) > ttl);
    if (map.isEmpty) {
      _byChat.remove(chatId);
      return const [];
    }
    return map.values.toList(growable: false);
  }

  /// Удаляет курсоры чата. Возвращает записи, о которых нужно сообщить
  /// остальным окнам.
  List<DraftPresenceEntry> cleanupChat(String chatId) {
    final map = _byChat.remove(chatId);
    return map == null ? const [] : map.values.toList(growable: false);
  }

  /// Убирает курсор одной сессии в чате.
  DraftPresenceEntry? remove({
    required String chatId,
    required String sessionId,
  }) {
    final map = _byChat[chatId];
    if (map == null) return null;
    final removed = map.remove(sessionId);
    if (map.isEmpty) _byChat.remove(chatId);
    return removed;
  }

  /// Удаляет курсоры сессии во всех чатах.
  List<DraftPresenceEntry> removeSession(String sessionId) {
    final removed = <DraftPresenceEntry>[];
    for (final entry in _byChat.entries.toList()) {
      final cursor = entry.value.remove(sessionId);
      if (cursor != null) removed.add(cursor);
      if (entry.value.isEmpty) _byChat.remove(entry.key);
    }
    return removed;
  }
}
