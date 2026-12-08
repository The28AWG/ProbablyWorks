import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/domain/attention_digest.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/draft_presence.dart';

/// События SSE и правила, кому их доставлять.
///
/// Типы собирает сервер, а сериализатор читает их уже в момент отправки:
/// признаки «это мой экран» зависят от соединения, а не от момента действия.

bool matchesChat(Object event, String? chatId) {
  // Runtime, файлы моделей, снимок входящих и дайджест после паузы —
  // глобальное состояние, а не событие конкретного чата.
  if (event is ModelRuntimeState ||
      event is LocalModelsState ||
      event is AgentOverview ||
      event is AttentionSnapshot ||
      event is SseClientSessionsChanged ||
      event is SseDeviceRequestEvent ||
      event is SseNotificationDigestDue) {
    return true;
  }
  final eventChatId = sseEventChatId(event);
  return chatId == null || eventChatId == chatId;
}

/// Тяжёлые события открытого чата: их не нужно рассылать во все окна.
///
/// Карточки (`approval`, `question`, `editFileChanges`), завершение хода,
/// удаление чата и `stateChanged` остаются глобальными: они нужны бейджам,
/// уведомлениям и закрытию экрана даже там, где чат не открыт.
bool isHeavyChatEvent(Object event) =>
    event is AgentTextDelta ||
    event is AgentReasoningDelta ||
    event is AgentMessageAdded ||
    event is AgentTurnSnapshot ||
    event is AgentRunChanged ||
    event is AgentUsageUpdated ||
    event is AgentQueueChanged ||
    // Черновик нужен только экрану, где карточка видна. Остальные окна
    // получат его в снимке чата при открытии, а не потоком на каждый символ.
    event is InteractionDraftChange ||
    // Полное CRDT-состояние и курсоры нужны только открытому черновику.
    // Остальные окна возьмут текст из снимка чата, а курсор им не нужен.
    event is SseDraftCrdtChanged ||
    event is SseDraftPresenceChanged ||
    event is SseDraftPresenceLeft;

String? sseEventChatId(Object event) => switch (event) {
  AgentEvent value => value.chatId,
  ApprovalRequest value => value.chatId,
  UserQuestion value => value.chatId,
  EditFileChangesRequest value => value.chatId,
  InteractionResolution value => value.chatId,
  InteractionDraftChange value => value.chatId,
  SseChatChanged value => value.chatId,
  SseChatDeleted value => value.chatId,
  SseChatReadChanged value => value.chatId,
  SseDraftChanged value => value.chatId,
  SseDraftCrdtChanged value => value.chatId,
  SseDraftPresenceChanged value => value.entry.chatId,
  SseDraftPresenceLeft value => value.chatId,
  SseAttentionDue value => value.chatId,
  SseHandoffEvent value => value.chatId,
  SseRunClaimChanged value => value.chatId,
  SseCompanionEvent value => value.chatId,
  SseGuestHandoffEvent value => value.chatId,
  SseDeviceRequestEvent value => value.chatId,
  _ => null,
};

/// Относится ли устройство к текущей сессии соединения.
///
/// Событие присутствия одно для всех окон, а флаг `current` у каждого свой.
/// Устройство считается текущим, если хотя бы одна его сессия совпала с
/// fingerprint соединения.
bool deviceMatchesSession(
  Object? deviceId,
  List<Map<String, Object?>> sessions,
  String? currentSessionFingerprint,
) {
  if (deviceId is! String || currentSessionFingerprint == null) return false;
  for (final session in sessions) {
    if (session['id'] != currentSessionFingerprint) continue;
    final clientId = session['clientId'];
    final fallback = session['deviceId'];
    final key = clientId is String && clientId.isNotEmpty
        ? clientId
        : fallback is String
        ? fallback
        : '';
    return key == deviceId;
  }
  return false;
}

