// Контракт живёт в отдельной библиотеке: его читают тест и harness, поэтому
// публичные типы здесь намеренны.
// ignore_for_file: avoid-top-level-members-in-tests

import 'package:pw_agent/agent/state/shared_state.dart';

/// Контракт синхронизации одного изменяющего HTTP-маршрута.
///
/// [signal] — строка с префиксом:
///
/// - `area:<area>` — маршрут меняет общий ресурс и обязан привести к
///   `stateAreaChanged` с этой областью;
/// - `event:<name>` — маршрут обязан привести к конкретному SSE-событию;
/// - `session` — меняется присутствие или реестр устройств;
/// - `addressed:<name>` — адресное событие конкретному представлению;
/// - `stream:<name>` — отдельный поток, не общий SSE;
/// - `local:<причина>` — маршрут меняет только состояние вызывающего экрана
///   или выполняет служебное действие без общего состояния.
///
/// Строка, а не enum, выбрана намеренно: контракт читается как таблица, а
/// тест разбирает префикс и проверяет, что имя есть в соответствующем
/// реестре. Новый тип сигнала не может появиться незаметно.
final class MutatingRouteContract {
  const MutatingRouteContract(
    this.method,
    this.path,
    this.signal, {
    required this.handler,
    this.note = '',
  });

  final String method;
  final String path;
  final String signal;

  /// Имя обработчика в `ApiServer`. По нему статический тест ловит новый
  /// изменяющий маршрут, даже если его забыли добавить в документацию.
  final String handler;

  /// Почему маршрут не публикует общее событие или какое событие допустимо
  /// вместо ожидаемого.
  final String note;

  String get key => '$method $path';
}

/// Контракт одного SSE-события.
final class SseEventContract {
  const SseEventContract(
    this.name, {
    required this.source,
    this.clientHandled = true,
    this.note = '',
  });

  final String name;

  /// Где событие собирается: имя обработчика или доменного источника.
  final String source;

  /// Разбирает ли событие удалённый клиент.
  ///
  /// false допустимо только с объяснением в [note]: контракт фиксирует
  /// известный разрыв, а не молча разрешает новый.
  final bool clientHandled;

  final String note;
}

/// Контракт общего ресурса: чем его перечитать и что защищает от гонок.
final class SharedResourceContract {
  const SharedResourceContract(
    this.resource, {
    required this.snapshot,
    required this.revision,
    this.note = '',
  });

  final SharedResource resource;

  /// Маршрут или маршруты, которыми окно перечитывает ресурс.
  final String snapshot;

  /// Поле ревизии, если оно есть. null — ресурс защищён иначе.
  final String? revision;

  final String note;
}

