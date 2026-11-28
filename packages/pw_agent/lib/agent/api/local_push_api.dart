import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/core/notify/push_service.dart';

/// Настройки push-уведомлений внутри процесса агента.
///
/// Один объект обслуживает общий relay и адресные настройки устройств: оба
/// слоя нужны интерфейсу настроек и оба живут в одном процессе агента.
@LazySingleton(as: PushApi)
final class LocalPushApi implements PushApi, DevicePushApi {
  LocalPushApi(this._service, this._devices);

  final PushService _service;
  final DevicePushStore _devices;

  @override
  Future<PushSettings> pushSettings() => _service.load();

  @override
  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) => _service.save(
    settings,
    token: token,
    clearToken: clearToken,
    expectedRevision: expectedRevision,
  );

  @override
  Future<void> testPush() => _service.test();

  @override
  bool get supportsDevicePush => true;

  @override
  Future<DevicePushRegistration?> devicePush(String deviceId) =>
      _devices.get(deviceId);

  @override
  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    await _devices.registerToken(
      deviceId: deviceId,
      token: token,
      platform: platform,
      utcOffsetMinutes: utcOffsetMinutes,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    await _devices.savePreferences(
      deviceId: deviceId,
      policy: policy,
      quietHours: quietHours,
      expectedRevision: expectedRevision,
      at: DateTime.now().toUtc(),
    );
  }

  @override
  Future<void> revokeDevicePushToken(String deviceId) async {
    await _devices.revokeToken(deviceId: deviceId, at: DateTime.now().toUtc());
  }

  @override
  Future<void> testDevicePush(String deviceId) async {
    final token = await _devices.tokenFor(deviceId);
    if (token == null || token.isEmpty) {
      throw const AgentApiException(
        409,
        'device_push_not_configured',
        'device push token is not registered',
      );
    }
    await _service.test(deviceTokens: [token]);
  }
}
