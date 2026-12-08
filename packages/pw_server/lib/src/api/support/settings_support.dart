import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/core/domain/mcp_server.dart';
import 'package:pw_server/src/api/api_kernel.dart';

/// Доступ к необязательным сервисам настроек, моделей и плагинов.
extension SettingsApiKernel on ApiKernel {
  McpApi kRequireMcpApi() {
    final api = mcpApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'MCP API is not available',
      );
    }
    return api;
  }

  Future<McpServerConfig> kMcpServer(McpApi api, String id) async {
    final snapshot = await api.mcpSnapshot();
    for (final server in snapshot.servers) {
      if (server.id == id) return server;
    }
    throw AgentApiException(
      HttpStatus.notFound,
      'mcp_server_not_found',
      'MCP server $id not found',
    );
  }

  PluginApi kRequirePluginApi() {
    final api = pluginApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'plugin API is not available',
      );
    }
    return api;
  }

  SecurityAuditApi kRequireSecurityAuditApi() {
    final api = securityAuditApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'security audit API is not available',
      );
    }
    return api;
  }

  PushApi kRequirePushApi() {
    final api = pushApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'push API is not available',
      );
    }
    return api;
  }

  HostsApi kRequireHostsApi() {
    final hosts = kHostsApi;
    if (hosts == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'hosts API is not available',
      );
    }
    return hosts;
  }

  ProjectsApi kRequireProjectsApi() {
    final projects = kProjectsApi;
    if (projects == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'projects API is not available',
      );
    }
    return projects;
  }

  AgentSettingsApi kRequireSettingsApi() {
    final settings = settingsApi;
    if (settings == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'settings API is not available',
      );
    }
    return settings;
  }

  DataApi kRequireDataApi() {
    final data = dataApi;
    if (data == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'data API is not available',
      );
    }
    return data;
  }
}
