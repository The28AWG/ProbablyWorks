import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/companion_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/guest_support.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Общие настройки приложения, данные, шаги, лимиты и политика безопасности.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class SettingsRoutes {
  SettingsRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> settings(HttpRequest request) async {
    final snapshot = await kernel.kRequireSettingsApi().load();
    kernel.kJson(request.response, HttpStatus.ok, {
      'defaultModel': snapshot.defaultModel,
      'titleModel': snapshot.titleModel,
      'memoryModel': snapshot.memoryModel,
      'dictationModel': snapshot.dictationModel,
      'subagentModel': snapshot.subagentModel,
      'fallbackModel': snapshot.fallbackModel,
      'autoModelSelection': snapshot.autoModelSelection,
      'autoModelCheap': snapshot.autoModelCheap,
      'autoModelStrong': snapshot.autoModelStrong,
      'autoModelThreshold': snapshot.autoModelThreshold,
      'autoModelDecide': snapshot.autoModelDecide,
      'autoModelDecideMode': snapshot.autoModelDecideMode.name,
      'defaultReasoning': snapshot.defaultReasoning.name,
      'memoryReasoning': snapshot.memoryReasoning.name,
      'dictationReasoning': snapshot.dictationReasoning.name,
      'subagentReasoning': snapshot.subagentReasoning.name,
      'fallbackReasoning': snapshot.fallbackReasoning.name,
      'defaultPolicy': snapshot.defaultPolicy,
      'denylist': snapshot.denylist,
      'securityProfile': snapshot.securityProfile.encode(),
      'limits': snapshot.limits.toMap(),
      'pinnedModels': snapshot.pinnedModels,
      'steps': stepsJson(snapshot.stepsDisplay),
      'catalog': catalogJson(snapshot.catalog),
    });
  }

  Future<void> dataUsage(HttpRequest request) async {
    final usage = await kernel.kRequireDataApi().usage();
    kernel.kJson(request.response, HttpStatus.ok, usage.toJson());
  }

  Future<void> clearHistory(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final raw = body['olderThanDays'];
    final int? olderThanDays;
    if (raw == null) {
      olderThanDays = null;
    } else if (raw is num && raw.isFinite && raw >= 1 && raw % 1 == 0) {
      olderThanDays = raw.toInt();
    } else {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_request',
        'olderThanDays must be a positive number',
      );
    }
    final result = await kernel.kRequireDataApi().clearHistory(
      olderThanDays: olderThanDays,
    );
    // Очистка удаляет чаты каскадом, а не через DELETE /chats/{id}. Без
    // отдельного события открытые экраны этих чатов остались бы в других окнах.
    for (final chatId in result.deletedChatIds) {
      kernel.kEmitChatDeleted(chatId);
      for (final window in kernel.kCompanionUploads.cleanupChat(chatId)) {
        kernel.kEmitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'chat_deleted',
          },
        );
      }
      for (final grant in kernel.kGuestHandoffs.cleanupChat(chatId)) {
        kernel.kEmitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {
            'grantId': grant.id,
            'chatId': grant.chatId,
            'reason': 'chat_deleted',
          },
        );
      }
    }
    kernel.kJson(request.response, HttpStatus.ok, result.toJson());
  }

  Future<void> resetSettings(HttpRequest request) async {
    await kernel.kRequireDataApi().resetSettings();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveSetting(HttpRequest request, String key) async {
    final body = await kernel.kBody(request);
    final value = body['value'];
    if (value != null && value is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_value',
        'value must be a string or null',
      );
    }
    await kernel.kRequireSettingsApi().writeSetting(
      key,
      value as String?,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Записывает несколько ключей как одно действие.
  ///
  /// Нужно выбору модели: её id и режим рассуждения — одна настройка для
  /// пользователя, и отмена половины выглядела бы поломкой.
  Future<void> writeSettings(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final raw = body['values'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'values_required',
        'values must be an object',
      );
    }
    final values = <String, String?>{};
    for (final entry in raw.entries) {
      final value = entry.value;
      if (value != null && value is! String) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_value',
          'values must contain only strings or null',
        );
      }
      values['${entry.key}'] = value as String?;
    }
    if (values.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'values_required',
        'values must not be empty',
      );
    }
    await kernel.kRequireSettingsApi().writeSettings(
      values,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveSteps(HttpRequest request) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireSettingsApi().saveStepsDisplay(
      StepsDisplay(
        group: body['group'] != false,
        expandWhileActive: body['expandWhileActive'] != false,
        thoughts: ThoughtsVisibility.values.byName(
          '${body['thoughts'] ?? 'all'}',
        ),
        tools: ToolsVisibility.values.byName('${body['tools'] ?? 'all'}'),
      ),
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveLimits(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final raw = body['limits'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_limits',
        'limits must be an object',
      );
    }
    await kernel.kRequireSettingsApi().saveLimits(
      AppLimits.fromJson(jsonEncode(Map<String, dynamic>.from(raw))),
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveDenylist(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final raw = body['denylist'];
    if (raw is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_denylist',
        'denylist must be a list',
      );
    }
    await kernel.kRequireSettingsApi().saveDenylist([
      for (final item in raw)
        if (item is String) item,
    ], origin: kernel.kActionOrigin(request));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> saveSecurityProfile(HttpRequest request) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireSettingsApi().saveSecurityProfile(
      SecurityProfile.decode('${body['profile'] ?? '{}'}'),
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> savePinned(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final pinned = body['pinnedModels'];
    if (pinned is! List) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_pinned',
        'pinnedModels must be a list',
      );
    }
    await kernel.kRequireSettingsApi().savePinnedModels([
      for (final id in pinned)
        if (id is String) id,
    ], origin: kernel.kActionOrigin(request));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
