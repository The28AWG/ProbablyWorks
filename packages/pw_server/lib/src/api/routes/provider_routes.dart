import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// AI-провайдеры: статусы, настройки, проверка и ключи.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class ProviderRoutes {
  ProviderRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> providerStatuses(HttpRequest request) async {
    final statuses = await kernel.kRequireSettingsApi().providerStatuses();
    kernel.kJson(request.response, HttpStatus.ok, {
      'providers': [for (final status in statuses) providerStatusJson(status)],
    });
  }

  Future<void> providerStatus(HttpRequest request, String providerId) async {
    final statuses = await kernel.kRequireSettingsApi().providerStatuses();
    for (final status in statuses) {
      if (status.id == providerId) {
        return kernel.kJson(
          request.response,
          HttpStatus.ok,
          providerStatusJson(status),
        );
      }
    }
    throw AgentApiException(
      HttpStatus.notFound,
      'provider_not_found',
      'AI provider $providerId is not registered',
    );
  }

  Future<void> saveProvider(HttpRequest request, String providerId) async {
    await _ensureProvider(providerId);
    final body = await kernel.kBody(request);
    if (!body.containsKey('enabled') && !body.containsKey('baseUrl')) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_provider_settings',
        'enabled or baseUrl is required',
      );
    }
    final api = kernel.kRequireSettingsApi();
    if (body.containsKey('enabled')) {
      await api.setProviderEnabled(providerId, body['enabled'] == true);
    }
    if (body.containsKey('baseUrl')) {
      final value = body['baseUrl'];
      await api.saveProviderBaseUrl(providerId, value is String ? value : null);
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveProviderApiKey(
    HttpRequest request,
    String providerId,
  ) async {
    await _ensureProvider(providerId);
    final body = await kernel.kBody(request);
    try {
      final status = await kernel.kRequireSettingsApi().saveProviderApiKey(
        providerId,
        kernel.kString(body, 'key'),
      );
      kernel.kJson(request.response, HttpStatus.ok, providerStatusJson(status));
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(HttpStatus.badRequest, 'api_key_rejected', '$error'),
        stackTrace,
      );
    }
  }

  Future<void> checkProvider(HttpRequest request, String providerId) async {
    await _ensureProvider(providerId);
    final status = await kernel.kRequireSettingsApi().checkProvider(providerId);
    kernel.kJson(request.response, HttpStatus.ok, providerStatusJson(status));
  }

  /// Проверяет, что провайдер зарегистрирован. Иначе 404, а не 500
  /// из недр локального адаптера.
  Future<void> _ensureProvider(String providerId) async {
    final statuses = await kernel.kRequireSettingsApi().providerStatuses();
    if (statuses.any((status) => status.id == providerId)) return;
    throw AgentApiException(
      HttpStatus.notFound,
      'provider_not_found',
      'AI provider $providerId is not registered',
    );
  }
}
