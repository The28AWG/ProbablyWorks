import 'package:get_it/get_it.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Глобальный контейнер. На web сюда регистрирует только удалённые сервисы
/// `web_bootstrap`, без БД и локального агента.
final GetIt getIt = GetIt.instance;

/// Возможности текущего устройства для скрытия недоступных поверхностей.
///
/// В приложении [ClientInfo] регистрируется при старте. В узких тестах экран
/// может собраться без него: тогда возвращается полный набор, как у старого
/// клиента, чтобы тест не зависел от платформенных возможностей.
DeviceCapabilities get currentDeviceCapabilities =>
    getIt.isRegistered<ClientInfo>()
    ? getIt<ClientInfo>().capabilities
    : DeviceCapabilities.legacy;