/// Бэкенд, умеющий найти ожидающую карточку по id.
///
/// Проверка риска не должна молча отключаться: без реестра карточек нельзя
/// отличить безопасное действие от опасного, поэтому неподдерживаемый бэкенд
/// отвечает `503`, а не пропускает подтверждение.
///
/// Принимает [Object], а не [AgentApi]: интерфейс поиска необязательный, и
/// статический анализ не должен считать проверку типа заведомо ложной.
/// Вид карточки взаимодействия, решение по которой меняет чат.
///
/// Нужен только серверу: по нему он знает, каким интерфейсом искать чат
/// карточки перед проверкой владельца.
enum SseInteractionCard { approval, question, editFileChanges }

ApprovalLookupApi requireApprovalLookup(Object backend) {
  if (backend is ApprovalLookupApi) return backend;
  throw const AgentApiException(
    HttpStatus.serviceUnavailable,
    'approval_risk_unavailable',
    'the agent cannot report pending approval risk',
  );
}

/// Владеет ли этот экран терминалом запуска.
///
/// Сравнение через `==` с nullable fingerprint опасно: у соединения без сессии
/// обе стороны `null`, и свободный терминал выглядел бы занятым этим экраном.
/// Поэтому отсутствие сессии всегда даёт `false`.
bool ownedBySession(RunControlOwner? owner, String? fingerprint) =>
    fingerprint != null && owner?.sessionFingerprint == fingerprint;

/// Ждёт ли передачу именно этот экран.
bool requestedBySession(
  List<RunControlRequester> requests,
  String? fingerprint,
) =>
    fingerprint != null &&
    requests.any((request) => request.sessionFingerprint == fingerprint);