/// Все SSE-события основного потока и отдельного потока терминала.
///
/// `reset` — служебное событие без `id:`. `terminalOutput` и `terminalClosed`
/// идут не в общий SSE, а в поток терминала запуска, поэтому проверяются
/// отдельно от сериализатора `_event`.
const sseEvents = <SseEventContract>[
  SseEventContract('reset', source: '_events', note: 'служебное, без id и seq'),
  SseEventContract('turnStarted', source: 'AgentTurnStarted'),
  SseEventContract('turnFinished', source: 'AgentTurnFinished'),
  SseEventContract('pauseChanged', source: 'AgentPauseChanged'),
  SseEventContract('messageAdded', source: 'AgentMessageAdded'),
  SseEventContract('textDelta', source: 'AgentTextDelta'),
  SseEventContract('reasoningDelta', source: 'AgentReasoningDelta'),
  SseEventContract('turnSnapshot', source: 'AgentTurnSnapshot'),
  SseEventContract('runChanged', source: 'AgentRunChanged/_RunChanged'),
  SseEventContract('runClaimChanged', source: '_RunClaimChanged'),
  SseEventContract('queueChanged', source: 'AgentQueueChanged'),
  SseEventContract('failure', source: 'AgentFailureRaised'),
  SseEventContract('trustNeeded', source: 'AgentTrustNeeded'),
  SseEventContract('usage', source: 'AgentUsageUpdated'),
  SseEventContract('stateChanged', source: 'AgentStateChanged'),
  SseEventContract('chatChanged', source: '_ChatChanged'),
  SseEventContract('chatDeleted', source: '_ChatDeleted/AgentChatDeleted'),
  SseEventContract('chatReadChanged', source: '_ChatReadChanged'),
  SseEventContract('stateAreaChanged', source: '_StateChanged'),
  SseEventContract('draftChanged', source: '_DraftChanged'),
  SseEventContract('draftCrdtChanged', source: '_DraftCrdtChanged'),
  SseEventContract('draftPresenceChanged', source: '_DraftPresenceChanged'),
  SseEventContract('draftPresenceLeft', source: '_DraftPresenceLeft'),
  SseEventContract('approval', source: 'ApprovalRequest'),
  SseEventContract('approvalResolved', source: 'ApprovalResolved'),
  SseEventContract('approvalDraftChanged', source: 'InteractionDraftChange'),
  SseEventContract('question', source: 'UserQuestion'),
  SseEventContract('questionResolved', source: 'QuestionResolved'),
  SseEventContract('questionDraftChanged', source: 'InteractionDraftChange'),
  SseEventContract('editFileChanges', source: 'EditFileChangesRequest'),
  SseEventContract(
    'editFileChangesResolved',
    source: 'EditFileChangesResolved',
  ),
  SseEventContract('agentOverviewChanged', source: 'AgentOverview'),
  SseEventContract('chatStatusChanged', source: 'AttentionSnapshot'),
  SseEventContract('attentionDue', source: '_AttentionDue'),
  SseEventContract('notificationDigestDue', source: '_NotificationDigestDue'),
  SseEventContract('clientSessionsChanged', source: '_ClientSessionsChanged'),
  SseEventContract('devicePaired', source: '_DevicePaired'),
  SseEventContract('deviceRequested', source: '_DeviceRequestEvent'),
  SseEventContract('deviceRequestResolved', source: '_DeviceRequestEvent'),
  SseEventContract('handoffRequested', source: '_HandoffEvent'),
  SseEventContract('handoffAccepted', source: '_HandoffEvent'),
  SseEventContract('handoffDeclined', source: '_HandoffEvent'),
  SseEventContract('handoffCancelled', source: '_HandoffEvent'),
  SseEventContract('handoffEnded', source: '_HandoffEvent'),
  SseEventContract(
    'companionUploadReceived',
    source: '_CompanionEvent',
    note:
        'Адресное событие окна загрузки: диалог подтверждает, в какой чат '
        'попал материал, даже если этот чат не открыт.',
  ),
  SseEventContract('companionGrantClosed', source: '_CompanionEvent'),
  SseEventContract('guestHandoffApproved', source: '_GuestHandoffEvent'),
  SseEventContract('guestHandoffClosed', source: '_GuestHandoffEvent'),
  SseEventContract('modelRuntime', source: 'ModelRuntimeState'),
  SseEventContract('localModels', source: 'LocalModelsState'),
  SseEventContract('undoChanged', source: '_UndoChanged'),
  SseEventContract('terminalOutput', source: 'terminal stream'),
  SseEventContract('terminalClosed', source: 'terminal stream'),
];

/// Матрица общих ресурсов.
const sharedResources = <SharedResourceContract>[
  SharedResourceContract(
    SharedResource.hosts,
    snapshot: 'GET /api/v1/hosts',
    revision: 'host.revision',
  ),
  SharedResourceContract(
    SharedResource.chats,
    snapshot: 'GET /api/v1/chats и GET /api/v1/chats/{id}',
    revision: 'chat.revision, queueRevision, draftRevision, readRevision',
    note:
        'У разных частей чата свои ревизии: очередь, черновик, правки и '
        'прочтение не должны блокировать друг друга.',
  ),
  SharedResourceContract(
    SharedResource.projects,
    snapshot:
        'GET /api/v1/projects, /projects/counts, /policy-profiles, '
        '/projects/{id}/chats, memory и skills',
    revision: 'project.revision, policyProfile.revision',
  ),
  SharedResourceContract(
    SharedResource.settings,
    snapshot: 'GET /api/v1/settings и GET /api/v1/providers',
    revision: null,
    note:
        'Настройки пишутся по ключу и защищены журналом undo, а не общей '
        'ревизией: иначе два окна не смогли бы менять разные ключи.',
  ),
  SharedResourceContract(
    SharedResource.models,
    snapshot: 'GET /api/v1/models, /models/runtime и /models/files',
    revision: null,
    note:
        'Каталог обновляется по syncedAt и отдельному modelRuntime; '
        'загрузка модели не переписывает настройки.',
  ),
  SharedResourceContract(
    SharedResource.mcp,
    snapshot: 'GET /api/v1/mcp',
    revision: 'mcpServer.revision',
    note: 'Ревизия есть у каждого сервера, а не у общего списка.',
  ),
  SharedResourceContract(
    SharedResource.plugins,
    snapshot: 'GET /api/v1/plugins',
    revision: 'pluginSnapshot.revision',
  ),
  SharedResourceContract(
    SharedResource.push,
    snapshot: 'GET /api/v1/push и GET /api/v1/client/devices/{id}/push',
    revision: 'pushSettings.revision, devicePush.revision',
  ),
  SharedResourceContract(
    SharedResource.data,
    snapshot: 'GET /api/v1/data/usage',
    revision: null,
    note:
        'Сводка данных не редактируется: это снимок, а очистка и сброс '
        'публикуют stateAreaChanged и отдельные chatDeleted.',
  ),
];

