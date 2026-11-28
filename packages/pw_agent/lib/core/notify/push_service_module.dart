import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/device_push_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/notify/push_service.dart';
import 'package:pw_agent/core/security/secret_store.dart';

/// Регистрирует [PushService] как singleton.
///
/// Сервису нужен счётчик непрочитанного из [ChatRepository]: payload push
/// должен нести то же число, что и открытые окна. Конструктор сам создаёт
/// HTTP-клиент, поэтому зависимость собирается здесь, а не аннотацией класса.
@module
abstract class PushServiceModule {
  @lazySingleton
  PushService pushService(
    SettingsRepository settings,
    SecretStore secrets,
    ChatRepository chats,
    DomainChangeBus changes,
  ) => PushService(settings, secrets, chats, changes: changes);
}

/// Публикует адресный push-API отдельным типом.
///
/// [LocalPushApi] регистрируется как [PushApi] ради существующего интерфейса
/// настроек; серверу и экрану устройств нужен [DevicePushApi]. Возвращаем тот
/// же singleton, а не второй экземпляр: иначе настройки relay и устройств
/// жили бы в разных объектах.
@module
abstract class DevicePushModule {
  /// Интерфейс хранилища для [LocalPushApi].
  ///
  /// Репозиторий регистрируется конкретным типом: он нужен демону и
  /// серверному маршрутизатору. Адаптер push зависит от интерфейса, поэтому
  /// публикуем тот же singleton ещё и как [DevicePushStore].
  @lazySingleton
  DevicePushStore devicePushStore(DevicePushRepository repository) =>
      repository;

  @lazySingleton
  DevicePushApi devicePushApi(PushApi push) => push as DevicePushApi;
}
