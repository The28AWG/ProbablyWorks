import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Плагины: снимок, включение, настройки, секреты и зависимости.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class PluginRoutes {
  PluginRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> pluginMissing(HttpRequest request, String id) async {
    final ids = await kernel.kRequirePluginApi().missingDependencies(id);
    kernel.kJson(request.response, HttpStatus.ok, {
      'ids': ids.toList()..sort(),
    });
  }

  Future<void> pluginDependents(HttpRequest request, String id) async {
    final ids = await kernel.kRequirePluginApi().dependents(id);
    kernel.kJson(request.response, HttpStatus.ok, {
      'ids': ids.toList()..sort(),
    });
  }

  Future<void> pluginSecretExists(
    HttpRequest request,
    String id,
    String name,
  ) async {
    final exists = await kernel
        .kRequirePluginApi()
        .settingsFor(id)
        .hasSecret(name);
    kernel.kJson(request.response, HttpStatus.ok, {'exists': exists});
  }

  Future<void> plugins(HttpRequest request) async {
    final snapshot = await kernel.kRequirePluginApi().pluginSnapshot();
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      pluginSnapshotToJson(snapshot),
    );
  }

  Future<void> setPluginsEnabled(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final rawIds = body['ids'];
    final enabled = body['enabled'];
    if (rawIds is! List || enabled is! bool) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_plugins',
        'ids must be a list and enabled must be a boolean',
      );
    }
    await kernel.kRequirePluginApi().setEnabled(
      {
        for (final id in rawIds)
          if (id is String) id,
      },
      enabled: enabled,
      expectedRevision: kernel.kRevisionOf(body),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> pluginSettings(HttpRequest request, String id) async {
    final value = await kernel.kRequirePluginApi().settingsFor(id).read();
    kernel.kJson(request.response, HttpStatus.ok, value);
  }

  Future<void> savePluginSettings(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final raw = body['value'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_settings',
        'value must be an object',
      );
    }
    await kernel
        .kRequirePluginApi()
        .settingsFor(id)
        .save(Map<String, Object?>.from(raw));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> savePluginSecret(
    HttpRequest request,
    String id,
    String name,
  ) async {
    final body = await kernel.kBody(request);
    final value = body['value'];
    if (value != null && value is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_secret',
        'value must be a string or null',
      );
    }
    await kernel
        .kRequirePluginApi()
        .settingsFor(id)
        .writeSecret(name, value as String?);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> refreshPlugins(HttpRequest request) async {
    await kernel.kRequirePluginApi().refresh();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
