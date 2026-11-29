import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/core/settings/chat_anchor_store.dart';
import 'package:probably_works/core/settings/client_settings.dart';

void main() {
  test('reads a saved position and remembers it in memory', () async {
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c1': '12',
    });
    final store = ChatAnchorStore(settings);

    final first = await store.read('c1');
    expect(first, 12);
    // Повторное чтение не ходит в хранилище: значение уже в кэше.
    settings.values.remove('${ClientSettingsKeys.chatAnchorPrefix}c1');
    expect(await store.read('c1'), first);
  });

  test('shares one cache between callers with the same settings', () async {
    final settings = MemoryClientSettings();
    final list = ChatAnchorStore(settings);
    final chat = ChatAnchorStore(settings);
    expect(identical(list, chat), isTrue);

    await list.read('c1');
    await chat.write('c1', 30);

    // Список чатов не должен вернуть устаревшую ячейку: именно её он отдаёт
    // в handoff, когда чат читают на другом экране.
    expect(await list.read('c1'), 30);
    expect(settings.values['${ClientSettingsKeys.chatAnchorPrefix}c1'], '30');
  });

  test('writes only a new position and clears the anchor at the end', () async {
    final settings = MemoryClientSettings();
    final store = ChatAnchorStore(settings);
    final key = '${ClientSettingsKeys.chatAnchorPrefix}c1';

    await store.write('c1', 7);
    expect(settings.values[key], '7');

    await store.write('c1', 7);
    settings.values[key] = 'stale';
    await store.write('c1', 7);
    // Значение не переписывается, если позиция не изменилась.
    expect(settings.values[key], 'stale');

    await store.write('c1', null);
    expect(settings.values.containsKey(key), isFalse);
  });

  test('ignores a negative or zero position', () async {
    final settings = MemoryClientSettings();
    final store = ChatAnchorStore(settings);

    await store.write('c1', -3);

    expect(await store.read('c1'), isNull);
    expect(
      settings.values.containsKey('${ClientSettingsKeys.chatAnchorPrefix}c1'),
      isFalse,
    );
  });

  test('forgets a deleted chat', () async {
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c1': '5',
    });
    final store = ChatAnchorStore(settings);

    await store.forget('c1');

    expect(await store.read('c1'), isNull);
    expect(
      settings.values.containsKey('${ClientSettingsKeys.chatAnchorPrefix}c1'),
      isFalse,
    );
  });
}
