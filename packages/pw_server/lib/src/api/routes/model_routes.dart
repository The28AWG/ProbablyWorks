import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Модели: каталог, локальный рантайм и файлы моделей.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class ModelRoutes {
  ModelRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> models(HttpRequest request) async {
    final state = (await kernel.kRequireSettingsApi().load()).catalog;
    kernel.kJson(request.response, HttpStatus.ok, catalogJson(state));
  }

  Future<void> modelRuntime(HttpRequest request) {
    final runtime = kernel.kRequireSettingsApi().modelRuntime;
    kernel.kJson(request.response, HttpStatus.ok, runtime.runtime.toJson());
    return Future<void>.value();
  }

  Future<void> modelRuntimeAction(HttpRequest request, String action) async {
    final body = await kernel.kBody(request);
    final model = kernel.kString(body, 'model');
    final runtime = kernel.kRequireSettingsApi().modelRuntime;
    try {
      if (action == 'load') {
        await runtime.loadModel(model);
      } else {
        await runtime.unloadModel(model);
      }
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.badRequest,
          'model_runtime_failed',
          '$error',
        ),
        stackTrace,
      );
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> modelFiles(HttpRequest request) {
    final models = kernel.kRequireSettingsApi().localModels;
    kernel.kJson(request.response, HttpStatus.ok, models.state.toJson());
    return Future<void>.value();
  }

  Future<void> refreshModels(HttpRequest request) async {
    await kernel.kRequireSettingsApi().refreshModels();
    kernel.kJson(request.response, HttpStatus.accepted, {});
  }

  Future<void> installModelFile(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final source = kernel.kString(body, 'source');
    try {
      final id = await kernel.kRequireSettingsApi().localModels.startInstall(
        source,
        name: kernel.kOptionalString(body, 'name'),
        sha256: kernel.kOptionalString(body, 'sha256'),
      );
      kernel.kJson(request.response, HttpStatus.ok, {'id': id});
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
  }

  Future<void> importModelFile(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final path = kernel.kString(body, 'path');
    try {
      final id = await kernel.kRequireSettingsApi().localModels.importPath(
        path,
        name: kernel.kOptionalString(body, 'name'),
      );
      kernel.kJson(request.response, HttpStatus.ok, {'id': id});
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
  }

  Future<void> cancelModelFile(HttpRequest request) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireSettingsApi().localModels.cancelInstall(
      kernel.kString(body, 'id'),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> clearModelFiles(HttpRequest request) async {
    try {
      await kernel.kRequireSettingsApi().localModels.clearCache();
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveModelAutoUnload(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final minutes = body['minutes'];
    if (minutes is! int || minutes < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_minutes',
        'minutes must be a non-negative integer',
      );
    }
    await kernel.kRequireSettingsApi().localModels.saveAutoUnload(minutes);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> updateModelFile(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final settings = LocalModelSettings.fromJson(body['settings']);
    try {
      await kernel.kRequireSettingsApi().localModels.updateSettings(
        id,
        settings,
      );
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> deleteModelFile(HttpRequest request, String id) async {
    try {
      await kernel.kRequireSettingsApi().localModels.delete(id);
    } on Object catch (error, stackTrace) {
      Error.throwWithStackTrace(_localModelsFailure(error), stackTrace);
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> rememberModels(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final ids = body['ids'];
    if (ids is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_ids',
        'ids must be a list',
      );
    }
    await kernel.kRequireSettingsApi().rememberModels([
      for (final id in ids)
        if (id is String) id,
    ]);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Ошибка среды выполнения локальных моделей -> 400 с текстом причины.
  static AgentApiException _localModelsFailure(Object error) =>
      AgentApiException(
        HttpStatus.badRequest,
        'local_models_failed',
        error is AppFailure ? error.message : '$error',
      );
}
