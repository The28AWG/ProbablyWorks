import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Сведения о клиенте, которые уходят в HTTP-заголовках удалённого API.
///
/// Версия и сборка нужны, чтобы по журналу доступа понять, какой клиент
/// сломался. Значения ограничены ASCII и длиной, чтобы не портить заголовки.
final class ClientInfo {
  const ClientInfo({
    required this.packageName,
    required this.version,
    required this.buildNumber,
    this.clientId,
    this.deviceName = '',
    this.capabilities = DeviceCapabilities.desktop,
  });

  factory ClientInfo.fromPackageInfo(
    PackageInfo info, {
    String? clientId,
    String deviceName = '',
  }) => ClientInfo(
    packageName: _safe(info.packageName, fallback: fallbackPackageName),
    version: _safe(info.version, fallback: fallbackVersion),
    buildNumber: _safe(info.buildNumber, fallback: fallbackBuildNumber),
    clientId: _safeId(clientId),
    deviceName: _safeName(deviceName),
    capabilities: platformCapabilities(),
  );

  /// Запасной вариант, если платформа не отдала PackageInfo.
  const ClientInfo.fallback({
    this.clientId,
    this.deviceName = '',
    this.capabilities = DeviceCapabilities.desktop,
  }) : packageName = fallbackPackageName,
       version = fallbackVersion,
       buildNumber = fallbackBuildNumber;

  /// Название приложения в заголовках и интерфейсе.
  ///
  /// Это постоянная часть продукта. `PackageInfo.appName` здесь не
  /// используется: на web и части desktop-платформ он содержит имя пакета
  /// (`probably_works`), а не человекочитаемое название.
  static const appName = 'ProbablyWorks';

  /// Значения, если платформа не отдала PackageInfo.
  static const fallbackPackageName = 'probably_works';
  static const fallbackVersion = '0.0.0';
  static const fallbackBuildNumber = '0';

  final String packageName;
  final String version;
  final String buildNumber;

  /// Стабильный id установки. null — хранилище недоступно или это старый
  /// клиент без сохранённого id; тогда сервер группирует по отпечатку.
  final String? clientId;

  /// Подсказка имени устройства для нового реестра устройств.
  ///
  /// Пользователь может переименовать устройство в списке экранов; это имя
  /// живёт на агенте и важнее заголовка. Заголовок нужен только для первого
  /// появления и для клиентов, которые ещё не умеют переименование.
  final String deviceName;

  /// Манифест возможностей, который уходит в рукопожатии.
  ///
  /// Это описание интерфейса, а не доверие: сервер использует его только для
  /// того, чтобы не присылать телефону diff и действия, которых тот не
  /// показывает.
  final DeviceCapabilities capabilities;

  /// Возможности текущей платформы.
  ///
  /// Телефон получает компактный манифест без diff и терминала: сервер не
  /// тратит его трафик на то, чего экран не покажет. Браузер и desktop
  /// сохраняют полный diff; терминал есть только там, где приложение умеет
  /// открыть локальный PTY.
  static DeviceCapabilities platformCapabilities() {
    if (kIsWeb) return DeviceCapabilities.web;
    return switch (defaultTargetPlatform) {
      TargetPlatform.android || TargetPlatform.iOS => DeviceCapabilities.mobile,
      _ => DeviceCapabilities.desktop,
    };
  }

  Map<String, String> get headers => {
    'x-client-app': appName,
    'x-client-package': packageName,
    'x-client-version': version,
    'x-client-build': buildNumber,
    'x-client-platform': kIsWeb
        ? 'web'
        : defaultTargetPlatform.name.toLowerCase(),
    'x-client-id': ?clientId,
    // HTTP-заголовок не несёт произвольный Unicode, а имя устройства может
    // быть на любом языке. Кодируем его как компонент URL: сервер раскодирует
    // и применит те же ограничения длины.
    if (deviceName.isNotEmpty) 'x-client-name': Uri.encodeComponent(deviceName),
  };

  static String _safe(String value, {required String fallback}) {
    final cleaned = value.replaceAll(RegExp(r'[^\x20-\x7E]'), '').trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length <= 120
        ? cleaned
        : String.fromCharCodes(cleaned.codeUnits.take(120));
  }

  /// Приводит id к тому же безопасному виду, что проверяет сервер.
  static String? _safeId(String? value) {
    if (value == null) return null;
    final cleaned = value.replaceAll(RegExp('[^A-Za-z0-9._-]'), '').trim();
    if (cleaned.isEmpty) return null;
    return cleaned.length <= 64
        ? cleaned
        : String.fromCharCodes(cleaned.codeUnits.take(64));
  }

  /// Имя устройства может быть на любом языке: убираем только управляющие
  /// символы и ограничиваем длину так же, как сервер.
  static String _safeName(String value) {
    final cleaned = value.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '').trim();
    return cleaned.characters.length <= 64
        ? cleaned
        : cleaned.characters.take(64).toString().trim();
  }
}