(String, Map<String, Object?>) sseEvent(
  Object event, {
  String? currentSessionFingerprint,
  String? currentSessionId,
  DeviceCapabilities? capabilities,
  required DeviceApprovalPolicy approvalPolicy,
  bool supportsUndo = false,
}) => switch (event) {
  AgentTurnStarted value => ('turnStarted', {'chatId': value.chatId}),
  AgentPauseChanged value => (
    'pauseChanged',
    {'chatId': value.chatId, 'requested': value.requested},
  ),
  AgentTurnFinished value => (
    'turnFinished',
    {
      'chatId': value.chatId,
      'end': value.end.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  AgentMessageAdded value => (
    'messageAdded',
    {'chatId': value.chatId, 'message': messageJson(value.message)},
  ),
  AgentTextDelta value => (
    'textDelta',
    {'chatId': value.chatId, 'text': value.text, 'reset': value.reset},
  ),
  AgentReasoningDelta value => (
    'reasoningDelta',
    {'chatId': value.chatId, 'text': value.text, 'reset': value.reset},
  ),
  AgentTurnSnapshot value => (
    'turnSnapshot',
    {
      'chatId': value.chatId,
      'text': value.text,
      'reasoning': value.reasoning,
      'isRunning': value.isRunning,
      'paused': value.paused,
      'pauseRequested': value.pauseRequested,
      if (value.recovery != null) 'recovery': value.recovery!.toJson(),
    },
  ),
  AgentRunChanged value => (
    'runChanged',
    {'chatId': value.chatId, 'run': runJson(value.run)},
  ),
  SseRunChanged value => (
    'runChanged',
    {
      'chatId': value.chatId,
      'run': runJson(
        value.run,
        claim: value.claim?.toJson(
          ownedByCurrent: ownedBySession(
            value.claim?.owner,
            currentSessionFingerprint,
          ),
          requestedByCurrent: requestedBySession(
            value.claim?.requests ?? const [],
            currentSessionFingerprint,
          ),
        ),
      ),
    },
  ),
  AgentQueueChanged value => (
    'queueChanged',
    {
      'chatId': value.chatId,
      'size': value.size,
      'queueRevision': value.revision,
      'items': [for (final item in value.queue) queueJson(item)],
    },
  ),
  AgentFailureRaised value => (
    'failure',
    {'chatId': value.chatId, 'message': value.failure.message},
  ),
  AgentTrustNeeded value => (
    'trustNeeded',
    {'chatId': value.chatId, 'workspace': value.workspace},
  ),
  AgentUsageUpdated value => (
    'usage',
    {
      'chatId': value.chatId,
      'promptTokens': value.promptTokens,
      'limit': value.limit,
      'estimated': value.estimated,
      'contextWindowKnown': value.contextWindowKnown,
      'dailyCostUsd': value.dailyCostUsd,
      'dailyBudgetUsd': value.dailyBudgetUsd,
    },
  ),
  AgentStateChanged value => ('stateChanged', {'chatId': value.chatId}),
  AgentChatDeleted value => ('chatDeleted', {'chatId': value.chatId}),
  ApprovalRequest value => (
    'approval',
    approvalJson(
      value,
      capabilities: capabilities,
      approvalPolicy: approvalPolicy,
      currentSessionId: currentSessionId,
    ),
  ),
  UserQuestion value => (
    'question',
    questionJson(value, currentSessionId: currentSessionId),
  ),
  EditFileChangesRequest value => ('editFileChanges', editJson(value)),
  InteractionDraftChange value => interactionDraftEvent(
    value,
    currentSessionId: currentSessionId,
  ),
  ApprovalResolved value => (
    'approvalResolved',
    {
      'chatId': value.chatId,
      'requestId': value.requestId,
      if (value.action != null) 'action': value.action!.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  QuestionResolved value => (
    'questionResolved',
    {
      'chatId': value.chatId,
      'questionId': value.questionId,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  EditFileChangesResolved value => (
    'editFileChangesResolved',
    {
      'chatId': value.chatId,
      'requestId': value.requestId,
      if (value.choice != null) 'choice': value.choice!.name,
      if (value.origin != null) 'origin': value.origin!.toJson(),
    },
  ),
  ModelRuntimeState value => ('modelRuntime', {'runtime': value.toJson()}),
  LocalModelsState value => ('localModels', value.toJson()),
  SseChatChanged value => ('chatChanged', {'chatId': value.chatId}),
  SseChatDeleted value => ('chatDeleted', {'chatId': value.chatId}),
  SseChatReadChanged value => (
    'chatReadChanged',
    {
      'chatId': value.chatId,
      'lastReadSeq': value.lastReadSeq,
      'lastMessageSeq': value.lastMessageSeq,
      'unreadCount': value.unreadCount,
      'readRevision': value.readRevision,
    },
  ),
  SseClientSessionsChanged value => (
    'clientSessionsChanged',
    {
      'currentSessionId': currentSessionFingerprint,
      'presenceRevision': value.revision,
      'supportsControl': true,
      'supportsHandoff': true,
      'supportsWorkspace': true,
      'supportsFollow': true,
      'supportsMonitor': true,
      'supportsApprovalPolicy': true,
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      'supportsSseReplay': true,
      'supportsUndo': supportsUndo,
      'supportsRunControl': true,
      'supportsDeviceRequests': true,
      'controlDeviceKey': value.controlDeviceKey,
      'trustRequired': value.trustRequired,
      'trustRevision': value.trustRevision,
      'trustDegraded': value.trustDegraded,
      'recoveryKeySet': value.recoveryKeySet,
      'canPairCurrentDevice':
          value.canPairCurrentDevice[currentSessionFingerprint] ?? false,
      'sessions': [
        for (final session in value.sessions)
          {...session, 'current': session['id'] == currentSessionFingerprint},
      ],
      // Устройства приходят тем же снимком, чтобы переименование и последняя
      // активность не требовали отдельного запроса на каждое окно.
      'devices': [
        for (final device in value.devices)
          {
            ...device,
            'current': deviceMatchesSession(
              device['id'],
              value.sessions,
              currentSessionFingerprint,
            ),
          },
      ],
    },
  ),
  AgentOverview value => ('agentOverviewChanged', agentOverviewJson(value)),
  AttentionSnapshot value => (
    'chatStatusChanged',
    // `own` считается для соединения: без него подпись «печатает …» в снимке
    // показывала бы пользователю собственное изменение.
    attentionJson(
      value,
      capabilities: capabilities,
      approvalPolicy: approvalPolicy,
      currentSessionId: currentSessionId,
    ),
  ),
  SseUndoChanged value => (
    'undoChanged',
    {
      'windowSeconds': actionUndoWindow.inSeconds,
      'actions': [for (final action in value.actions) undoJson(action)],
    },
  ),
  SseAttentionDue value => ('attentionDue', attentionDueJson(value.chatId)),
  SseNotificationDigestDue value => (
    'notificationDigestDue',
    attentionDigestJson(value.digest),
  ),
  SseStateChanged value => ('stateAreaChanged', {'area': value.area}),
  SseDraftChanged value => (
    'draftChanged',
    {'chatId': value.chatId, 'revision': value.revision},
  ),
  SseDraftCrdtChanged value => (
    'draftCrdtChanged',
    {
      'chatId': value.chatId,
      'revision': value.revision,
      'draftRevision': value.draftRevision,
      'state': value.state.toJson(),
    },
  ),
  SseDraftPresenceChanged value => (
    'draftPresenceChanged',
    {
      'chatId': value.entry.chatId,
      // Сырой id сессии — секрет: по нему можно выдать себя за другое окно.
      // Наружу уходит только fingerprint, как и в списке сессий.
      'sessionId': ApiAccessLog.fingerprint(value.entry.sessionId),
      'deviceName': value.entry.deviceName,
      'offset': value.entry.offset,
      if (value.entry.selectionEnd != null)
        'selectionEnd': value.entry.selectionEnd,
      'updatedAt': value.entry.updatedAt.toUtc().toIso8601String(),
      // own считается по сырому id сессии на сервере; клиент получает только
      // флаг и fingerprint для ключа, поэтому подделать «свой» курсор нельзя.
      'own': value.entry.sessionId == currentSessionId,
    },
  ),
  SseDraftPresenceLeft value => (
    'draftPresenceLeft',
    {
      'chatId': value.chatId,
      'sessionId': ApiAccessLog.fingerprint(value.sessionId),
    },
  ),
  SseDevicePaired value => (
    'devicePaired',
    {
      'pairingId': value.pairingId,
      'deviceId': value.deviceId,
      'deviceName': value.deviceName,
      'trustedAt': value.trustedAt.toUtc().toIso8601String(),
    },
  ),
  SseCompanionEvent value => (value.name, value.data),
  SseGuestHandoffEvent value => (value.name, value.data),
  SseDeviceRequestEvent value => switch (value.name) {
    'deviceRequested' => ('deviceRequested', value.data),
    'deviceRequestResolved' => ('deviceRequestResolved', value.data),
    final name => (name, value.data),
  },
  SseHandoffEvent value => (
    value.name,
    value.name == 'handoffAccepted'
        ? {
            ...value.data,
            // Признаки считаются для конкретного соединения: событие одно на
            // всех, а целевой экран у каждого свой.
            'byCurrentSession':
                value.data['toSessionId'] == currentSessionFingerprint,
            // Снимать передачу может только участник: источник или владелец.
            'canRelease':
                value.data['toSessionId'] == currentSessionFingerprint ||
                value.data['fromSessionId'] == currentSessionFingerprint,
          }
        : value.data,
  ),
  SseRunClaimChanged value => (
    'runClaimChanged',
    {
      'chatId': value.chatId,
      'runId': value.runId,
      'reason': value.reason,
      'claim': value.claim.toJson(
        ownedByCurrent: ownedBySession(
          value.claim.owner,
          currentSessionFingerprint,
        ),
        requestedByCurrent: requestedBySession(
          value.claim.requests,
          currentSessionFingerprint,
        ),
      ),
    },
  ),
  _ => ('unknown', {'type': event.runtimeType.toString()}),
};

final class SseChatChanged {
  const SseChatChanged(this.chatId);

  final String chatId;
}

/// Чат удалён. Отдельный тип, а не признак в `SseChatChanged`: клиент не должен
/// перечитывать запись, которой уже нет, и показывать бесконечную загрузку.
final class SseChatDeleted {
  const SseChatDeleted(this.chatId);

  final String chatId;
}

/// Курсор прочтения сдвинулся. Событие несёт готовый счётчик, чтобы окна
/// могли обновить бейдж, не дожидаясь перечитывания списка.
final class SseChatReadChanged {
  const SseChatReadChanged(
    this.chatId, {
    required this.lastReadSeq,
    required this.lastMessageSeq,
    required this.unreadCount,
    required this.readRevision,
  });

  final String chatId;
  final int lastReadSeq;
  final int lastMessageSeq;
  final int unreadCount;
  final int readRevision;
}

/// Снимок присутствия вместе с событием: окнам не нужен отдельный GET.
///
/// `current` выставляется при отправке конкретному соединению, потому что
/// одно и то же событие получают все клиенты, а «текущая» сессия у каждого
/// своя.
final class SseClientSessionsChanged {
  const SseClientSessionsChanged(
    this.sessions,
    this.revision,
    this.devices, {
    required this.trustRequired,
    required this.trustRevision,
    required this.trustDegraded,
    required this.recoveryKeySet,
    required this.canPairCurrentDevice,
    this.controlDeviceKey,
  });

  final List<Map<String, Object?>> sessions;
  final int revision;
  final List<Map<String, Object?>> devices;

  /// Выбранное вручную основное устройство или null.
  final String? controlDeviceKey;
  final bool trustRequired;
  final int trustRevision;
  final bool trustDegraded;
  final bool recoveryKeySet;

  /// Доступность самопарения по fingerprint сессии.
  ///
  /// Событие одно на всех, а возможность зависит от того, можно ли ещё
  /// поставить первый ключ: только до включения требования.
  final Map<String, bool> canPairCurrentDevice;
}

final class SseStateChanged {
  const SseStateChanged(this.area);

  final String area;
}

/// Журнал undo изменился.
///
/// Событие несёт весь короткий список, а не один id: окно на другом
/// устройстве должно одновременно убрать отменённое действие и не показать
/// уже истёкшее. Размер журнала ограничен окном, поэтому снимок дешёвый.
final class SseUndoChanged {
  const SseUndoChanged(this.actions);

  final List<ActionUndo> actions;
}

/// Одноразовый код успешно погашен.
///
/// Событие нужно устройству, которое показало код: оно меняет диалог на
/// «устройство сопряжено», не дожидаясь закрытия окна.
final class SseDevicePaired {
  const SseDevicePaired({
    required this.pairingId,
    required this.deviceId,
    required this.deviceName,
    required this.trustedAt,
  });

  final String pairingId;
  final String deviceId;
  final String deviceName;
  final DateTime trustedAt;
}

/// Событие окна загрузки с телефона.
///
/// Доставляется только представлению, которое открыло окно: остальные окна
/// не должны показывать чужой QR или чужой прогресс.
final class SseCompanionEvent {
  const SseCompanionEvent({
    required this.name,
    required this.chatId,
    required this.targetSessionId,
    required this.data,
  });

  final String name;
  final String chatId;
  final String targetSessionId;
  final Map<String, Object?> data;
}

/// Событие гостевой ссылки на чат.
///
/// Доставляется только представлению, которое открыло QR: остальные окна не
/// должны знать, что пользователь показывает чат на чужом экране.
final class SseGuestHandoffEvent {
  const SseGuestHandoffEvent({
    required this.name,
    required this.chatId,
    required this.targetSessionId,
    required this.data,
  });

  final String name;
  final String chatId;
  final String targetSessionId;
  final Map<String, Object?> data;
}

/// Итог изменения черновика компаньоном.
final class SseCompanionDraftMutation {
  const SseCompanionDraftMutation({
    required this.revision,
    required this.attachments,
  });

  final int revision;
  final int attachments;
}

/// Внутреннее событие handoff.
///
/// Данные уже собраны в JSON: сервер различает снимок и событие только
/// адресацией, а клиенту нужны одни и те же поля. [targetSessionId] — сырой
/// id представления; в SSE он не попадает, по нему только фильтруется доставка.
final class SseHandoffEvent {
  const SseHandoffEvent({
    required this.name,
    required this.chatId,
    required this.data,
    this.targetSessionId,
  });

  final String name;
  final String chatId;
  final Map<String, Object?> data;
  final String? targetSessionId;
}

/// Запрос агента к конкретному устройству.
///
/// В отличие от handoff адресован не представлению, а устройству: карточку
/// может показать любое его окно, и reload не должен терять запрос. Поэтому
/// доставка сравнивает ключ устройства, а не `sessionId`.
final class SseDeviceRequestEvent {
  const SseDeviceRequestEvent({
    required this.name,
    required this.requestId,
    required this.targetDeviceKey,
    required this.data,
    this.chatId,
  });

  final String name;
  final String requestId;
  final String targetDeviceKey;
  final Map<String, Object?> data;
  final String? chatId;
}

/// Запуск изменился, вместе с текущим lease терминала.
///
/// Событие собирается в момент отправки, а не в модели агента: lease живёт в
/// сервере, и агент о нём не знает.
final class SseRunChanged {
  const SseRunChanged(this.chatId, this.run, this.claim);

  final String chatId;
  final ToolRun run;
  final RunControlState? claim;
}

/// Терминал запуска сменил владельца, получил запрос или освободился.
///
/// [claim] собран без текущего соединения. При отправке сервер добавляет
/// признаки «мой экран», потому что одно событие получают все окна.
///
/// Событие лёгкое и приходит всем экранам: запрос на подписку к тяжёлым
/// событиям чата мог ещё не дойти, а экран с устаревшей подписью
/// «Управление на …» показал бы ввод там, где сервер его уже отклоняет.
final class SseRunClaimChanged {
  const SseRunClaimChanged({
    required this.chatId,
    required this.runId,
    required this.claim,
    required this.reason,
  });

  final String chatId;
  final String runId;
  final RunControlState claim;
  final String reason;
}

final class SseDraftChanged {
  const SseDraftChanged(this.chatId, this.revision);
  final String chatId;
  final int revision;
}

/// Текст общего черновика слился с новыми символами.
///
/// Событие несёт полное состояние, а не дельту: состояние черновика мало, а
/// полный снимок делает повтор и пропущенный кадр безопасными. Клиент может
/// применить его поверх своего документа без проверки ревизии.
final class SseDraftCrdtChanged {
  const SseDraftCrdtChanged({
    required this.chatId,
    required this.revision,
    required this.draftRevision,
    required this.state,
  });

  final String chatId;
  final int revision;

  /// Ревизия материализованного текста, с которой пришло состояние.
  ///
  /// Клиенту она нужна для следующего сохранения вложений: иначе правка
  /// текста на другом экране выглядела бы конфликтом вложений.
  final int draftRevision;

  final DraftCrdtState state;
}

/// Курсор другого окна сдвинулся.
final class SseDraftPresenceChanged {
  const SseDraftPresenceChanged(this.entry);

  final DraftPresenceEntry entry;
}

/// Окно больше не показывает черновик.
final class SseDraftPresenceLeft {
  const SseDraftPresenceLeft({required this.chatId, required this.sessionId});

  final String chatId;
  final String sessionId;
}

/// Наступил срок «напомнить позже». Отдельный тип, потому что поток сервиса
/// внимания отдаёт только id чата, а SSE нужно и имя события, и фильтр по
/// открытому чату.
final class SseAttentionDue {
  const SseAttentionDue(this.chatId);

  final String chatId;
}

/// Дайджест после окончания общей паузы уведомлений.
///
/// Отдельный тип, а не часть снимка входящих: снимок уже показывает снятую
/// паузу, а это событие объясняет, что накопилось, и позволяет показать одно
/// уведомление вместо пачки запоздавших.
final class SseNotificationDigestDue {
  const SseNotificationDigestDue(this.digest);

  final AttentionDigest digest;
}

/// Накопленная дельта ответа до ближайшего flush.
final class SsePendingDelta {
  SsePendingDelta(this.seq, this.event, this.chatId, this.reset, this.text);

  /// Номер первой дельты пачки: по нему клиент продолжит журнал после обрыва.
  final int seq;

  /// Имя SSE-события: `textDelta` или `reasoningDelta`.
  final String event;
  final String chatId;
  final bool reset;
  final StringBuffer text;
}
