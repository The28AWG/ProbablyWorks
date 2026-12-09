import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/routes/agent_routes.dart';
import 'package:pw_server/src/api/routes/attention_routes.dart';
import 'package:pw_server/src/api/routes/chat_routes.dart';
import 'package:pw_server/src/api/routes/client_routes.dart';
import 'package:pw_server/src/api/routes/companion_routes.dart';
import 'package:pw_server/src/api/routes/device_routes.dart';
import 'package:pw_server/src/api/routes/guest_handoff_routes.dart';
import 'package:pw_server/src/api/routes/handoff_routes.dart';
import 'package:pw_server/src/api/routes/host_routes.dart';
import 'package:pw_server/src/api/routes/mcp_routes.dart';
import 'package:pw_server/src/api/routes/model_routes.dart';
import 'package:pw_server/src/api/routes/plugin_routes.dart';
import 'package:pw_server/src/api/routes/project_routes.dart';
import 'package:pw_server/src/api/routes/provider_routes.dart';
import 'package:pw_server/src/api/routes/push_routes.dart';
import 'package:pw_server/src/api/routes/security_routes.dart';
import 'package:pw_server/src/api/routes/settings_routes.dart';
import 'package:pw_server/src/api/routes/speech_routes.dart';
import 'package:pw_server/src/api/support/companion_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/guest_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';
import 'package:pw_server/src/api/support/lifecycle_support.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Маршрутизация HTTP API по доменным модулям.
///
/// Транспорт, авторизация и лимиты остаются в [ApiServer]; здесь только
/// выбирается домен и вызывается его маршрут. Доменные модули не знают друг
/// о друге, поэтому композиция живёт в одном месте.
final class ApiRouter {
  ApiRouter(this.kernel) {
    speechRoutes = SpeechRoutes(kernel);
    clientRoutes = ClientRoutes(kernel);
    deviceRoutes = DeviceRoutes(kernel);
    handoffRoutes = HandoffRoutes(kernel);
    companionRoutes = CompanionRoutes(kernel);
    guestRoutes = GuestHandoffRoutes(kernel);
    chatRoutes = ChatRoutes(kernel);
    projectRoutes = ProjectRoutes(kernel);
    attentionRoutes = AttentionRoutes(kernel);
    agentRoutes = AgentRoutes(kernel);
    settingsRoutes = SettingsRoutes(kernel);
    mcpRoutes = McpRoutes(kernel);
    pluginRoutes = PluginRoutes(kernel);
    providerRoutes = ProviderRoutes(kernel);
    modelRoutes = ModelRoutes(kernel);
    hostRoutes = HostRoutes(kernel);
    pushRoutes = PushRoutes(kernel);
    securityRoutes = SecurityRoutes(kernel);
    kernel.bindRuntime();
  }

  final ApiKernel kernel;

  late final SpeechRoutes speechRoutes;
  late final ClientRoutes clientRoutes;
  late final DeviceRoutes deviceRoutes;
  late final HandoffRoutes handoffRoutes;
  late final CompanionRoutes companionRoutes;
  late final GuestHandoffRoutes guestRoutes;
  late final ChatRoutes chatRoutes;
  late final ProjectRoutes projectRoutes;
  late final AttentionRoutes attentionRoutes;
  late final AgentRoutes agentRoutes;
  late final SettingsRoutes settingsRoutes;
  late final McpRoutes mcpRoutes;
  late final PluginRoutes pluginRoutes;
  late final ProviderRoutes providerRoutes;
  late final ModelRoutes modelRoutes;
  late final HostRoutes hostRoutes;
  late final PushRoutes pushRoutes;
  late final SecurityRoutes securityRoutes;