/// Все изменяющие маршруты публичного API.
///
/// Список — контракт, а не пересказ кода: тест сверяет его с документацией и
/// с обработчиками `ApiServer`. Если маршрут меняет общее состояние, у него
/// должен быть `area:`, `event:`, `session`, `addressed:` или `stream:`.
const mutatingRoutes = <MutatingRouteContract>[
  // Клиентские сессии и устройства.
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handshake',
    'session',
    handler: '_handshake',
    note: 'Новое представление появляется в clientSessionsChanged.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/session',
    'session',
    handler: '_heartbeat',
    note: 'Изменение присутствия публикует снимок сессий.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/capabilities',
    'session',
    handler: '_updateCapabilities',
    note: 'Новый манифест приходит в clientSessionsChanged и реестр устройств.',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/session',
    'session',
    handler: '_deleteSession',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/sessions/{id}',
    'session',
    handler: '_deleteOtherSession',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handoff',
    'addressed:handoffRequested',
    handler: '_requestHandoff',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handoff/{id}/accept',
    'event:handoffAccepted',
    handler: '_acceptHandoff',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handoff/{id}/decline',
    'event:handoffDeclined',
    handler: '_declineHandoff',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/handoff/{id}',
    'event:handoffCancelled',
    handler: '_cancelHandoff',
    note: 'Принятая передача снимается событием handoffEnded.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/device-requests',
    'addressed:deviceRequested',
    handler: '_createDeviceRequest',
    note: 'Запрос адресован устройству и ждёт решения пользователя.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/device-requests/{id}/accept',
    'addressed:deviceRequestResolved',
    handler: '_acceptDeviceRequest',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/device-requests/{id}/decline',
    'addressed:deviceRequestResolved',
    handler: '_declineDeviceRequest',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/client/devices/{id}',
    'session',
    handler: '_renameClientDevice',
    note: 'Имя устройства приходит в clientSessionsChanged.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/devices/{id}/approval-policy',
    'session',
    handler: '_setApprovalPolicy',
    note: 'Политика приходит в снимке устройств и clientSessionsChanged.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/devices/{id}/control',
    'session',
    handler: '_takeControl',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/devices/{id}/control',
    'session',
    handler: '_releaseControl',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/devices/trust',
    'session',
    handler: '_setTrustRequired',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/devices/self/pair',
    'session',
    handler: '_pairCurrentDevice',
    note: 'Сопряжённость представления видна в снимке присутствия.',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/devices/{id}/trust',
    'session',
    handler: '_revokeDeviceTrust',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/trust/recover',
    'session',
    handler: '_recoverTrust',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/devices/{id}/sessions',
    'session',
    handler: '_deleteClientDeviceSessions',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/pairing/start',
    'local:код показывается только открывшему окно',
    handler: '_startPairing',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/pairing/claim',
    'event:devicePaired',
    handler: '_claimPairing',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/pairing/{id}',
    'local:окно сопряжения закрывается для своего экрана',
    handler: '_cancelPairing',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/companion/grants',
    'local:QR и секрет видит только открывший окно',
    handler: '_startCompanionGrant',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/companion/grants/{id}',
    'addressed:companionGrantClosed',
    handler: '_revokeCompanionGrant',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handoff/guest',
    'local:QR и код видит только открывший окно',
    handler: '_startGuestHandoff',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/handoff/guest/{id}/confirm',
    'addressed:guestHandoffApproved',
    handler: '_confirmGuestHandoff',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/handoff/guest/{id}',
    'addressed:guestHandoffClosed',
    handler: '_revokeGuestHandoff',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/companion/claim',
    'local:секрет окна проверяет страница телефона',
    handler: '_routeCompanion',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/companion/upload',
    'event:draftChanged',
    handler: '_companionUpload',
    note: 'Окну загрузки дополнительно уходит companionUploadReceived.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/companion/text',
    'event:draftChanged',
    handler: '_companionText',
    note: 'Окну загрузки дополнительно уходит companionUploadReceived.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/companion/deposit',
    'event:draftChanged',
    handler: '_companionDeposit',
    note: 'Контекст с телефона кладётся в выбранный чат цитатой.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/companion/complete',
    'addressed:companionGrantClosed',
    handler: '_companionComplete',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/handoff/claim',
    'local:гостевой экран получает capability опросом',
    handler: '_claimGuestHandoff',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/handoff/status',
    'local:гостевой экран опрашивает статус',
    handler: '_guestHandoffStatus',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/handoff/approvals/{id}',
    'event:approvalResolved',
    handler: '_guestApproval',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/devices/{id}/push',
    'area:push',
    handler: '_routeDevicePush',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/client/devices/{id}/push',
    'area:push',
    handler: '_routeDevicePush',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/devices/{id}/push',
    'area:push',
    handler: '_routeDevicePush',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/client/devices/{id}/push/test',
    'local:тест уходит только этому устройству',
    handler: '_testDevicePush',
  ),

  // Хосты.
  MutatingRouteContract(
    'PUT',
    '/api/v1/hosts/{id}',
    'area:hosts',
    handler: '_saveHost',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/hosts/{id}',
    'area:hosts',
    handler: '_json',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/hosts/{id}/test',
    'local:проверка обновляет только снимок хоста',
    handler: '_testHost',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/hosts/{id}/trust',
    'area:hosts',
    handler: '_trustHost',
  ),

  // Чаты.
  MutatingRouteContract(
    'POST',
    '/api/v1/chats',
    'area:chats',
    handler: '_createChat',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}',
    'event:chatChanged',
    handler: '_saveChat',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/chats/{id}',
    'event:chatChanged',
    handler: '_renameChat',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}',
    'event:chatDeleted',
    handler: '_routeChats',
    note:
        'Каждый удалённый чат, включая субагентов, получает chatDeleted; '
        'список дополнительно перечитывает stateAreaChanged(chats).',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/host-handoff',
    'event:chatChanged',
    handler: '_hostHandoff',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/presence',
    'local:регистрация карточек не меняет общий чат',
    handler: '_routeChats',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/turn',
    'event:turnStarted',
    handler: '_continueTurn',
    note: 'Продолжение хода приходит turnStarted или turnFinished.',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/turn',
    'event:turnFinished',
    handler: '_routeChats',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/turn/pause',
    'event:pauseChanged',
    handler: '_pauseTurn',
    note: 'Завершение шага приходит turnFinished с end=paused.',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/turn/recovery',
    'event:turnSnapshot',
    handler: '_routeChats',
    note:
        'Отказ от прерванного хода снимает recovery в turnSnapshot и '
        'закрывает незавершённые вызовы.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/forks',
    'area:chats',
    handler: '_forkChat',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/side-chats',
    'event:chatChanged',
    handler: '_createSideChat',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/regenerations',
    'event:turnStarted',
    handler: '_regenerate',
    note:
        'Перегенерация запускает ход; при accepted=false и отсутствии '
        'сообщения события нет. Обрезанная лента приходит messageAdded.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/compactions',
    'event:stateChanged',
    handler: '_compact',
    note:
        'Сжатие меняет снимок шага и присылает usage подписчикам чата; '
        'chatChanged здесь не публикуется.',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/chats/{id}/messages/{messageId}',
    'event:chatChanged',
    handler: '_editMessage',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/messages/{messageId}/following',
    'event:chatChanged',
    handler: '_deleteFollowing',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/draft',
    'event:draftChanged',
    handler: '_saveDraft',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/draft/crdt',
    'event:draftCrdtChanged',
    handler: '_saveDraftCrdt',
    note: 'При изменении видимого текста публикуется и draftChanged.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/draft/presence',
    'event:draftPresenceChanged',
    handler: '_saveDraftPresence',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/draft/presence',
    'event:draftPresenceLeft',
    handler: '_deleteDraftPresence',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/message-edits',
    'event:draftChanged',
    handler: '_saveMessageEdits',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/read',
    'event:chatReadChanged',
    handler: '_markChatRead',
    note: 'Перед chatReadChanged публикуется stateAreaChanged(chats).',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/chats/{id}/budget',
    'area:settings',
    handler: '_saveBudget',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/chats/{id}/queue/{itemId}',
    'event:queueChanged',
    handler: '_promoteQueued',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/queue/{itemId}',
    'event:queueChanged',
    handler: '_removeQueued',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/messages',
    'event:messageAdded',
    handler: '_send',
    note: 'Список чатов дополнительно получает stateAreaChanged(chats).',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/runs/{runId}/claim',
    'event:runClaimChanged',
    handler: '_claimRunTerminal',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/chats/{id}/runs/{runId}/claim',
    'event:runClaimChanged',
    handler: '_releaseRunTerminal',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/runs/{runId}/terminal/input',
    'stream:terminalOutput',
    handler: '_runTerminalInput',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/chats/{id}/runs/{runId}/terminal/resize',
    'stream:terminalOutput',
    handler: '_runTerminalResize',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/actions/{id}/undo',
    'event:undoChanged',
    handler: '_routeActions',
    note: 'Отмена возвращает чат, очередь, входящие или настройки.',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/attention/{chatId}/snooze',
    'event:chatStatusChanged',
    handler: '_routeAttention',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/attention/{chatId}/snooze',
    'event:chatStatusChanged',
    handler: '_routeAttention',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/attention/pause',
    'event:chatStatusChanged',
    handler: '_routeAttention',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/attention/pause',
    'event:chatStatusChanged',
    handler: '_routeAttention',
    note: 'Ручное снятие паузы не отправляет notificationDigestDue.',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/attention/{chatId}',
    'event:chatStatusChanged',
    handler: '_routeAttention',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/approvals/{id}/decision',
    'event:approvalResolved',
    handler: '_approval',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/approvals/{id}/draft',
    'event:approvalDraftChanged',
    handler: '_cardDraft',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/questions/{id}/answer',
    'event:questionResolved',
    handler: '_answer',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/questions/{id}/draft',
    'event:questionDraftChanged',
    handler: '_cardDraft',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/edit-file-changes/{id}/decision',
    'event:editFileChangesResolved',
    handler: '_editFileChanges',
  ),

  // Push.
  MutatingRouteContract(
    'PUT',
    '/api/v1/push',
    'area:push',
    handler: '_savePushSettings',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/push/test',
    'local:тестовое уведомление не меняет состояние',
    handler: '_testPush',
  ),

  // Настройки и провайдеры.
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/{key}',
    'area:settings',
    handler: '_saveSetting',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings',
    'area:settings',
    handler: '_writeSettings',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/pinned',
    'area:settings',
    handler: '_savePinned',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/steps',
    'area:settings',
    handler: '_saveSteps',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/limits',
    'area:settings',
    handler: '_saveLimits',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/denylist',
    'area:settings',
    handler: '_saveDenylist',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/settings/security-profile',
    'area:settings',
    handler: '_saveSecurityProfile',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/providers/{id}/key',
    'area:settings',
    handler: '_saveProviderApiKey',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/providers/{id}/key',
    'area:settings',
    handler: '_json',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/providers/{id}',
    'area:settings',
    handler: '_saveProvider',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/providers/{id}/check',
    'local:проверка возвращает статус вызывающему экрану',
    handler: '_checkProvider',
  ),

  // Модели.
  MutatingRouteContract(
    'POST',
    '/api/v1/models/refresh',
    'area:models',
    handler: '_refreshModels',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/remember',
    'area:models',
    handler: '_rememberModels',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/runtime/load',
    'event:modelRuntime',
    handler: '_modelRuntimeAction',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/runtime/unload',
    'event:modelRuntime',
    handler: '_modelRuntimeAction',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/files/install',
    'event:localModels',
    handler: '_installModelFile',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/files/import',
    'event:localModels',
    handler: '_importModelFile',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/files/cancel',
    'event:localModels',
    handler: '_cancelModelFile',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/models/files/clear',
    'event:localModels',
    handler: '_clearModelFiles',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/models/files/auto-unload',
    'event:localModels',
    handler: '_saveModelAutoUnload',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/models/files/{id}',
    'event:localModels',
    handler: '_updateModelFile',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/models/files/{id}',
    'event:localModels',
    handler: '_deleteModelFile',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/hugging-face',
    'local:reads a remote repository; no agent state changes',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/models',
    'local:saved manifest is polled by the speech catalog',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/models/{id}/validate',
    'local:validation state is polled by the speech catalog',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/models/{id}/install',
    'local:speech catalog is polled; only files on the agent change',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/models/{id}/cancel',
    'local:speech catalog is polled; only files on the agent change',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/speech/models/{id}',
    'local:speech catalog is polled; only files on the agent change',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/speech/model',
    'local:speech catalog is polled; selected model is agent-local',
    handler: '_routeSpeech',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/transcribe',
    'local:audio is recognized for the caller and not stored',
    handler: '_speechTranscribe',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/speech/edit',
    'local:the edit is applied to the caller draft and not stored',
    handler: '_speechEdit',
  ),

  // Данные.
  MutatingRouteContract(
    'POST',
    '/api/v1/data/history/clear',
    'area:data',
    handler: '_clearHistory',
    note: 'Каждый удалённый чат дополнительно получает chatDeleted.',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/data/settings/reset',
    'area:data',
    handler: '_resetSettings',
    note: 'Сброс настроек публикует также settings и models.',
  ),

  // Плагины.
  MutatingRouteContract(
    'PUT',
    '/api/v1/plugins/enabled',
    'area:plugins',
    handler: '_setPluginsEnabled',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/plugins/{id}/settings',
    'area:plugins',
    handler: '_savePluginSettings',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/plugins/{id}/secrets/{name}',
    'area:plugins',
    handler: '_savePluginSecret',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/plugins/refresh',
    'area:plugins',
    handler: '_refreshPlugins',
  ),

  // MCP.
  MutatingRouteContract(
    'POST',
    '/api/v1/mcp/ready',
    'area:mcp',
    handler: '_mcpReady',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/mcp/servers/{id}',
    'area:mcp',
    handler: '_saveMcpServer',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/mcp/servers/{id}',
    'area:mcp',
    handler: '_deleteMcpServer',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/mcp/servers/{id}/restart',
    'area:mcp',
    handler: '_restartMcpServer',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/mcp/servers/{id}/tools/refresh',
    'area:mcp',
    handler: '_refreshMcpTools',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/mcp/import',
    'area:mcp',
    handler: '_mcpImport',
  ),

  // Проекты и профили политики.
  MutatingRouteContract(
    'PUT',
    '/api/v1/projects/{id}',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'PATCH',
    '/api/v1/projects/{id}',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/projects/{id}',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/projects/{id}/memory',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/projects/{id}/skills/{name}',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'POST',
    '/api/v1/projects/{id}/trust',
    'area:projects',
    handler: '_routeProjects',
  ),
  MutatingRouteContract(
    'PUT',
    '/api/v1/policy-profiles/{id}',
    'area:projects',
    handler: '_savePolicyProfile',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/policy-profiles/{id}',
    'area:projects',
    handler: '_json',
  ),

  // Подписки и слежение: меняют только своё представление.
  MutatingRouteContract(
    'PUT',
    '/api/v1/client/subscriptions',
    'local:набор тяжёлых событий у каждого экрана свой',
    handler: '_updateChatSubscriptions',
  ),
  MutatingRouteContract(
    'DELETE',
    '/api/v1/client/follow',
    'session',
    handler: '_stopFollowing',
    note: 'Снятие слежения видно в снимке присутствия.',
  ),
];

