import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Глобальные настройки push и тестовое уведомление.
///
/// Адресные настройки устройства живут в [DeviceRoutes].
final class PushRoutes {
  PushRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> pushSettings(HttpRequest request) async {
    final settings = await kernel.kRequirePushApi().pushSettings();
    kernel.kJson(request.response, HttpStatus.ok, {
      'enabled': settings.enabled,
      'relayUrl': settings.relayUrl,
      'hasToken': settings.hasToken,
      'revision': settings.revision,
    });
  }

  Future<void> savePushSettings(HttpRequest request) async {
    final body = await kernel.kBody(request);
    await kernel.kRequirePushApi().savePush(
      PushSettings(
        enabled: body['enabled'] == true,
        relayUrl: body['relayUrl'] is String ? body['relayUrl'] as String : '',
      ),
      token: body['token'] as String?,
      clearToken: body['clearToken'] == true,
      expectedRevision: kernel.kRevisionOf(body),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> testPush(HttpRequest request) async {
    await kernel.kRequirePushApi().testPush();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
