import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// MCP: серверы, импорт и экспорт конфигурации, готовность рантайма.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class McpRoutes {
  McpRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> mcp(HttpRequest request) async {
    final snapshot = await kernel.kRequireMcpApi().mcpSnapshot();
    kernel.kJson(request.response, HttpStatus.ok, {
      'servers': [
        for (final server in snapshot.servers) mcpServerToJson(server),
      ],
      'states': {
        for (final entry in snapshot.states.entries)
          entry.key: mcpStateToJson(entry.value),
      },
      'configError': snapshot.configError,
    });
  }

  Future<void> mcpReady(HttpRequest request) async {
    await kernel.kRequireMcpApi().ensureReady();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> mcpImport(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final text = body['text'];
    final api = kernel.kRequireMcpApi();
    final result = text is String
        ? await api.importConfigText(
            text,
            sourcePath: body['sourcePath'] as String?,
          )
        : await api.importConfig();
    kernel.kJson(request.response, HttpStatus.ok, mcpImportToJson(result));
  }

  Future<void> mcpExport(HttpRequest request) async {
    final text = await kernel.kRequireMcpApi().exportConfig();
    kernel.kJson(request.response, HttpStatus.ok, {'text': text});
  }

  Future<void> saveMcpServer(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireMcpApi().save(
      mcpServerFromJson(id, body),
      expectedRevision: kernel.kExpectedRevisionOf(body),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> deleteMcpServer(HttpRequest request, String id) async {
    final api = kernel.kRequireMcpApi();
    await api.delete(await kernel.kMcpServer(api, id));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> restartMcpServer(HttpRequest request, String id) async {
    final api = kernel.kRequireMcpApi();
    await api.restart(await kernel.kMcpServer(api, id));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> refreshMcpTools(HttpRequest request, String id) async {
    final api = kernel.kRequireMcpApi();
    await api.refreshTools(await kernel.kMcpServer(api, id));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