/// Сколько изменяющих маршрутов в каждом методе-диспетчере `ApiServer`.
///
/// Имя обработчика не различает две ветки одного диспетчера: новый `case` или
/// `if (request.method == ...)` внутри `_routeChats` не меняет набор имён и
/// проходил бы мимо матрицы. Число маршрутов фиксирует такое изменение и
/// требует провести его через матрицу и [DAEMON.md].
const mutatingBranchBudget = <String, int>{
  '_route': 46,
  '_routeActions': 1,
  '_routeAttention': 5,
  '_routeChats': 30,
  '_routeClient': 32,
  '_routeCompanion': 5,
  '_routeDevicePush': 3,
  '_routeGuestHandoff': 3,
  '_routeProjects': 6,
  '_routeSpeech': 9,
};

/// Быстрый поиск по методу и шаблону пути.
MutatingRouteContract? mutatingRoute(String method, String path) {
  for (final route in mutatingRoutes) {
    if (route.method == method && route.path == path) return route;
  }
  return null;
}

/// Ресурс по имени области `stateAreaChanged`.
SharedResourceContract? sharedResourceFor(String area) {
  for (final contract in sharedResources) {
    if (contract.resource.area == area) return contract;
  }
  return null;
}

/// Событие по имени.
SseEventContract? sseEventFor(String name) {
  for (final event in sseEvents) {
    if (event.name == name) return event;
  }
  return null;
}
