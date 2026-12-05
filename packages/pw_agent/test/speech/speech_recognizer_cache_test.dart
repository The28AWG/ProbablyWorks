import 'package:pw_agent/agent/speech/speech_recognizer_cache.dart';
import 'package:test/test.dart';

void main() {
  const first = (id: 'en', revision: 'r1', generation: 1);
  const reinstall = (id: 'en', revision: 'r1', generation: 2);

  test(
    'reinstall and removal preserve open streams until the last release',
    () {
      final freed = <String>[];
      final cache = SpeechRecognizerCache<String>(freed.add);
      final one = cache.acquire(first, () => 'old');
      final two = cache.acquire(first, () => fail('duplicate load'));
      final three = cache.acquire(reinstall, () => 'new');
      expect(two.recognizer, 'old');
      expect(three.recognizer, 'new');
      cache.retire(first.id);
      two
        ..release()
        ..release();
      expect(freed, isEmpty);
      three.release();
      expect(freed, ['new']);
      one.release();
      cache.clear();
      expect(freed, ['new', 'old']);
    },
  );

  test(
    'idle recognizers are freed on revision change, removal and shutdown',
    () {
      final freed = <String>[];
      final cache = SpeechRecognizerCache<String>(freed.add);
      cache.acquire(first, () => 'offline-1').release();
      cache
          .acquire(first, () => fail('must reuse cached recognizer'))
          .release();
      cache.acquire((
        id: 'en',
        revision: 'r2',
        generation: 1,
      ), () => 'offline-2').release();
      expect(freed, ['offline-1']);
      cache.retire('en');
      expect(freed, ['offline-1', 'offline-2']);

      cache.acquire(first, () => 'after-remove').release();
      cache.clear();
      expect(freed, ['offline-1', 'offline-2', 'after-remove']);
    },
  );
}
