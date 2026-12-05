/// Владение нативными распознавателями внутри worker-изолята.
///
/// Одинаковые пути не означают одинаковые веса: после переустановки файл
/// может измениться даже без смены ревизии в манифесте.
library;

/// Поколение локальной установки; уникально за время жизни сервиса.
typedef SpeechInstallation = ({String id, String revision, int generation});

/// Ссылка на распознаватель, действительная до [release].
final class SpeechRecognizerLease<R> {
  SpeechRecognizerLease._(this.recognizer, this._release);

  final R recognizer;
  void Function()? _release;

  /// Отпускает ссылку после освобождения нативного потока.
  void release() {
    final release = _release;
    _release = null;
    release?.call();
  }
}

/// Хранит текущий распознаватель модели и сохраняет старый для живых потоков.
final class SpeechRecognizerCache<R> {
  SpeechRecognizerCache(this._free);

  final void Function(R) _free;
  final _current = <String, _Entry<R>>{};

  /// Получает ссылку для одного потока или одного офлайн-декодирования.
  SpeechRecognizerLease<R> acquire(SpeechInstallation key, R Function() load) {
    var entry = _current[key.id];
    if (entry == null || entry.key != key) {
      retire(key.id);
      entry = _current[key.id] = _Entry(key, load());
    }
    final retained = entry;
    retained.references++;
    return SpeechRecognizerLease._(retained.recognizer, () {
      retained.references--;
      if (retained.retired && retained.references == 0) {
        _free(retained.recognizer);
      }
    });
  }

  /// Запрещает повторную выдачу. Освобождает сейчас или с последней ссылкой.
  void retire(String id) {
    final entry = _current.remove(id);
    if (entry == null) return;
    entry.retired = true;
    if (entry.references == 0) _free(entry.recognizer);
  }

  /// Выводит из обращения все оставшиеся модели при остановке worker-а.
  void clear() {
    for (final id in _current.keys.toList()) {
      retire(id);
    }
  }
}

final class _Entry<R> {
  _Entry(this.key, this.recognizer);

  final SpeechInstallation key;
  final R recognizer;
  int references = 0;
  bool retired = false;
}
