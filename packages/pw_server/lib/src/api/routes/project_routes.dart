import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Проекты и профили политики.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class ProjectRoutes {
  ProjectRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> routeProjects(HttpRequest request, List<String> rest) async {
    final api = kernel.kRequireProjectsApi();
    if (rest.isEmpty && request.method == 'GET') {
      final projects = await api.watchProjects().first;
      return kernel.kJson(request.response, HttpStatus.ok, {
        'projects': [for (final project in projects) projectJson(project)],
      });
    }
    if (rest.length == 1 && rest.first == 'counts' && request.method == 'GET') {
      final counts = await api.watchChatCounts().first;
      return kernel.kJson(request.response, HttpStatus.ok, {'counts': counts});
    }
    // Поиск существующего проекта для нового чата: без создания и без обхода
    // файлов. Сканирование начинается только после /projects/{id}/mentions.
    if (rest.length == 1 && rest.first == 'lookup' && request.method == 'GET') {
      final hostId = request.uri.queryParameters['hostId'] ?? '';
      final workspace = request.uri.queryParameters['workspace'] ?? '';
      final project = await api.find(hostId: hostId, workspace: workspace);
      return kernel.kJson(request.response, HttpStatus.ok, {
        'project': project == null ? null : projectJson(project),
      });
    }
    if (rest.length == 2 && rest[1] == 'mentions' && request.method == 'GET') {
      final query = request.uri.queryParameters['q'] ?? '';
      final entries = await api.searchMentions(rest.first, query);
      return kernel.kJson(request.response, HttpStatus.ok, {
        'entries': [for (final entry in entries) entry.toJson()],
      });
    }
    if (rest.length == 1) {
      final id = rest.first;
      if (request.method == 'PUT' || request.method == 'PATCH') {
        final body = await kernel.kBody(request);
        await api.saveProject(
          projectFromJson(id, body),
          expectedRevision: kernel.kExpectedRevisionOf(body),
        );
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await api.deleteProject(id);
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 2) {
      final id = rest.first;
      if (rest[1] == 'chats' && request.method == 'GET') {
        final chats = await api.watchProjectChats(id).first;
        return kernel.kJson(request.response, HttpStatus.ok, {
          'chats': [
            for (final chat in chats)
              chatJson(
                chat,
                running: kernel.kBackend.runningChatIds.contains(chat.id),
                waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
              ),
          ],
        });
      }
      if (rest[1] == 'memory' && request.method == 'GET') {
        final memory = await api.watchMemory(id).first;
        return kernel.kJson(request.response, HttpStatus.ok, {
          'memory': memory == null ? null : memoryJson(memory),
        });
      }
      if (rest[1] == 'skills' && request.method == 'GET') {
        final skills = await api.watchSkills(id).first;
        return kernel.kJson(request.response, HttpStatus.ok, {
          'skills': [for (final skill in skills) skillJson(skill)],
        });
      }
      if (rest[1] == 'memory' && request.method == 'POST') {
        final body = await kernel.kBody(request);
        final instruction = '${body['instruction'] ?? ''}'.trim();
        if (instruction.isEmpty) {
          throw const AgentApiException(
            HttpStatus.badRequest,
            'invalid_memory_instruction',
            'memory instruction is empty',
          );
        }
        await api.reviseMemory(id, instruction);
        final memory = await api.watchMemory(id).first;
        return kernel.kJson(request.response, HttpStatus.ok, {
          'memory': memory == null ? null : memoryJson(memory),
        });
      }
      if (rest[1] == 'trust' && request.method == 'POST') {
        await api.trustWorkspace(id);
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 3 && rest[1] == 'skills' && request.method == 'PUT') {
      final body = await kernel.kBody(request);
      await api.setSkillTrusted(
        rest.first,
        rest[2],
        trusted: body['trusted'] != false,
      );
      return kernel.kJson(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown project endpoint',
    );
  }

  Future<void> policyProfiles(HttpRequest request) async {
    final profiles = await kernel
        .kRequireProjectsApi()
        .watchPolicyProfiles()
        .first;
    kernel.kJson(request.response, HttpStatus.ok, {
      'profiles': [for (final profile in profiles) policyJson(profile)],
    });
  }

  Future<void> savePolicyProfile(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireProjectsApi().savePolicyProfile(
      policyFromJson(id, body),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