  Future<void> route(HttpRequest request) async {
    final path = request.uri.pathSegments;
    if (path.length < 3 || path.first != 'api' || path[1] != 'v1') {
      throw const AgentApiException(
        HttpStatus.notFound,
        'not_found',
        'unknown endpoint',
      );
    }
    final rest = path.sublist(3);
    switch (path[2]) {
      case 'speech':
        return speechRoutes.routeSpeech(request, rest);
      case 'mcp':
        if (rest.isEmpty && request.method == 'GET') {
          return mcpRoutes.mcp(request);
        }
        if (rest.firstOrNull == 'import' &&
            rest.length == 1 &&
            request.method == 'POST') {
          return mcpRoutes.mcpImport(request);
        }
        if (rest.firstOrNull == 'export' &&
            rest.length == 1 &&
            request.method == 'GET') {
          return mcpRoutes.mcpExport(request);
        }
        if (rest.firstOrNull == 'ready' &&
            rest.length == 1 &&
            request.method == 'POST') {
          return mcpRoutes.mcpReady(request);
        }
        if (rest.length >= 2 && rest.first == 'servers') {
          final id = rest[1];
          if (rest.length == 2) {
            if (request.method == 'PUT') {
              return mcpRoutes.saveMcpServer(request, id);
            }
            if (request.method == 'DELETE') {
              return mcpRoutes.deleteMcpServer(request, id);
            }
          }
          if (rest.length == 3 &&
              rest[2] == 'restart' &&
              request.method == 'POST') {
            return mcpRoutes.restartMcpServer(request, id);
          }
          if (rest.length == 4 &&
              rest[2] == 'tools' &&
              rest[3] == 'refresh' &&
              request.method == 'POST') {
            return mcpRoutes.refreshMcpTools(request, id);
          }
        }
      case 'plugins':
        if (rest.isEmpty && request.method == 'GET') {
          return pluginRoutes.plugins(request);
        }
        if (rest.length == 1 &&
            rest.first == 'enabled' &&
            request.method == 'PUT') {
          return pluginRoutes.setPluginsEnabled(request);
        }
        if (rest.length == 1 &&
            rest.first == 'refresh' &&
            request.method == 'POST') {
          return pluginRoutes.refreshPlugins(request);
        }
        if (rest.length == 2) {
          final id = rest.first;
          if (rest[1] == 'settings') {
            if (request.method == 'GET') {
              return pluginRoutes.pluginSettings(request, id);
            }
            if (request.method == 'PUT') {
              return pluginRoutes.savePluginSettings(request, id);
            }
          }
          if (rest[1] == 'missing-dependencies' && request.method == 'GET') {
            return pluginRoutes.pluginMissing(request, id);
          }
          if (rest[1] == 'dependents' && request.method == 'GET') {
            return pluginRoutes.pluginDependents(request, id);
          }
        }
        if (rest.length == 3 && rest[1] == 'secrets') {
          final id = rest.first;
          final name = rest[2];
          if (request.method == 'GET') {
            return pluginRoutes.pluginSecretExists(request, id, name);
          }
          if (request.method == 'PUT') {
            return pluginRoutes.savePluginSecret(request, id, name);
          }
        }
      case 'security':
        if (rest.length == 1 &&
            rest.first == 'audit' &&
            request.method == 'GET') {
          return securityRoutes.securityAudit(request);
        }
      case 'push':
        if (rest.isEmpty && request.method == 'GET') {
          return pushRoutes.pushSettings(request);
        }
        if (rest.isEmpty && request.method == 'PUT') {
          return pushRoutes.savePushSettings(request);
        }
        if (rest.length == 1 &&
            rest.first == 'test' &&
            request.method == 'POST') {
          return pushRoutes.testPush(request);
        }
      case 'hosts':
        if (rest.isEmpty && request.method == 'GET') {
          return hostRoutes.hosts(request);
        }
        if (rest.length == 1) {
          if (request.method == 'PUT') {
            return hostRoutes.saveHost(request, rest.first);
          }
          if (request.method == 'DELETE') {
            await kernel.kRequireHostsApi().deleteHost(rest.first);
            return kernel.kJson(request.response, HttpStatus.noContent, {});
          }
        }
        if (rest.length == 2 && rest[1] == 'test' && request.method == 'POST') {
          return hostRoutes.testHost(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'files' && request.method == 'GET') {
          return hostRoutes.browseDirectory(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'trust' && request.method == 'PUT') {
          return hostRoutes.trustHost(request, rest.first);
        }
      case 'projects':
        return projectRoutes.routeProjects(request, rest);
      case 'policy-profiles':
        if (rest.isEmpty && request.method == 'GET') {
          return projectRoutes.policyProfiles(request);
        }
        if (rest.length == 1) {
          if (request.method == 'PUT') {
            return projectRoutes.savePolicyProfile(request, rest.first);
          }
          if (request.method == 'DELETE') {
            await kernel.kRequireProjectsApi().deletePolicyProfile(rest.first);
            return kernel.kJson(request.response, HttpStatus.noContent, {});
          }
        }
      case 'data':
        if (rest.length == 1 &&
            rest.first == 'usage' &&
            request.method == 'GET') {
          return settingsRoutes.dataUsage(request);
        }
        if (rest.length == 2 &&
            rest.first == 'history' &&
            rest[1] == 'clear' &&
            request.method == 'POST') {
          return settingsRoutes.clearHistory(request);
        }
        if (rest.length == 2 &&
            rest.first == 'settings' &&
            rest[1] == 'reset' &&
            request.method == 'POST') {
          return settingsRoutes.resetSettings(request);
        }
      case 'actions':
        return agentRoutes.routeActions(request, rest);
      case 'settings':
        if (rest.isEmpty && request.method == 'GET') {
          return settingsRoutes.settings(request);
        }
        if (rest.isEmpty && request.method == 'PUT') {
          return settingsRoutes.writeSettings(request);
        }
        if (rest.length == 1 &&
            rest.first == 'pinned' &&
            request.method == 'PUT') {
          return settingsRoutes.savePinned(request);
        }
        if (rest.length == 1 &&
            rest.first == 'steps' &&
            request.method == 'PUT') {
          return settingsRoutes.saveSteps(request);
        }
        if (rest.length == 1 &&
            rest.first == 'limits' &&
            request.method == 'PUT') {
          return settingsRoutes.saveLimits(request);
        }
        if (rest.length == 1 &&
            rest.first == 'denylist' &&
            request.method == 'PUT') {
          return settingsRoutes.saveDenylist(request);
        }
        if (rest.length == 1 &&
            rest.first == 'security-profile' &&
            request.method == 'PUT') {
          return settingsRoutes.saveSecurityProfile(request);
        }
        if (rest.length == 1 && request.method == 'PUT') {
          return settingsRoutes.saveSetting(request, rest.first);
        }
      case 'providers':
        if (rest.isEmpty && request.method == 'GET') {
          return providerRoutes.providerStatuses(request);
        }
        if (rest.length == 1 && request.method == 'GET') {
          return providerRoutes.providerStatus(request, rest.first);
        }
        if (rest.length == 1 && request.method == 'PUT') {
          return providerRoutes.saveProvider(request, rest.first);
        }
        if (rest.length == 2 &&
            rest[1] == 'check' &&
            request.method == 'POST') {
          return providerRoutes.checkProvider(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'key' && request.method == 'POST') {
          return providerRoutes.saveProviderApiKey(request, rest.first);
        }
        if (rest.length == 2 &&
            rest[1] == 'key' &&
            request.method == 'DELETE') {
          await kernel.kRequireSettingsApi().deleteProviderApiKey(rest.first);
          return kernel.kJson(request.response, HttpStatus.noContent, {});
        }
      case 'models':
        if (rest.isEmpty && request.method == 'GET') {
          return modelRoutes.models(request);
        }
        if (rest.length == 1 &&
            rest.first == 'runtime' &&
            request.method == 'GET') {
          return modelRoutes.modelRuntime(request);
        }
        if (rest.length == 2 &&
            rest.first == 'runtime' &&
            (rest[1] == 'load' || rest[1] == 'unload') &&
            request.method == 'POST') {
          return modelRoutes.modelRuntimeAction(request, rest[1]);
        }
        if (rest.length == 1 &&
            rest.first == 'remember' &&
            request.method == 'POST') {
          return modelRoutes.rememberModels(request);
        }
        if (rest.length == 1 &&
            rest.first == 'refresh' &&
            request.method == 'POST') {
          return modelRoutes.refreshModels(request);
        }
        if (rest.length == 1 &&
            rest.first == 'files' &&
            request.method == 'GET') {
          return modelRoutes.modelFiles(request);
        }
        if (rest.length == 2 && rest.first == 'files') {
          if (rest[1] == 'install' && request.method == 'POST') {
            return modelRoutes.installModelFile(request);
          }
          if (rest[1] == 'import' && request.method == 'POST') {
            return modelRoutes.importModelFile(request);
          }
          if (rest[1] == 'cancel' && request.method == 'POST') {
            return modelRoutes.cancelModelFile(request);
          }
          if (rest[1] == 'clear' && request.method == 'POST') {
            return modelRoutes.clearModelFiles(request);
          }
          if (rest[1] == 'auto-unload' && request.method == 'PUT') {
            return modelRoutes.saveModelAutoUnload(request);
          }
          if (request.method == 'PATCH') {
            return modelRoutes.updateModelFile(request, rest[1]);
          }
          if (request.method == 'DELETE') {
            return modelRoutes.deleteModelFile(request, rest[1]);
          }
        }
      case 'client':
        return _routeClient(request, rest);
      case 'companion':
        return companionRoutes.routeCompanion(request, rest);
      case 'handoff':
        return guestRoutes.routeGuestHandoff(request, rest);
      case 'search':
        if (rest.isEmpty && request.method == 'GET') {
          return chatRoutes.search(request);
        }
      case 'chats':
        return _routeChats(request, rest);
      case 'attention':
        return attentionRoutes.routeAttention(request, rest);
      case 'agent':
        return agentRoutes.routeAgent(request, rest);
      case 'approvals':
        if (rest.length == 2 &&
            rest[1] == 'decision' &&
            request.method == 'PUT') {
          return chatRoutes.approval(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'draft' && request.method == 'PUT') {
          return chatRoutes.cardDraft(
            request,
            rest.first,
            SseInteractionCard.approval,
          );
        }
      case 'questions':
        if (rest.length == 2 &&
            rest[1] == 'answer' &&
            request.method == 'PUT') {
          return chatRoutes.answer(request, rest.first);
        }
        if (rest.length == 2 && rest[1] == 'draft' && request.method == 'PUT') {
          return chatRoutes.cardDraft(
            request,
            rest.first,
            SseInteractionCard.question,
          );
        }
      case 'edit-file-changes':
        if (rest.length == 2 &&
            rest[1] == 'decision' &&
            request.method == 'PUT') {
          return chatRoutes.editFileChanges(request, rest.first);
        }
      case 'events':
        if (rest.isEmpty && request.method == 'GET') {
          return chatRoutes.events(request);
        }
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown endpoint',
    );
  }

  Future<void> _routeClient(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 && rest.first == 'probe' && request.method == 'GET') {
      return clientRoutes.probe(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handshake' &&
        request.method == 'POST') {
      return clientRoutes.handshake(request);
    }
    if (rest.length == 1 &&
        rest.first == 'session' &&
        request.method == 'PUT') {
      return clientRoutes.heartbeat(request);
    }
    if (rest.length == 1 &&
        rest.first == 'session' &&
        request.method == 'DELETE') {
      return clientRoutes.deleteSession(request);
    }
    if (rest.length == 2 &&
        rest.first == 'sessions' &&
        request.method == 'DELETE') {
      return clientRoutes.deleteOtherSession(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'sessions' &&
        request.method == 'GET') {
      return clientRoutes.clientSessionList(request);
    }
    if (rest.length == 1 &&
        rest.first == 'capabilities' &&
        request.method == 'PUT') {
      return clientRoutes.updateCapabilities(request);
    }
    if (rest.length == 1 &&
        rest.first == 'devices' &&
        request.method == 'GET') {
      return deviceRoutes.clientDeviceList(request);
    }
    if (rest.length == 2 &&
        rest.first == 'devices' &&
        rest[1] == 'trust' &&
        request.method == 'PUT') {
      return deviceRoutes.setTrustRequired(request);
    }
    if (rest.length == 2 &&
        rest.first == 'trust' &&
        rest[1] == 'recover' &&
        request.method == 'POST') {
      return deviceRoutes.recoverTrust(request);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[1] == 'self' &&
        rest[2] == 'pair' &&
        request.method == 'POST') {
      return deviceRoutes.pairCurrentDevice(request);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'approval-policy' &&
        request.method == 'PUT') {
      return deviceRoutes.setApprovalPolicy(request, rest[1]);
    }
    if (rest.length == 2 && rest.first == 'devices') {
      if (request.method == 'PATCH') {
        return deviceRoutes.renameClientDevice(request, rest[1]);
      }
    }
    if (rest.length == 3 && rest.first == 'devices' && rest[2] == 'control') {
      if (request.method == 'PUT') {
        return deviceRoutes.takeControl(request, rest[1]);
      }
      if (request.method == 'DELETE') {
        return deviceRoutes.releaseControl(request, rest[1]);
      }
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'trust' &&
        request.method == 'DELETE') {
      return deviceRoutes.revokeDeviceTrust(request, rest[1]);
    }
    if (rest.length == 3 &&
        rest.first == 'devices' &&
        rest[2] == 'sessions' &&
        request.method == 'DELETE') {
      return deviceRoutes.deleteClientDeviceSessions(request, rest[1]);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        rest[1] == 'claim' &&
        request.method == 'POST') {
      return deviceRoutes.claimPairing(request);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        rest[1] == 'start' &&
        request.method == 'POST') {
      return deviceRoutes.startPairing(request);
    }
    if (rest.length == 2 &&
        rest.first == 'pairing' &&
        request.method == 'DELETE') {
      return deviceRoutes.cancelPairing(request, rest[1]);
    }
    if (rest.length == 3 && rest.first == 'devices' && rest[2] == 'push') {
      return deviceRoutes.routeDevicePush(request, rest[1]);
    }
    if (rest.length == 4 &&
        rest.first == 'devices' &&
        rest[2] == 'push' &&
        rest[3] == 'test' &&
        request.method == 'POST') {
      return deviceRoutes.testDevicePush(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'subscriptions' &&
        request.method == 'PUT') {
      return clientRoutes.updateChatSubscriptions(request);
    }
    if (rest.length == 1 &&
        rest.first == 'follow' &&
        request.method == 'DELETE') {
      return clientRoutes.stopFollowing(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handoffs' &&
        request.method == 'GET') {
      return handoffRoutes.listHandoffs(request);
    }
    if (rest.length == 1 &&
        rest.first == 'handoff' &&
        request.method == 'POST') {
      return handoffRoutes.requestHandoff(request);
    }
    // Гостевая ссылка на чат: отдельная модель, не сессия и не handoff
    // управления. Маршруты стоят рядом, чтобы клиент видел одну область API.
    if (rest.length == 2 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        request.method == 'POST') {
      return guestRoutes.startGuestHandoff(request);
    }
    if (rest.length == 4 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        rest[3] == 'confirm' &&
        request.method == 'POST') {
      return guestRoutes.confirmGuestHandoff(request, rest[2]);
    }
    if (rest.length == 3 &&
        rest.first == 'handoff' &&
        rest[1] == 'guest' &&
        request.method == 'DELETE') {
      return guestRoutes.revokeGuestHandoff(request, rest[2]);
    }
    if (rest.length == 3 && rest.first == 'handoff') {
      if (rest[2] == 'accept' && request.method == 'POST') {
        return handoffRoutes.acceptHandoff(request, rest[1]);
      }
      if (rest[2] == 'decline' && request.method == 'POST') {
        return handoffRoutes.declineHandoff(request, rest[1]);
      }
    }
    if (rest.length == 2 &&
        rest.first == 'handoff' &&
        request.method == 'DELETE') {
      return handoffRoutes.cancelHandoff(request, rest[1]);
    }
    if (rest.length == 1 &&
        rest.first == 'device-requests' &&
        request.method == 'GET') {
      return handoffRoutes.listDeviceRequests(request);
    }
    if (rest.length == 1 &&
        rest.first == 'device-requests' &&
        request.method == 'POST') {
      return handoffRoutes.createDeviceRequest(request);
    }
    if (rest.length == 3 && rest.first == 'device-requests') {
      if (rest[2] == 'accept' && request.method == 'POST') {
        return handoffRoutes.acceptDeviceRequest(request, rest[1]);
      }
      if (rest[2] == 'decline' && request.method == 'POST') {
        return handoffRoutes.declineDeviceRequest(request, rest[1]);
      }
    }
    if (rest.length == 2 &&
        rest.first == 'companion' &&
        rest[1] == 'grants' &&
        request.method == 'POST') {
      return companionRoutes.startCompanionGrant(request);
    }
    if (rest.length == 3 &&
        rest.first == 'companion' &&
        rest[1] == 'grants' &&
        request.method == 'DELETE') {
      return companionRoutes.revokeCompanionGrant(request, rest[2]);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown client endpoint',
    );
  }

  Future<void> _routeChats(HttpRequest request, List<String> rest) async {
    // Передача управления действует на все изменения чата, а не только на
    // отправку сообщения: очередь, черновик, правки и метаданные тоже общие.
    // Чтение и отметка прочтения остаются доступны наблюдателю.
    if (rest.isNotEmpty && kernel.kIsChatMutation(request, rest)) {
      kernel.kRequireChatOwner(request, rest.first);
    }
    if (rest.isEmpty && request.method == 'GET') {
      return chatRoutes.chats(request);
    }
    if (rest.isEmpty && request.method == 'POST') {
      return chatRoutes.createChat(request);
    }
    if (rest.length == 1) {
      final id = rest.first;
      if (request.method == 'GET') return chatRoutes.chat(request, id);
      if (request.method == 'PUT') return chatRoutes.saveChat(request, id);
      if (request.method == 'PATCH') return chatRoutes.renameChat(request, id);
      if (request.method == 'DELETE') {
        final deleted = await kernel.kBackend.deleteChat(
          id,
          origin: kernel.kActionOrigin(request),
        );
        // Бэкенд отдаёт и субагентов, удалённых каскадом. Пустой ответ
        // означает старый/внешний бэкенд: корневой чат всё равно закрываем.
        final ids = deleted.isEmpty ? [id] : deleted;
        for (final chatId in ids) {
          // Удалённый чат больше некому передавать: снимаем владение и
          // висящие запросы, иначе событие handoff ссылалось бы на несуществующий
          // объект.
          kernel.kEmitHandoffCleanup(
            kernel.kHandoffs.cleanupChat(chatId),
            reason: 'chat_deleted',
          );
          // Открывать diff в удалённом чате некуда: запрос снимается, а агент
          // получает отмену вместо ожидания до срока.
          kernel.kDeviceRequests.cleanupChat(chatId, reason: 'chat_deleted');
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
          kernel.kRunControls.cleanupChat(chatId);
          for (final entry in kernel.kDraftPresence.cleanupChat(chatId)) {
            if (!kernel.kStateEvents.isClosed) {
              kernel.kStateEvents.add(
                SseDraftPresenceLeft(
                  chatId: entry.chatId,
                  sessionId: entry.sessionId,
                ),
              );
            }
          }
          kernel.kEmitChatDeleted(chatId);
        }
        return kernel.kJson(request.response, HttpStatus.ok, {'chatIds': ids});
      }
    }
    if (rest.length >= 2) {
      final chatId = rest.first;
      switch (rest[1]) {
        case 'draft':
          if (rest.length == 2 && request.method == 'PUT') {
            return chatRoutes.saveDraft(request, chatId);
          }
          if (rest.length == 3 && rest[2] == 'crdt') {
            if (request.method == 'GET') {
              return chatRoutes.loadDraftCrdt(request, chatId);
            }
            if (request.method == 'PUT') {
              return chatRoutes.saveDraftCrdt(request, chatId);
            }
          }
          if (rest.length == 3 &&
              rest[2] == 'presence' &&
              request.method == 'PUT') {
            return chatRoutes.saveDraftPresence(request, chatId);
          }
          if (rest.length == 3 &&
              rest[2] == 'presence' &&
              request.method == 'DELETE') {
            return chatRoutes.deleteDraftPresence(request, chatId);
          }
        case 'message-edits':
          if (rest.length == 2 && request.method == 'PUT') {
            return chatRoutes.saveMessageEdits(request, chatId);
          }
        case 'read':
          if (rest.length == 2 && request.method == 'PUT') {
            return chatRoutes.markChatRead(request, chatId);
          }
        case 'messages':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.messages(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return chatRoutes.send(request, chatId);
          }
          if (rest.length == 3 && request.method == 'PATCH') {
            return chatRoutes.editMessage(request, chatId, rest[2]);
          }
          if (rest.length == 4 &&
              rest[3] == 'following' &&
              request.method == 'DELETE') {
            return chatRoutes.deleteFollowing(request, chatId, rest[2]);
          }
        case 'runs':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.runs(request, chatId);
          }
          if (rest.length == 4 && rest[3] == 'claim') {
            if (request.method == 'GET') {
              return chatRoutes.runClaim(request, chatId, rest[2]);
            }
            if (request.method == 'POST') {
              return chatRoutes.claimRunTerminal(request, chatId, rest[2]);
            }
            if (request.method == 'DELETE') {
              return chatRoutes.releaseRunTerminal(request, chatId, rest[2]);
            }
          }
          if (rest.length == 4 &&
              rest[3] == 'terminal' &&
              request.method == 'GET') {
            return chatRoutes.runTerminalStream(request, chatId, rest[2]);
          }
          if (rest.length == 5 && rest[3] == 'terminal') {
            if (rest[4] == 'input' && request.method == 'POST') {
              return chatRoutes.runTerminalInput(request, chatId, rest[2]);
            }
            if (rest[4] == 'resize' && request.method == 'POST') {
              return chatRoutes.runTerminalResize(request, chatId, rest[2]);
            }
          }
        case 'usage':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.chatUsage(request, chatId);
          }
        case 'budget':
          if (rest.length == 2 && request.method == 'PUT') {
            return chatRoutes.saveBudget(request, chatId);
          }
        case 'project':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.project(request, chatId);
          }
        case 'events':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.events(request, chatId: chatId);
          }
        case 'presence':
          if (rest.length == 2 && request.method == 'PUT') {
            await kernel.kBackend.openChat(chatId);
            return kernel.kJson(request.response, HttpStatus.noContent, {});
          }
        case 'turn':
          if (rest.length == 2 && request.method == 'PUT') {
            return chatRoutes.continueTurn(request, chatId);
          }
          if (rest.length == 2 && request.method == 'DELETE') {
            await kernel.kBackend.stop(
              chatId,
              reason: request.uri.queryParameters['reason'],
              origin: kernel.kActionOrigin(request),
            );
            return kernel.kJson(request.response, HttpStatus.noContent, {});
          }
          if (rest.length == 3 &&
              rest[2] == 'pause' &&
              request.method == 'POST') {
            return chatRoutes.pauseTurn(request, chatId);
          }
          if (rest.length == 3 &&
              rest[2] == 'recovery' &&
              request.method == 'DELETE') {
            await chatRoutes.session(chatId).dismissRecovery();
            return kernel.kJson(request.response, HttpStatus.noContent, {});
          }
        case 'scheduled-tasks':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.scheduledTaskCount(request, chatId);
          }
        case 'forks':
          if (rest.length == 2 && request.method == 'POST') {
            return chatRoutes.forkChat(request, chatId);
          }
        case 'side-chats':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.sideChats(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return chatRoutes.createSideChat(request, chatId);
          }
        case 'regenerations':
          if (rest.length == 2 && request.method == 'POST') {
            return chatRoutes.regenerate(request, chatId);
          }
        case 'compactions':
          if (rest.length == 2 && request.method == 'POST') {
            return chatRoutes.compact(request, chatId);
          }
        case 'queue':
          if (rest.length == 3 && request.method == 'PATCH') {
            return chatRoutes.promoteQueued(request, chatId, rest[2]);
          }
          if (rest.length == 3 && request.method == 'DELETE') {
            return chatRoutes.removeQueued(request, chatId, rest[2]);
          }
        case 'session':
          if (rest.length == 2 && request.method == 'GET') {
            return chatRoutes.sessionInfo(request, chatId);
          }
        case 'host-handoff':
          if (rest.length == 2 && request.method == 'GET') {
            return handoffRoutes.previewHostHandoff(request, chatId);
          }
          if (rest.length == 2 && request.method == 'POST') {
            return handoffRoutes.hostHandoff(request, chatId);
          }
      }
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown chat endpoint',
    );
  }
}
