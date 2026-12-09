import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Ключи клиентских настроек. Совпадают со старыми ключами kv, чтобы
/// миграция из БД агента не требовала преобразований.
abstract final class ClientSettingsKeys {
  static const language = 'language';
  static const themeMode = 'themeMode';
  static const sidebarWidth = 'sidebarWidth';
  static const agentProfiles = 'agentProfiles';
  static const localAgentProfileId = 'localAgentProfileId';
  static const keybindings = 'keybindings';

  /// Стабильный id установки для `X-Client-Id`.
  ///
  /// Не входит в [interfacePreferences]: сброс настроек интерфейса не должен
  /// выдавать текущее устройство за новое. На web ключ живёт в `localStorage`
  /// (через `shared_preferences`), поэтому дублированная вкладка его наследует,
  /// а другой профиль браузера получает свой.
  static const clientId = 'clientId';

  /// Имя устройства, которое клиент подсказывает серверу при подключении.
  ///
  /// Основное имя хранится в реестре агента и редактируется в списке экранов.
  /// Здесь лежит только подсказка для первого появления: сброс интерфейса её
  /// не стирает, а сервер не перетирает уже заданное имя.
  static const deviceName = 'deviceName';

  /// Порядок моделей в диалоге выбора: значение `ModelSort.name`.
  static const modelSort = 'modelSort';

  /// Время последней активности окна для дайджеста «пока вас не было».
  ///
  /// Хранится на устройстве: сколько приложение было закрыто или в фоне, знает
  /// только оно. Сами счётчики дайджеста приходят с сервера и общие для всех
  /// экранов.
  static const attentionDigestLastActiveAt = 'attentionDigestLastActiveAt';

  /// Показывать дайджест после долгого отсутствия. Отсутствие значения —
  /// включено; выключение хранится как `'false'`.
  static const attentionDigestEnabled = 'attentionDigestEnabled';

  /// Показывать в шапке чата список недавних чатов. Отсутствие значения —
  /// включено; выключение хранится как `'false'`.
  static const showRecentChats = 'showRecentChats';

  /// Скрывать записи, начинающиеся с точки, в файловом менеджере хоста.
  /// Отсутствие значения — скрывать; показ хранится как `'false'`.
  static const hideHiddenHostEntries = 'hideHiddenHostEntries';

  /// Одноразовый перенос секретов GUI в keyring локального демона.
  static const daemonSecretsMigrated = 'daemonSecretsMigrated';

  /// Экспериментальная диктовка без рук с правкой черновика.
  ///
  /// Включается на конкретном экране: в этом режиме каждая пауза отправляет
  /// блок в редактор агента, а запись завершает пользователь кнопкой «стоп».
  static const dictationSmart = 'dictationSmart';

  /// Показывать отладочную ленту распознавания и обработки диктовки.
  static const dictationDebug = 'dictationDebug';

  /// Предпочтительный микрофон в виде JSON `{id, label}`.
  ///
  /// Принадлежит устройству: на телефоне и десктопе разные входные устройства.
  /// Предпочтение не жёсткое: если микрофон отключён, диктовка использует
  /// системное устройство по умолчанию.
  static const dictationMicrophone = 'dictationMicrophone';

  /// Озвучивать ответы голосового пульта.
  ///
  /// Принадлежит устройству: телефон может быть на беззвучном режиме, а
  /// настольный экран — с колонками. Отсутствие значения — включено.
  static const voiceRemoteSpeech = 'voiceRemoteSpeech';

  /// Отложенные сообщения и действия, которые ждут связи.
  ///
  /// Очередь принадлежит устройству и переживает перезапуск. В
  /// [interfacePreferences] ключ не входит: сброс внешнего вида не должен
  /// выбрасывать набранное сообщение, которое ещё не дошло до агента.
  static const chatOutbox = 'chatOutbox';

  /// Префикс ключа локальной позиции ленты чата.
  ///
  /// Полный ключ — `chatAnchor.<chatId>`. Позиция принадлежит устройству, а
  /// не серверу: телефон не должен перетягивать ленту десктопа. В
  /// [interfacePreferences] префикс не входит — сброс внешнего вида не
  /// обязан забывать, где пользователь остановился.
  static const chatAnchorPrefix = 'chatAnchor.';

  /// Предпочтения интерфейса, которые возвращает к значениям по умолчанию
  /// сброс настроек. Подключения к агентам и их токены сюда не входят.
  static const interfacePreferences = <String>[
    language,
    themeMode,
    sidebarWidth,
    keybindings,
    modelSort,
    attentionDigestEnabled,
    showRecentChats,
    hideHiddenHostEntries,
    dictationSmart,
    dictationDebug,
    dictationMicrophone,
    voiceRemoteSpeech,
  ];
}

/// Настройки интерфейса и клиентского состояния, не принадлежащие агенту.
abstract interface class ClientSettings {
  Future<String?> read(String key);
  Future<void> write(String key, String? value);
}

/// `ClientSettings` поверх `shared_preferences`.
final class SharedPreferencesClientSettings implements ClientSettings {
  SharedPreferencesClientSettings(this._prefs);

  final SharedPreferencesAsync _prefs;

  @override
  Future<String?> read(String key) => _prefs.getString(key);

  @override
  Future<void> write(String key, String? value) =>
      value == null ? _prefs.remove(key) : _prefs.setString(key, value);
}

/// Хранилище в памяти для тестов и сценариев без платформенных настроек.
final class MemoryClientSettings implements ClientSettings {
  MemoryClientSettings([Map<String, String>? values]) : values = values ?? {};

  final Map<String, String> values;

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }
}

/// Запоминает имя текущего устройства как подсказку `X-Client-Name`.
///
/// Сервер хранит имя в реестре; локальная копия нужна только для нового
/// реестра — при подключении к другому агенту или после пересоздания БД
/// агента. Ошибка записи не должна ломать переименование: имя уже сохранено
/// на сервере, а подсказка нужна лишь при следующем запуске.
Future<void> rememberCurrentDeviceName({
  required ClientSettings? settings,
  required Iterable<ClientSessionView> sessions,
  required String deviceId,
  required String name,
}) async {
  if (settings == null) return;
  final current = sessions.any(
    (session) => session.current && session.deviceKey == deviceId,
  );
  if (!current) return;
  try {
    await settings.write(ClientSettingsKeys.deviceName, name);
  } on Object {
    // Подсказка не критична для текущей сессии.
  }
}

/// Однократно переносит старые клиентские ключи из БД агента.
///
/// В daemon-режиме этот код выполняется только при embedded-старте, когда
/// БД ещё доступна. Существующие значения в `ClientSettings` не затираются.
Future<void> migrateClientSettings(
  ClientSettings client,
  SettingsRepository agent,
) async {
  for (final key in const [
    ClientSettingsKeys.language,
    ClientSettingsKeys.themeMode,
    ClientSettingsKeys.sidebarWidth,
    ClientSettingsKeys.agentProfiles,
    ClientSettingsKeys.localAgentProfileId,
  ]) {
    if (await client.read(key) != null) continue;
    final value = await agent.read(key);
    if (value != null) await client.write(key, value);
  }
}
