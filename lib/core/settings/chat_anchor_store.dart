import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Позиция ленты чата, запомненная на этом устройстве.
///
/// Общий курсор прочтения живёт на сервере и определяет, откуда начинаются
/// новые сообщения. Якорь ленты — другое: это `seq` сообщения, которое было
/// верхним в окне, когда пользователь ушёл из чата. Позиция прокрутки личная
/// для устройства, поэтому она хранится в [ClientSettings], а не в снимке
/// чата: прочтение на телефоне не перетягивает ленту десктопа.
///
/// Null вместо `seq` означает «пользователь был у нижней границы». Такой
/// якорь не нужен: при следующем открытии лента и так покажет конец. Значение
/// отсутствует, пока пользователь ни разу не отходил от конца.
final class ChatAnchorStore {
  /// Общий экземпляр для [settings]. Повторный вызов возвращает тот же.
  factory ChatAnchorStore(ClientSettings settings) =>
      _shared[settings] ??= ChatAnchorStore._(settings);

  ChatAnchorStore._(this._settings);

  /// Один экземпляр на [ClientSettings].
  ///
  /// Экран чата и список чатов держат каждый свою ссылку, но настройки у них
  /// общие. Разные кэши возвращали бы устаревшую позицию: запись из чата не
  /// была бы видна списку, и handoff уносил бы старое место.
  static final _shared = Expando<ChatAnchorStore>();

  final ClientSettings _settings;

  /// Кэш на время жизни хранилища: прокрутка сообщает позицию часто, а
  /// чтение настроек — асинхронное. Кэш также различает «не читали» и
  /// «читали, якоря нет».
  final _cache = <String, int?>{};

  /// Возвращает сохранённый `seq` верхнего видимого сообщения.
  ///
  /// `null` — якоря нет: ленту нужно открыть у конца. Ошибка хранилища тоже
  /// даёт `null`: потерянная позиция хуже, чем лишний переход к концу.
  Future<int?> read(String chatId) async {
    if (_cache.containsKey(chatId)) return _cache[chatId];
    int? seq;
    try {
      final raw = await _settings.read(_key(chatId));
      seq = int.tryParse(raw ?? '');
      if (seq != null && seq <= 0) seq = null;
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot read chat $chatId anchor', error, stack);
    }
    _cache[chatId] = seq;
    return seq;
  }

  /// Запоминает позицию. `null` очищает якорь: пользователь у нижней границы.
  ///
  /// Повтор той же позиции не пишет настройки ещё раз: прокрутка вызывает
  /// метод часто, а фактическое значение меняется редко. Ошибка записи не
  /// мешает чтению в этом окне — кэш уже обновлён, — но после перезапуска
  /// останется прежняя позиция.
  Future<void> write(String chatId, int? seq) async {
    final value = seq != null && seq > 0 ? seq : null;
    if (_cache.containsKey(chatId) && _cache[chatId] == value) return;
    _cache[chatId] = value;
    try {
      await _settings.write(_key(chatId), value?.toString());
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot write chat $chatId anchor', error, stack);
    }
  }

  /// Удаляет якорь удалённого чата, чтобы настройки не копили мусор.
  Future<void> forget(String chatId) async {
    _cache.remove(chatId);
    try {
      await _settings.write(_key(chatId), null);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot remove chat $chatId anchor', error, stack);
    }
  }

  static String _key(String chatId) =>
      '${ClientSettingsKeys.chatAnchorPrefix}$chatId';
}
