import 'dart:convert';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';

/// Разбор и сборка JSON для HTTP API.
///
/// Функции общие для маршрутов: отдельный домен не копирует формат чата,
/// проекта или карточки. Имена публичные, потому что маршруты живут в других
/// библиотеках и не видят приватные символы сервера.

Project projectFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Project(
    id: id,
    hostId: '${json['hostId'] ?? ''}',
    name: '${json['name'] ?? ''}',
    workspace: '${json['workspace'] ?? ''}',
    workspaceKey: '${json['workspaceKey'] ?? ''}',
    policyProfileId: json['policyProfileId'] as String?,
    trustAgentsMd: json['trustAgentsMd'] == true,
    skillsInitialized: json['skillsInitialized'] == true,
    archivedAt: date(json['archivedAt']),
    revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    createdAt: date(json['createdAt']) ?? now,
    updatedAt: date(json['updatedAt']) ?? now,
  );
}

Map<String, Object?> memoryJson(ProjectMemory memory) => {
  'projectId': memory.projectId,
  'summary': memory.summary,
  'updatedAt': memory.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> skillJson(ProjectSkill skill) => {
  'name': skill.name,
  'trusted': skill.trusted,
};

PolicyProfile policyFromJson(String id, Map<String, dynamic> json) =>
    PolicyProfile(
      id: id,
      name: '${json['name'] ?? ''}',
      description: json['description'] as String?,
      profile: SecurityProfile.decode('${json['profile'] ?? '{}'}'),
      createdAt: date(json['createdAt']) ?? DateTime.now(),
      updatedAt: date(json['updatedAt']) ?? DateTime.now(),
    );

Map<String, Object?> policyJson(PolicyProfile profile) => {
  'id': profile.id,
  'name': profile.name,
  'description': profile.description,
  'profile': profile.profile.encode(),
  'createdAt': profile.createdAt.toUtc().toIso8601String(),
  'updatedAt': profile.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> keyInfoJson(LlmKeyInfo info) => {
  'label': info.label,
  'usage': info.usage,
  'limit': info.limit,
  'limitRemaining': info.limitRemaining,
  'limitReset': info.limitReset,
  'isFreeTier': info.isFreeTier,
  'expiresAt': info.expiresAt?.toUtc().toIso8601String(),
};

Map<String, String>? stringMap(Object? value) {
  if (value is! Map) return null;
  return {
    for (final entry in value.entries)
      if (entry.value is String) '${entry.key}': entry.value as String,
  };
}

Host hostFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Host(
    id: id,
    name: '${json['name'] ?? ''}',
    kind: HostKind.values.byName('${json['kind'] ?? 'local'}'),
    address: json['address'] as String?,
    port: json['port'] is num ? (json['port'] as num).toInt() : 22,
    username: json['username'] as String?,
    authType: SshAuthType.values.byName('${json['authType'] ?? 'key'}'),
    keyPath: json['keyPath'] as String?,
    os: HostOs.values.byName('${json['os'] ?? 'posix'}'),
    defaultWorkspace: json['defaultWorkspace'] as String?,
    shellOverride: json['shellOverride'] as String?,
    notes: json['notes'] as String?,
    connectTimeoutSeconds: json['connectTimeoutSeconds'] is num
        ? (json['connectTimeoutSeconds'] as num).toInt()
        : null,
    hostKeyFingerprint: json['hostKeyFingerprint'] as String?,
    lastCheckAt: date(json['lastCheckAt']),
    lastLatencyMs: json['lastLatencyMs'] is num
        ? (json['lastLatencyMs'] as num).toInt()
        : null,
    lastCheckError: json['lastCheckError'] as String?,
    revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    createdAt: date(json['createdAt']) ?? now,
    updatedAt: date(json['updatedAt']) ?? now,
  );
}

Map<String, Object?> hostJson(Host host) => {
  'id': host.id,
  'name': host.name,
  'kind': host.kind.name,
  'address': host.address,
  'port': host.port,
  'username': host.username,
  'authType': host.authType.name,
  'keyPath': host.keyPath,
  'hostKeyFingerprint': host.hostKeyFingerprint,
  'os': host.os.name,
  'systemLabel': host.systemLabel,
  'defaultWorkspace': host.defaultWorkspace,
  'shellOverride': host.shellOverride,
  'notes': host.notes,
  'connectTimeoutSeconds': host.connectTimeoutSeconds,
  'lastCheckAt': host.lastCheckAt?.toUtc().toIso8601String(),
  'lastLatencyMs': host.lastLatencyMs,
  'lastCheckError': host.lastCheckError,
  'revision': host.revision,
  'createdAt': host.createdAt.toUtc().toIso8601String(),
  'updatedAt': host.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> stepsJson(StepsDisplay steps) => {
  'group': steps.group,
  'expandWhileActive': steps.expandWhileActive,
  'thoughts': steps.thoughts.name,
  'tools': steps.tools.name,
};

Map<String, Object?> projectJson(Project project) => {
  'id': project.id,
  'hostId': project.hostId,
  'name': project.name,
  'workspace': project.workspace,
  'workspaceKey': project.workspaceKey,
  'policyProfileId': project.policyProfileId,
  'trustAgentsMd': project.trustAgentsMd,
  'skillsInitialized': project.skillsInitialized,
  'archivedAt': project.archivedAt?.toUtc().toIso8601String(),
  'revision': project.revision,
  'createdAt': project.createdAt.toUtc().toIso8601String(),
  'updatedAt': project.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> catalogJson(ModelCatalogState state) => {
  'models': [for (final model in state.models) modelJson(model)],
  'saved': {
    for (final entry in state.saved.entries)
      entry.key: {
        'id': entry.value.id,
        'name': entry.value.name,
        'contextLength': entry.value.contextLength,
        'supportsTools': entry.value.supportsTools,
        'inputModalities': entry.value.inputModalities,
        'reasoning': entry.value.reasoning?.toJson(),
      },
  },
  'syncedAt': state.syncedAt?.toUtc().toIso8601String(),
  'loading': state.loading,
  'error': state.error,
  'providers': [for (final item in state.providers) descriptorJson(item)],
  'providerStatuses': {
    for (final entry in state.providerStatuses.entries)
      entry.key: providerStatusJson(entry.value),
  },
};

/// Дескриптор провайдера в JSON-ответе.
Map<String, Object?> descriptorJson(LlmProviderDescriptor descriptor) => {
  'id': descriptor.id,
  'label': descriptor.label,
  'modelPrefix': descriptor.modelPrefix,
  'defaultBaseUrl': descriptor.defaultBaseUrl,
  'requiresApiKey': descriptor.requiresApiKey,
  'supportsApiKey': descriptor.supportsApiKey,
  'supportsBaseUrl': descriptor.supportsBaseUrl,
  'supportsEnabledToggle': descriptor.supportsEnabledToggle,
  'supportsKeyInfo': descriptor.supportsKeyInfo,
  'apiKeyExample': descriptor.apiKeyExample,
};

/// Статус провайдера в JSON-ответе. Ключ не передаётся: только признак и маска.
Map<String, Object?> providerStatusJson(LlmProviderStatus status) => {
  'id': status.id,
  'enabled': status.enabled,
  'baseUrl': status.baseUrl,
  'apiKeySet': status.apiKeySet,
  'apiKeyTail': status.apiKeyTail,
  'available': status.available,
  'modelCount': status.modelCount,
  'error': status.error,
  'checkedAt': status.checkedAt?.toUtc().toIso8601String(),
  'keyInfo': status.keyInfo == null ? null : keyInfoJson(status.keyInfo!),
};

Map<String, Object?> modelJson(LlmModelInfo model) => {
  'id': model.id,
  'name': model.name,
  'contextLength': model.contextLength,
  'supportsTools': model.supportsTools,
  'supportsChat': model.supportsChat,
  'supportsDecisions': model.supportsDecisions,
  'promptPrice': model.promptPrice,
  'completionPrice': model.completionPrice,
  'created': model.created,
  'inputModalities': model.inputModalities,
  'reasoning': model.reasoning?.toJson(),
};

List<AttachmentRef> attachments(Object? raw) {
  if (raw is! List) return const [];
  return [
    for (final item in raw)
      if (item is Map)
        AttachmentRef(
          name: '${item['name'] ?? ''}',
          mode: AttachmentMode.values.byName('${item['mode'] ?? 'file'}'),
          id: item['id'] is String ? item['id'] as String : null,
          content: item['content'] as String?,
          mimeType: item['mimeType'] as String?,
          sizeBytes: item['sizeBytes'] is num
              ? (item['sizeBytes'] as num).toInt()
              : 0,
          bytes: item['bytes'] is String
              ? Uint8List.fromList(base64Decode(item['bytes'] as String))
              : null,
        ),
  ];
}

List<MentionRef> mentions(Object? raw) {
  if (raw is! List) return const [];
  return [
    for (final item in raw)
      if (item is Map) MentionRef.fromJson(Map<String, dynamic>.from(item)),
  ];
}

Chat chatFromJson(String id, Map<String, dynamic> json) {
  final now = DateTime.now();
  return Chat(
    id: id,
    hostId: '${json['hostId'] ?? ''}',
    projectId: json['projectId'] as String?,
    kind: ChatKind.values.byName('${json['kind'] ?? 'main'}'),
    parentChatId: json['parentChatId'] as String?,
    rootChatId: json['rootChatId'] as String?,
    depth: json['depth'] is num ? (json['depth'] as num).toInt() : 0,
    originMessageId: json['originMessageId'] as String?,
    title: '${json['title'] ?? ''}',
    titleSource: ChatTitleSource.values.byName(
      '${json['titleSource'] ?? 'none'}',
    ),
    model: json['model'] as String?,
    reasoning: ReasoningPreference.parse(
      json['reasoning'] as String?,
      fallback: ReasoningPreference.inherit,
    ),
    policyMode: PolicyMode.values.byName('${json['policyMode'] ?? 'ask'}'),
    workspace: json['workspace'] as String?,
    lastPromptTokens: json['lastPromptTokens'] as int?,
    lastCompletionTokens: json['lastCompletionTokens'] as int?,
    contextLength: json['contextLength'] as int?,
    lastReadSeq: json['lastReadSeq'] is num
        ? (json['lastReadSeq'] as num).toInt()
        : 0,
    readRevision: json['readRevision'] is num
        ? (json['readRevision'] as num).toInt()
        : 0,
    lastMessageSeq: json['lastMessageSeq'] is num
        ? (json['lastMessageSeq'] as num).toInt()
        : 0,
    unreadCount: json['unreadCount'] is num
        ? (json['unreadCount'] as num).toInt()
        : 0,
    createdAt: date(json['createdAt']) ?? now,
    updatedAt: date(json['updatedAt']) ?? now,
  );
}

DateTime? date(Object? value) => value is String && value.isNotEmpty
    ? DateTime.tryParse(value)?.toUtc()
    : null;

Map<String, Object?> searchHitJson(SearchHit hit) => {
  'kind': hit.kind.name,
  'title': hit.title,
  'score': hit.score,
  'chatId': hit.chatId,
  'chatTitle': hit.chatTitle,
  'projectId': hit.projectId,
  'messageId': hit.messageId,
  'seq': hit.seq,
  'snippet': hit.snippet,
};

/// Снимок входящих. Карточки сериализуются теми же помощниками, что и
/// события `approval`/`question`/`editFileChanges`: форма одна, чтобы окно
/// не разбирало один и тот же объект двумя способами.
Map<String, Object?> attentionJson(
  AttentionSnapshot snapshot, {
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  String? currentSessionId,
}) => {
  'revision': snapshot.revision,
  // Готовое число для бейджа приложения. Считается по всем чатам, а не по
  // `items`: отложенный чат не требует внимания, но остаётся непрочитанным.
  // Поле присутствует всегда, даже с null, — старый сервер его не присылает.
  'unreadTotal': snapshot.unreadTotal,
  'items': [
    for (final item in snapshot.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'reasons': [for (final reason in item.reasons) reason.name],
        'approvals': [
          for (final request in item.approvals)
            approvalJson(
              request,
              capabilities: capabilities,
              approvalPolicy: approvalPolicy,
              currentSessionId: currentSessionId,
            ),
        ],
        'questions': [
          for (final question in item.questions)
            questionJson(question, currentSessionId: currentSessionId),
        ],
        'editFileChanges': [
          for (final request in item.editFileChanges) editJson(request),
        ],
        'unreadCount': item.unreadCount,
        'lastReadSeq': item.lastReadSeq,
        'lastMessageSeq': item.lastMessageSeq,
        'running': item.running,
        'turnAt': item.turnAt?.toUtc().toIso8601String(),
        'updatedAt': item.updatedAt.toUtc().toIso8601String(),
      },
  ],
  // Общая пауза уведомлений. Поле присутствует всегда, даже с null: по нему
  // новый клиент отличает сервер с поддержкой паузы от старого.
  'pause': snapshot.pause == null
      ? null
      : {
          'until': snapshot.pause!.until.toUtc().toIso8601String(),
          'reason': snapshot.pause!.reason.name,
          'revision': snapshot.pause!.revision,
        },
  // Отложенные чаты в `items` отсутствуют, но окно должно показать срок и
  // предложить вернуть чат раньше. Один снимок — один момент времени, поэтому
  // срок не расходится между устройствами.
  'snoozed': [
    for (final snooze in snapshot.snoozed)
      {
        'chatId': snooze.chatId,
        'until': snooze.until.toUtc().toIso8601String(),
        'revision': snooze.revision,
      },
  ],
};

/// Снимок пульта агента.
///
/// Форма плоская: экран показывает одну строку на чат, а не открывает чат
/// целиком. Текст очереди уже обрезан доменом, чтобы SSE-событие не несло
/// историю сообщений.
Map<String, Object?> agentOverviewJson(AgentOverview snapshot) => {
  'revision': snapshot.revision,
  'items': [
    for (final item in snapshot.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'model': item.model,
        'running': item.running,
        'paused': item.paused,
        'pauseRequested': item.pauseRequested,
        'queue': [
          for (final prompt in item.queue)
            {
              'id': prompt.id,
              'text': prompt.text,
              'kind': prompt.kind.name,
              'isEvent': prompt.isEvent,
            },
        ],
        'pendingApprovals': item.pendingApprovals,
        'pendingQuestions': item.pendingQuestions,
        'pendingEditFileChanges': item.pendingEditFileChanges,
        'activeTool': item.activeTool == null
            ? null
            : {
                'runId': item.activeTool!.runId,
                'name': item.activeTool!.name,
                'status': item.activeTool!.status.name,
                'command': item.activeTool!.command,
                'argsPreview': item.activeTool!.argsPreview,
                'startedAt': item.activeTool!.startedAt
                    .toUtc()
                    .toIso8601String(),
              },
        'promptTokens': item.promptTokens,
        'completionTokens': item.completionTokens,
        'contextLength': item.contextLength,
        'dailyCostUsd': item.dailyCostUsd,
        'dailyBudgetUsd': item.dailyBudgetUsd,
        'updatedAt': item.updatedAt.toUtc().toIso8601String(),
      },
  ],
};

/// Сроки напоминаний, которые только что наступили.
///
/// Отдельно от `chatStatusChanged`: снимок уже вернул чат во входящие, а это
/// событие позволяет окну показать системное напоминание и объяснить, почему
/// чат снова здесь. Необязательно для старых клиентов: они увидят только
/// возвращённый чат.
Map<String, Object?> attentionDueJson(String chatId) => {'chatId': chatId};

/// Дайджест «пока вас не было».
///
/// Итоговые счётчики дублируют суммы по `items`: их может использовать
/// клиент, который не разбирает разбивку по чатам. Текущий клиент считает
/// итоги по `items`, чтобы раскрытый список и сводка совпадали.
Map<String, Object?> attentionDigestJson(AttentionDigest digest) => {
  'newMessages': digest.newMessages,
  'finishedTurns': digest.finishedTurns,
  'approvals': digest.approvals,
  'questions': digest.questions,
  'editFileChanges': digest.editFileChanges,
  'problems': digest.problems,
  'items': [
    for (final item in digest.items)
      {
        'chatId': item.chatId,
        'hostId': item.hostId,
        'projectId': item.projectId,
        'title': item.title,
        'unreadMessages': item.unreadMessages,
        'finishedTurns': item.finishedTurns,
        'approvals': item.approvals,
        'questions': item.questions,
        'editFileChanges': item.editFileChanges,
        'problems': item.problems,
      },
  ],
};

Map<String, Object?> chatJson(
  Chat chat, {
  required bool running,
  required bool waiting,
}) => {
  'running': running,
  'waiting': waiting,
  'id': chat.id,
  'hostId': chat.hostId,
  'projectId': chat.projectId,
  'kind': chat.kind.name,
  'parentChatId': chat.parentChatId,
  'rootChatId': chat.rootChatId,
  'depth': chat.depth,
  'originMessageId': chat.originMessageId,
  'title': chat.title,
  'titleSource': chat.titleSource.name,
  'model': chat.model,
  'reasoning': chat.reasoning.name,
  'policyMode': chat.policyMode.name,
  'workspace': chat.workspace,
  'lastPromptTokens': chat.lastPromptTokens,
  'lastCompletionTokens': chat.lastCompletionTokens,
  'contextLength': chat.contextLength,
  'draft': draftJson(chat.draft),
  'messageEdits': encodeMessageEdits(chat.messageEdits),
  'draftRevision': chat.draftRevision,
  'draftCrdtRevision': chat.draftCrdtRevision,
  'messageEditsRevision': chat.messageEditsRevision,
  'revision': chat.revision,
  'lastReadSeq': chat.lastReadSeq,
  'readRevision': chat.readRevision,
  'lastMessageSeq': chat.lastMessageSeq,
  'unreadCount': chat.unreadCount,
  'createdAt': chat.createdAt.toUtc().toIso8601String(),
  'updatedAt': chat.updatedAt.toUtc().toIso8601String(),
};

Map<String, Object?> draftJson(ChatDraft draft) => {
  'text': draft.text,
  'attachments': [
    for (final attachment in draft.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in draft.mentions) mention.toJson()],
};

Map<String, Object?> messageJson(ChatMessage message) => {
  'id': message.id,
  'chatId': message.chatId,
  'seq': message.seq,
  'role': message.role.name,
  'text': message.text,
  'reasoning': message.reasoning,
  'toolCalls': [
    for (final call in message.toolCalls)
      {'id': call.id, 'name': call.name, 'arguments': call.arguments},
  ],
  'toolCallId': message.toolCallId,
  'attachments': [
    for (final attachment in message.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in message.mentions) mention.toJson()],
  'createdAt': message.createdAt.toUtc().toIso8601String(),
};

Map<String, Object?> runJson(ToolRun run, {Map<String, Object?>? claim}) => {
  'id': run.id,
  'chatId': run.chatId,
  'messageId': run.messageId,
  'toolName': run.toolName,
  'argsJson': run.argsJson,
  'command': run.command,
  'background': run.background,
  'status': run.status.name,
  'resultError': run.resultError,
  'pid': run.pid,
  'exitCode': run.exitCode,
  'timedOut': run.timedOut,
  'outputText': run.outputText,
  'outputTruncated': run.outputTruncated,
  'resultPreview': run.resultPreview,
  'startedAt': run.startedAt.toUtc().toIso8601String(),
  'finishedAt': run.finishedAt?.toUtc().toIso8601String(),
  'toolCallId': run.toolCallId,
  'pendingCard': run.pendingCard == null ? null : jsonDecode(run.pendingCard!),
  'claim': ?claim,
};

Map<String, Object?> turnSnapshotJson(TurnSnapshot snapshot) => {
  'text': snapshot.text,
  'reasoning': snapshot.reasoning,
  'isRunning': snapshot.isRunning,
  'paused': snapshot.paused,
  'pauseRequested': snapshot.pauseRequested,
  if (snapshot.recovery != null) 'recovery': snapshot.recovery!.toJson(),
};

Map<String, Object?> undoJson(ActionUndo action) => {
  'id': action.id,
  'kind': action.kind.name,
  'targetId': action.targetId,
  'title': action.title,
  'createdAt': action.createdAt.toUtc().toIso8601String(),
  'expiresAt': action.expiresAt.toUtc().toIso8601String(),
  if (action.origin != null) 'origin': action.origin!.toJson(),
};

Map<String, Object?> queueJson(QueuedPrompt item) => {
  'id': item.id,
  'text': item.text,
  'isEvent': item.isEvent,
  'kind': item.kind.name,
  'note': item.note,
  if (item.origin != null) 'origin': item.origin!.toJson(),
  'attachments': [
    for (final attachment in item.attachments)
      {
        'name': attachment.name,
        'mode': attachment.mode.name,
        'id': attachment.id,
        'mimeType': attachment.mimeType,
        'sizeBytes': attachment.sizeBytes,
      },
  ],
  'mentions': [for (final mention in item.mentions) mention.toJson()],
};

/// Черновик ответа на карточку для JSON.
///
/// [currentSessionId] нужен только для флага `own`: одно и то же событие
/// получают все окна, а подпись «печатает …» показывают лишь те, где пишет
/// кто-то другой. Идентификатор сессии автора наружу не отдаётся.
Map<String, Object?> interactionDraftJson(
  InteractionDraft draft, {
  String? currentSessionId,
}) => {
  'text': draft.text,
  'revision': draft.revision,
  'authorName': draft.authorDeviceName,
  'authorClientId': draft.authorClientId,
  'own':
      currentSessionId != null &&
      draft.authorSessionId.isNotEmpty &&
      draft.authorSessionId == currentSessionId,
  if (draft.updatedAt != null)
    'updatedAt': draft.updatedAt!.toUtc().toIso8601String(),
};

/// Имя и тело SSE-события черновика карточки.
///
/// У вопроса ключ — `questionId`, у подтверждения — `requestId`: клиент уже
/// знает эти имена по событиям карточек и не должен переводить одно в другое.
(String, Map<String, Object?>) interactionDraftEvent(
  InteractionDraftChange value, {
  String? currentSessionId,
}) => switch (value.kind) {
  InteractionDraftKind.question => (
    'questionDraftChanged',
    {
      'chatId': value.chatId,
      'questionId': value.cardId,
      'draft': interactionDraftJson(
        value.draft,
        currentSessionId: currentSessionId,
      ),
    },
  ),
  InteractionDraftKind.approval => (
    'approvalDraftChanged',
    {
      'chatId': value.chatId,
      'requestId': value.cardId,
      'draft': interactionDraftJson(
        value.draft,
        currentSessionId: currentSessionId,
      ),
    },
  ),
};

Map<String, Object?> approvalJson(
  ApprovalRequest request, {
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  String? currentSessionId,
}) {
  final policy = approvalPolicy;
  final allowed = request.risk == ApprovalRisk.destructive
      ? policy.allowsDestructiveApprovals
      : policy.allowsApprovals;
  return {
    'id': request.id,
    'chatId': request.chatId,
    'toolName': request.toolName,
    'summary': request.summary,
    'reason': request.reason,
    // Телефон не показывает diff: не тратим его трафик. Старый клиент без
    // манифеста получает поле, как раньше.
    if (capabilities.supportsDiffView) 'diff': request.diff,
    'turnId': request.turnId,
    'permissionKey': request.permissionKey,
    'grantable': request.grantable,
    // Уровень риска нужен интерфейсу, чтобы объяснить, почему кнопок нет.
    // Решение всё равно принимает сервер по живой карточке.
    'risk': request.risk.name,
    // `true` — карточку нельзя подтвердить с этого представления. Причина —
    // сохранённая политика устройства, а не `trusted`: `none` не подтверждает
    // и безопасные действия. Старое поле оставлено для клиентов, которые ещё
    // не знают про политику.
    'requiresApprovalPolicy': !allowed,
    'requiresTrustedDevice':
        request.risk == ApprovalRisk.destructive &&
        !policy.allowsDestructiveApprovals,
    'approvalPolicy': policy.wireName,
    'answerDraft': interactionDraftJson(
      request.answerDraft,
      currentSessionId: currentSessionId,
    ),
  };
}

Map<String, Object?> questionJson(
  UserQuestion question, {
  String? currentSessionId,
}) => {
  'id': question.id,
  'chatId': question.chatId,
  'text': question.text,
  'answerDraft': interactionDraftJson(
    question.answerDraft,
    currentSessionId: currentSessionId,
  ),
};

Map<String, Object?> editJson(EditFileChangesRequest request) => {
  'id': request.id,
  'chatId': request.chatId,
  'files': [
    for (final file in request.files)
      {'path': file.path, 'kind': file.kind.name},
  ],
  'shellMayHaveChangedFiles': request.shellMayHaveChangedFiles,
  'scheduledTasks': request.scheduledTasks,
};
