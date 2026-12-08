import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/domain/search.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/sse_replay.dart';
import 'package:pw_server/src/api/support/attention_support.dart';
import 'package:pw_server/src/api/support/chat_support.dart';
import 'package:pw_server/src/api/support/companion_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';
import 'package:pw_server/src/api/support/run_control_support.dart';

/// Чаты, очередь, карточки подтверждения и поток SSE одного чата.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class ChatRoutes {
  ChatRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> search(HttpRequest request) async {
    final text = request.uri.queryParameters['q']?.trim() ?? '';
    if (text.isEmpty) {
      return kernel.kJson(request.response, HttpStatus.ok, {'hits': []});
    }
    final scopeName = request.uri.queryParameters['scope'] ?? 'all';
    final scope = SearchScope.values.asNameMap()[scopeName] ?? SearchScope.all;
    final limit =
        (int.tryParse(request.uri.queryParameters['limit'] ?? '') ?? 20).clamp(
          1,
          50,
        );
    final hits = await kernel.kBackend.search(
      SearchQuery(
        text: text,
        scope: scope,
        projectId: request.uri.queryParameters['projectId'],
        chatId: request.uri.queryParameters['chatId'],
        limit: limit,
      ),
    );
    return kernel.kJson(request.response, HttpStatus.ok, {
      'hits': [for (final hit in hits) searchHitJson(hit)],
    });
  }

  Future<void> chats(HttpRequest request) async {
    final chats = await kernel.kBackend.chats();
    kernel.kJson(request.response, HttpStatus.ok, {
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

  Future<void> createChat(HttpRequest request) async {
    // Следящий экран не создаёт новый чат: follow — это наблюдение, а не
    // второй пульт. Проверка нужна здесь, потому что у создания ещё нет id,
    // который получает `kernel.kRequireChatOwner` на изменяющих маршрутах.
    kernel.kRequireNotFollowing(kernel.kRequestSession(request));
    final body = await kernel.kBody(request);
    final chat = await kernel.kBackend.createChat(
      kernel.kString(body, 'hostId'),
    );
    kernel.kJson(
      request.response,
      HttpStatus.created,
      chatJson(
        chat,
        running: kernel.kBackend.runningChatIds.contains(chat.id),
        waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> saveChat(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    await kernel.kBackend.saveChat(chatFromJson(id, body));
    kernel
      ..kScheduleChatChanged(id)
      ..kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> renameChat(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final policy = body['policyMode'] is String
        ? PolicyMode.values.asNameMap()[body['policyMode'] as String]
        : null;
    if (body['policyMode'] != null && policy == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_policy',
        'unknown policy mode',
      );
    }
    final reasoning = body['reasoning'] is String
        ? ReasoningPreference.parse(body['reasoning'] as String?)
        : null;
    final chatApi = kernel.kChatApi;
    if (chatApi != null) {
      await chatApi.chatStore.updateChat(
        id,
        title: body['title'] is String ? body['title'] as String : null,
        model: body['model'] is String ? body['model'] as String : null,
        reasoning: reasoning,
        policyMode: policy,
        workspace: body['workspace'] is String
            ? body['workspace'] as String
            : null,
        workspaceSpecified: body['workspaceSpecified'] == true,
        expectedRevision: kernel.kRevisionOf(body),
      );
    } else {
      // Тестовый backend без ChatApi: сохраняем прежний путь обновления.
      await kernel.kBackend.updateChat(
        id,
        title: body['title'] is String ? body['title'] as String : null,
        model: body['model'] is String ? body['model'] as String : null,
        reasoning: reasoning,
        policyMode: policy,
        workspace: body['workspace'] is String
            ? body['workspace'] as String
            : null,
        workspaceSpecified: body['workspaceSpecified'] == true,
      );
    }
    kernel
      ..kScheduleChatChanged(id)
      ..kJson(request.response, HttpStatus.noContent, {});
  }

  /// Сколько отложенных задач чата ещё не сработало. Клиент спрашивает это
  /// перед форком, чтобы не показывать вопрос впустую.
  Future<void> scheduledTaskCount(HttpRequest request, String chatId) async {
    final count = await kernel.kBackend.pendingScheduledTasks(
      chatId,
      untilMessageId: request.uri.queryParameters['untilMessageId'],
    );
    kernel.kJson(request.response, HttpStatus.ok, {'count': count});
  }

  Future<void> forkChat(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final chat = await kernel.kBackend.forkChat(
      chatId,
      title: body['title'] is String ? body['title'] as String : null,
      untilMessageId: body['untilMessageId'] is String
          ? body['untilMessageId'] as String
          : null,
      copyPendingTasks: body['copyPendingTasks'] == true,
    );
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    kernel.kJson(
      request.response,
      HttpStatus.created,
      chatJson(
        chat,
        running: kernel.kBackend.runningChatIds.contains(chat.id),
        waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> sideChats(HttpRequest request, String chatId) async {
    final chats = await kernel.kRequireSideChatsApi().sideChats(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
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

  Future<void> createSideChat(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final messageId = kernel.kString(body, 'messageId');
    final chat = await kernel.kRequireSideChatsApi().createSideChat(
      chatId,
      messageId: messageId,
      title: body['title'] is String ? body['title'] as String : null,
    );
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId or message $messageId not found',
      );
    }
    kernel.kScheduleChatChanged(chat.id);
    kernel.kJson(
      request.response,
      HttpStatus.created,
      chatJson(
        chat,
        running: kernel.kBackend.runningChatIds.contains(chat.id),
        waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> chat(HttpRequest request, String id) async {
    final chat = await kernel.kBackend.chat(id);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $id not found',
      );
    }
    final messages = await kernel.kBackend.messages(id);
    final runs = await kernel.kBackend.runs(id);
    final approvals = await kernel.kBackend.pendingApprovals(id);
    final questions = await kernel.kBackend.pendingQuestions(id);
    final edits = await kernel.kBackend.pendingEditFileChanges(id);
    final capabilities = kernel.kRequestCapabilities(request);
    final session = kernel.kRequestSession(request);
    final approvalPolicy = kernel.kApprovalPolicyFor(session);
    final encodedChat = chatJson(
      chat,
      running: kernel.kBackend.runningChatIds.contains(chat.id),
      waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
    );
    // Полное состояние CRDT отдаётся только открытому чату: в списке оно
    // раздувало бы ответ на каждый элемент.
    Map<String, Object?>? crdtJson;
    final dynamic store = kernel.kChatApi?.chatStore;
    if (store is DraftCrdtPersistence) {
      final snapshot = await store.loadDraftCrdt(id);
      crdtJson = snapshot.state.toJson();
      encodedChat['draftCrdtRevision'] = snapshot.revision;
      // Черновик и состояние читаются в одной транзакции снимка. Если бы мы
      // оставили `chat.draft` из более раннего чтения, параллельное слияние
      // на другом устройстве дало бы клиенту старый текст или вложения рядом
      // с новой ревизией: он счёл бы состояние чужим или молча перезаписал
      // чужую версию.
      encodedChat['draftRevision'] = snapshot.draftRevision;
      encodedChat['draft'] = draftJson(snapshot.draft);
    }
    kernel.kJson(request.response, HttpStatus.ok, {
      'chat': encodedChat,
      'draftCrdt': ?crdtJson,
      'messages': [for (final message in messages) messageJson(message)],
      'runs': [
        for (final run in runs)
          runJson(run, claim: kernel.kRunClaimJsonFor(run, session)),
      ],
      'approvals': [
        for (final approval in approvals)
          approvalJson(
            approval,
            capabilities: capabilities,
            approvalPolicy: approvalPolicy,
            currentSessionId: session?.id,
          ),
      ],
      'questions': [
        for (final question in questions)
          questionJson(question, currentSessionId: session?.id),
      ],
      'editFileChanges': [for (final edit in edits) editJson(edit)],
    });
  }

  Future<void> chatUsage(HttpRequest request, String chatId) async {
    final settings = kernel.kRequireChatApi().settings;
    final usage = await settings.readDailyUsage(chatId);
    final budget = await settings.readDailyBudget(chatId);
    final compaction = await settings.readCompactionInfo(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'usage': {
        'promptTokens': usage.promptTokens,
        'completionTokens': usage.completionTokens,
        'costUsd': usage.costUsd,
        'requests': usage.requests,
      },
      'budget': budget,
      'compaction': compaction == null
          ? null
          : {
              'at': compaction.at.toUtc().toIso8601String(),
              'reason': compaction.reason,
              'cutoffSeq': compaction.cutoffSeq,
              'summaryChars': compaction.summaryChars,
            },
    });
  }

  Future<void> saveBudget(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final value = body['budget'];
    await kernel.kRequireChatApi().settings.saveDailyBudget(
      chatId,
      value is num ? value.toDouble() : null,
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> project(HttpRequest request, String chatId) async {
    final project = await kernel.kRequireChatApi().projectStore.forChat(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'project': project == null ? null : projectJson(project),
    });
  }

  /// Отдаёт CRDT-состояние текста черновика.
  Future<void> loadDraftCrdt(HttpRequest request, String chatId) async {
    final store = kernel.kRequireDraftCrdt();
    final snapshot = await store.loadDraftCrdt(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'revision': snapshot.revision,
      'draftRevision': snapshot.draftRevision,
      'state': snapshot.state.toJson(),
      'draft': draftJson(snapshot.draft),
    });
  }

  /// Сливает состояние клиента с серверным.
  ///
  /// Конфликта здесь нет по построению: операция коммутативна и
  /// идемпотентна. `409` возможен только от вложений и метаданных, которые
  /// идут отдельным маршрутом.
  Future<void> saveDraftCrdt(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final raw = body['state'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_draft_state',
        'state must be an object',
      );
    }
    final store = kernel.kRequireDraftCrdt();
    final result = await store.mergeDraftCrdt(
      chatId,
      DraftCrdtState.fromJson(raw),
    );
    if (result.stateChanged) kernel.kEmitDraftCrdt(chatId, result);
    // Старые клиенты и список чатов узнают об изменении текста по привычному
    // событию и ревизии. Состояние могло не измениться, а сохранённый текст —
    // разойтись с ним; тогда событие всё равно нужно.
    if (result.textChanged) kernel.kPublishDraft(chatId, result.draftRevision);
    kernel.kJson(request.response, HttpStatus.ok, {
      'revision': result.revision,
      'draftRevision': result.draftRevision,
      'text': result.text,
      'state': result.state.toJson(),
      'stateChanged': result.stateChanged,
      'textChanged': result.textChanged,
      // Подтверждение нужно клиенту, чтобы отличить «слили и сжали историю» от
      // «отклонили устаревшую эпоху»: по одной эпохе в ответе это не видно.
      'accepted': result.accepted,
    });
  }

  /// Публикует позицию каретки этого окна.
  ///
  /// Номер offset не проверяется по тексту: состояние могло измениться между
  /// кадром и запросом. Клиент сам подрезает курсор к длине текста.
  Future<void> saveDraftPresence(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final raw = body['offset'];
    if (raw is! num || !raw.isFinite || raw < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_cursor_offset',
        'offset must be a non-negative number',
      );
    }
    // Существование чата проверяем только на первом курсоре окна: дальше
    // хватит записи в реестре, и каждый сдвиг каретки не читает базу.
    if (!kernel.kDraftPresence.containsChat(chatId) &&
        await kernel.kBackend.chat(chatId) == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final selection = body['selectionEnd'];
    final session = kernel.kRequestSession(request);
    final sessionId = session?.id ?? kernel.kClientName(request);
    final now = DateTime.now().toUtc();
    final updated = kernel.kDraftPresence.update(
      chatId: chatId,
      sessionId: sessionId,
      deviceName: session == null
          ? kernel.kClientName(request)
          : kernel.kDeviceNameFor(session),
      offset: raw.toInt(),
      selectionEnd: selection is num && selection.isFinite
          ? selection.toInt()
          : null,
      now: now,
    );
    if (!kernel.kStateEvents.isClosed) {
      if (updated.isNew) {
        for (final entry in kernel.kDraftPresence.of(chatId, now)) {
          kernel.kStateEvents.add(SseDraftPresenceChanged(entry));
        }
      } else {
        kernel.kStateEvents.add(SseDraftPresenceChanged(updated.entry));
      }
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Убирает курсор окна, например при уходе из чата.
  Future<void> deleteDraftPresence(HttpRequest request, String chatId) {
    final sessionId =
        kernel.kRequestSession(request)?.id ?? kernel.kClientName(request);
    final removed = kernel.kDraftPresence.remove(
      chatId: chatId,
      sessionId: sessionId,
    );
    if (removed != null && !kernel.kStateEvents.isClosed) {
      kernel.kStateEvents.add(
        SseDraftPresenceLeft(chatId: chatId, sessionId: sessionId),
      );
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  Future<void> saveDraft(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final revision = await kernel.kRequireChatApi().chatStore.saveDraft(
      chatId,
      ChatDraft(
        text: body['text'] is String ? body['text'] as String : '',
        attachments: attachments(body['attachments']),
        mentions: mentions(body['mentions']),
      ),
      expectedRevision: kernel.kRevisionOf(body),
    );
    kernel.kPublishDraft(chatId, revision);
    unawaited(kernel.kPublishCurrentCrdt(chatId, draftRevision: revision));
    kernel.kJson(request.response, HttpStatus.ok, {'revision': revision});
  }

  Future<void> saveMessageEdits(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final raw = body['edits'];
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_edits',
        'edits must be an object',
      );
    }
    final edits = <String, ChatDraft>{
      for (final entry in raw.entries)
        '${entry.key}': ChatDraft(
          text: entry.value is Map && entry.value['text'] is String
              ? entry.value['text'] as String
              : '',
          attachments: entry.value is Map
              ? attachments(entry.value['attachments'])
              : const [],
          mentions: entry.value is Map
              ? mentions(entry.value['mentions'])
              : const [],
        ),
    };
    final revision = await kernel.kRequireChatApi().chatStore.saveMessageEdits(
      chatId,
      edits,
      expectedRevision: kernel.kRevisionOf(body),
    );
    kernel
      ..kPublishDraft(chatId, revision)
      ..kJson(request.response, HttpStatus.ok, {'revision': revision});
  }

  /// Двигает общий курсор прочтения чата.
  ///
  /// `seq` — последнее сообщение, которое устройство действительно видело.
  /// Сервер сам ограничивает его последним записанным сообщением и не
  /// двигает курсор назад. `chatReadChanged` нужен остальным окнам: список
  /// чатов уменьшает unread, а позиция прокрутки у каждого устройства своя.
  Future<void> markChatRead(HttpRequest request, String chatId) async {
    // Курсор прочтения общий на чат, а не на экран. Следящий экран показывает
    // чужое внимание и не должен гасить непрочитанное у источника, поэтому
    // отметка прочтения для него запрещена — как и в клиенте.
    kernel.kRequireNotFollowing(kernel.kRequestSession(request));
    final body = await kernel.kBody(request);
    final raw = body['seq'];
    if (raw is! num || !raw.isFinite) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_seq',
        'seq must be a number',
      );
    }
    final seq = raw.toInt();
    if (seq < 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_seq',
        'seq must not be negative',
      );
    }
    final chat = await kernel.kBackend.markChatRead(
      chatId,
      seq: seq,
      expectedRevision: kernel.kExpectedRevisionOf(body),
    );
    kernel.kEmitState(SharedResource.chats.area);
    if (!kernel.kStateEvents.isClosed) {
      kernel.kStateEvents.add(
        SseChatReadChanged(
          chatId,
          lastReadSeq: chat.lastReadSeq,
          lastMessageSeq: chat.lastMessageSeq,
          unreadCount: chat.unreadCount,
          readRevision: chat.readRevision,
        ),
      );
    }
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      chatJson(
        chat,
        running: kernel.kBackend.runningChatIds.contains(chat.id),
        waiting: kernel.kBackend.waitingChatIds.contains(chat.id),
      ),
    );
  }

  Future<void> messages(HttpRequest request, String chatId) async {
    final messages = await kernel.kBackend.messages(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'messages': [for (final message in messages) messageJson(message)],
    });
  }

  Future<void> runs(HttpRequest request, String chatId) async {
    final runs = await kernel.kBackend.runs(chatId);
    final session = kernel.kRequestSession(request);
    kernel.kJson(request.response, HttpStatus.ok, {
      'runs': [
        for (final run in runs)
          runJson(run, claim: kernel.kRunClaimJsonFor(run, session)),
      ],
    });
  }

  /// Снимок текущего lease терминала.
  Future<void> runClaim(HttpRequest request, String chatId, String runId) {
    final session = kernel.kRequireRunSession(request);
    kernel
      ..kRequireRunTerminalCapability(request)
      ..kRequireRunTerminal(chatId, runId);
    final lease = kernel.kRunControls.view(
      runId: runId,
      chatId: chatId,
      kind: RunControlKind.terminal,
    );
    kernel.kJson(request.response, HttpStatus.ok, {
      'claim': kernel.kRunControlState(lease, session).toJson(),
    });
    return Future<void>.value();
  }

  /// Забирает терминал или просит управление у владельца.
  Future<void> claimRunTerminal(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = kernel.kRequireRunSession(request);
    kernel
      ..kRequireRunTerminalCapability(request)
      ..kRequireNotFollowing(session)
      ..kRequireRunTerminal(chatId, runId);
    final body = await kernel.kBody(request);
    final kind = body.containsKey('kind')
        ? RunControlKind.parse(body['kind'])
        : RunControlKind.terminal;
    if (kind != RunControlKind.terminal) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'unsupported run control kind',
      );
    }
    final expected = kernel.kOptionalInt(body, 'expectedGeneration');
    final wantsTransfer = body['request'] == true;
    final result = kernel.kRunControls.claim(
      runId: runId,
      chatId: chatId,
      kind: kind!,
      sessionId: session.id,
      expectedGeneration: expected,
      request: wantsTransfer,
    );
    kernel.kThrowRunControlFailure(result);
    final lease = result.lease!;
    if (result.changed) {
      kernel.kEmitRunClaimChanged(
        lease,
        reason: wantsTransfer && lease.ownerSessionId != session.id
            ? 'requested'
            : 'claimed',
      );
    }
    kernel.kJson(request.response, HttpStatus.ok, {
      'claim': kernel.kRunControlState(lease, session).toJson(),
    });
  }

  /// Освобождает терминал или снимает собственный запрос.
  Future<void> releaseRunTerminal(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = kernel.kRequireRunSession(request);
    kernel
      ..kRequireRunTerminalCapability(request)
      ..kRequireNotFollowing(session)
      ..kRequireRunTerminal(chatId, runId);
    final body = await kernel.kBody(request);
    final expected = kernel.kOptionalInt(body, 'expectedGeneration');
    final handoff = body['handoffToRequester'] == true;
    final result = kernel.kRunControls.release(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: expected,
      handoffToRequester: handoff,
    );
    kernel.kThrowRunControlFailure(result);
    final lease = result.lease!;
    if (result.changed) {
      // Причина объясняет окнам, что произошло. Свободный ресурс — это
      // освобождение; занятый — либо передача ожидающему, либо, если передачу
      // не просили, снятие собственного запроса. Передачу просит только
      // владелец, а запрос снимает только ожидающий.
      kernel.kEmitRunClaimChanged(
        lease,
        reason: lease.ownerSessionId == null
            ? 'released'
            : handoff
            ? 'handoff'
            : 'request_cancelled',
      );
    }
    kernel.kJson(request.response, HttpStatus.ok, {
      'claim': kernel.kRunControlState(lease, session).toJson(),
    });
  }

  /// Ввод в PTY. Сервер принимает его только от владельца lease.
  Future<void> runTerminalInput(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = kernel.kRequireRunSession(request);
    kernel
      ..kRequireRunTerminalCapability(request)
      ..kRequireNotFollowing(session);
    final terminal = kernel.kRequireRunTerminal(chatId, runId);
    final body = await kernel.kBody(request);
    final encoded = kernel.kString(body, 'data');
    Uint8List? decoded;
    try {
      decoded = base64Decode(encoded);
    } on FormatException {
      decoded = null;
    }
    if (decoded == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'field "data" must be base64',
      );
    }
    final bytes = decoded;
    if (bytes.length > ApiKernel.kMaxTerminalInputBytes) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'terminal input is too large',
      );
    }
    final result = kernel.kRunControls.touch(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: kernel.kOptionalInt(body, 'expectedGeneration'),
    );
    kernel.kThrowRunControlFailure(result);
    terminal.write(bytes);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Новый размер PTY. Тот же владелец, что и у ввода.
  Future<void> runTerminalResize(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = kernel.kRequireRunSession(request);
    kernel
      ..kRequireRunTerminalCapability(request)
      ..kRequireNotFollowing(session);
    final terminal = kernel.kRequireRunTerminal(chatId, runId);
    final body = await kernel.kBody(request);
    final columns = kernel.kOptionalInt(body, 'columns')?.clamp(1, 1000);
    final rows = kernel.kOptionalInt(body, 'rows')?.clamp(1, 1000);
    if (columns == null || rows == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_field',
        'expected integer fields "columns" and "rows"',
      );
    }
    final result = kernel.kRunControls.touch(
      runId: runId,
      sessionId: session.id,
      expectedGeneration: kernel.kOptionalInt(body, 'expectedGeneration'),
    );
    kernel.kThrowRunControlFailure(result);
    terminal.resize(columns, rows);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Поток вывода PTY. Читать может любой экран, ввод — только владелец.
  Future<void> runTerminalStream(
    HttpRequest request,
    String chatId,
    String runId,
  ) async {
    final session = kernel.kRequireRunSession(request);
    final terminal = (kernel..kRequireRunTerminalCapability(request))
        .kRequireRunTerminal(chatId, runId);
    final response = request.response
      ..bufferOutput = false
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      )
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
      ..headers.set(HttpHeaders.connectionHeader, 'keep-alive');
    kernel.kClients.add(response);
    kernel.kClientSessions.attach(session.id, response);
    response.write(': connected\n\n');
    await response.flush();

    void writeTerminalEvent(String event, Map<String, Object?> data) {
      try {
        response.write(
          'event: $event\n'
          'data: ${jsonEncode({'runId': runId, ...data})}\n\n',
        );
      } on Object {
        // Клиент уже закрыл поток; отмену сделает `response.done`.
      }
    }

    StreamSubscription<Uint8List>? output;
    Timer? heartbeat;
    var pinging = false;
    Future<void> ping() async {
      if (pinging) return;
      pinging = true;
      try {
        response.write(': ping\n\n');
        await response.flush();
        kernel.kClientSessions.keepAlive(session.id);
      } on Object {
        // Ответ закрыт: окончательную очистку сделает `response.done`.
      } finally {
        pinging = false;
      }
    }

    /// Завершает поток одним `terminalClosed`.
    ///
    /// Ошибка и обычный конец приходят подряд (`cancelOnError` выключен),
    /// поэтому событие пишется только один раз, а ответ закрывается сразу:
    /// иначе клиент, ждавший ошибку, остался бы на пустом потоке с ping.
    var finished = false;
    Future<void> finish({int? exitCode, bool error = false}) async {
      if (finished) return;
      finished = true;
      writeTerminalEvent(
        'terminalClosed',
        error ? {'error': true} : {'exitCode': exitCode},
      );
      try {
        await response.close();
      } on Object {
        // Клиент уже закрыл соединение.
      }
    }

    try {
      output = terminal.attach().listen(
        (bytes) =>
            writeTerminalEvent('terminalOutput', {'data': base64Encode(bytes)}),
        onError: (Object _) => unawaited(finish(error: true)),
        onDone: () async {
          int? exitCode;
          try {
            exitCode = await terminal.exitCode.timeout(
              const Duration(seconds: 2),
            );
          } on Object {
            // Код выхода не обязателен: поток уже закрыт.
          }
          await finish(exitCode: exitCode);
        },
      );
      heartbeat = Timer.periodic(
        ApiKernel.kEventHeartbeat,
        (_) => unawaited(ping()),
      );
      try {
        await response.done;
      } on Object {
        // Клиент закрыл соединение.
      }
    } finally {
      heartbeat?.cancel();
      await output?.cancel();
      kernel.kClients.remove(response);
      kernel.kClientSessions.detach(session.id, response);
    }
  }

  ChatSessionApi session(String chatId) {
    final chat = kernel.kChatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'session API is not available',
      );
    }
    return chat.session(chatId);
  }

  Future<void> sessionInfo(HttpRequest request, String chatId) {
    final chatSession = session(chatId);
    kernel.kJson(request.response, HttpStatus.ok, {
      'isRunning': chatSession.isRunning,
      'queueRevision': chatSession.queueRevision,
      'queue': [for (final item in chatSession.queue) queueJson(item)],
      'paused': chatSession.turnSnapshot.paused,
      'pauseRequested': chatSession.turnSnapshot.pauseRequested,
      'turnSnapshot': turnSnapshotJson(chatSession.turnSnapshot),
    });
    return Future<void>.value();
  }

  Future<void> continueTurn(HttpRequest request, String chatId) async {
    await session(chatId).continueAfterStepLimit();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Просит поставить ход на паузу на границе шага.
  ///
  /// Маршрут не ждёт самого шага: HTTP отвечает сразу, а `turnFinished` с
  /// `end: paused` придёт по SSE. Повторный запрос и пауза без хода безопасны;
  /// `pauseRequested` в ответе показывает, принят ли запрос на самом деле, —
  /// иначе клиент ждал бы паузу, которой не будет.
  Future<void> pauseTurn(HttpRequest request, String chatId) async {
    final origin = kernel.kActionOrigin(request);
    final chatSession = session(chatId);
    await chatSession.pause(origin: origin);
    kernel.kJson(request.response, HttpStatus.accepted, {
      'pauseRequested': chatSession.turnSnapshot.pauseRequested,
      'origin': origin.toJson(),
    });
  }

  Future<void> editMessage(
    HttpRequest request,
    String chatId,
    String messageId,
  ) async {
    final body = await kernel.kBody(request);
    try {
      final accepted = await session(chatId).editUserMessage(
        messageId,
        kernel.kString(body, 'text'),
        attachments: body['attachments'] == null
            ? null
            : await kernel.kResolveCompanionAttachments(
                attachments(body['attachments']),
              ),
        mentions: body['mentions'] == null ? null : mentions(body['mentions']),
      );
      kernel.kJson(request.response, HttpStatus.ok, {'accepted': accepted});
    } on StateError catch (error, stack) {
      Error.throwWithStackTrace(
        AgentApiException(HttpStatus.conflict, 'session_busy', error.message),
        stack,
      );
    }
  }

  Future<void> deleteFollowing(
    HttpRequest request,
    String chatId,
    String messageId,
  ) async {
    await session(chatId).deleteAfter(messageId);
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> regenerate(HttpRequest request, String chatId) async {
    final accepted = await session(chatId).regenerateLast();
    kernel.kJson(request.response, HttpStatus.ok, {'accepted': accepted});
  }

  Future<void> compact(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    await session(chatId).compactNow(force: body['force'] == true);
    kernel.kJson(request.response, HttpStatus.accepted, {});
  }

  Future<void> promoteQueued(
    HttpRequest request,
    String chatId,
    String itemId,
  ) async {
    final body = await kernel.kBody(request);
    if (body['position'] != null && body['position'] != 0) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_position',
        'only position 0 is supported',
      );
    }
    final revision = kernel.kRevisionOf(body);
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'revision_required',
        'expectedRevision is required',
      );
    }
    final applied = await session(chatId)
        .promoteQueued(itemId, expectedRevision: revision);
    if (!applied) throw _queueConflict();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> removeQueued(
    HttpRequest request,
    String chatId,
    String itemId,
  ) async {
    final revision = int.tryParse(
      request.uri.queryParameters['expectedRevision'] ?? '',
    );
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'revision_required',
        'expectedRevision is required',
      );
    }
    // Правка возвращает элемент в поле ввода и не должна попадать в журнал
    // undo: иначе «Отменить» вернуло бы его вторым способом.
    final undoable = request.uri.queryParameters['undoable'] != 'false';
    final item = await session(chatId).takeQueued(
      itemId,
      expectedRevision: revision,
      undoable: undoable,
      origin: kernel.kActionOrigin(request),
    );
    if (item == null) throw _queueConflict();
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Действие с очередью основано на устаревшем снимке.
  ///
  /// Клиент перечитывает очередь и повторяет действие только осознанно:
  /// сервер не подставляет элемент по позиции.
  AgentApiException _queueConflict() => const AgentApiException(
    HttpStatus.conflict,
    'queue_conflict',
    'queue changed; reload the queue',
  );

  Future<void> send(HttpRequest request, String chatId) async {
    final body = await kernel.kBody(request);
    final text = body['text'] is String ? body['text'] as String : '';
    final resolvedAttachments = await kernel.kResolveCompanionAttachments(
      attachments(body['attachments']),
    );
    final clientMessageId = body['clientMessageId'] is String
        ? body['clientMessageId'] as String
        : null;
    await kernel.kBackend.send(
      chatId,
      text,
      sendNow: body['sendNow'] == true,
      kind: switch (body['kind']) {
        'queue' => QueuedPromptKind.queue,
        // Неизвестное и отсутствующее значение — прежнее поведение: старый
        // клиент ставит сообщение в очередь текущего хода.
        _ => QueuedPromptKind.steer,
      },
      attachments: resolvedAttachments,
      mentions: mentions(body['mentions']),
      clientMessageId: clientMessageId,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.accepted, {'ok': true});
  }

  Future<void> approval(HttpRequest request, String id) async {
    // Решение должно приниматься там, где устройство действительно умеет
    // показать карточку. Клиентская проверка не защищает: запрос может прийти
    // из старой сборки или из уведомления, где кнопок уже нет.
    final session = kernel.kRequestSession(request);
    final capabilities = session?.capabilities;
    if (capabilities != null && !capabilities.approvalActions) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'capability_not_supported',
        'this device cannot perform approval actions',
      );
    }
    final body = await kernel.kBody(request);
    final action = switch (kernel.kString(body, 'action')) {
      'allowOnce' => ApprovalAction.allowOnce,
      'allowTurn' => ApprovalAction.allowTurn,
      'allowChat' => ApprovalAction.allowChat,
      'deny' => ApprovalAction.deny,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_action',
        'unknown approval action: $value',
      ),
    };
    // Решение меняет общий чат, поэтому с экрана, которому чат не принадлежит,
    // оно отклоняется так же, как правка сообщения. Исключение — отказ: это
    // остановка, а не изменение, и она должна работать с любого экрана, как и
    // для устройства без права подтверждать.
    if (action != ApprovalAction.deny) {
      kernel.kRequireCardOwner(
        request,
        kernel.kCardChatId(id, SseInteractionCard.approval),
      );
    }
    // Опасное действие подтверждает только устройство с сохранённой
    // политикой `destructive`, а безопасное — устройство не ниже `safe`.
    // `trusted` здесь не участвует: ключ доказывает сопряжение, но не право.
    // Риск берём из живой карточки, а не из тела запроса: иначе клиент мог бы
    // назвать команду безопасной. Отказ разрешён всегда: устройство без права
    // должно уметь остановить опасное действие, а не оставлять карточку
    // висеть.
    if (action != ApprovalAction.deny) {
      // Без реестра риска нельзя решить, хватает ли прав устройству:
      // отсутствие реализации — ошибка конфигурации, а не повод пропустить
      // проверку. Запрос без сессии тоже считается устройством без политики:
      // сервер с обязательной сессией его не пустит, а встраиваемая
      // конфигурация без требования сессии не должна давать право на опасное
      // действие.
      final pending = requireApprovalLookup(kernel.kBackend)
          .pendingApproval(id);
      if (pending != null) {
        final policy = kernel.kApprovalPolicyFor(session);
        final allowed = pending.risk == ApprovalRisk.destructive
            ? policy.allowsDestructiveApprovals
            : policy.allowsApprovals;
        if (!allowed) {
          throw AgentApiException(
            HttpStatus.forbidden,
            'approval_policy_forbidden',
            'the approval policy of this device does not allow '
                '${pending.risk.name} actions',
          );
        }
      }
    }
    await kernel.kBackend.resolveApproval(
      id,
      action,
      reason: body['reason'] is String ? body['reason'] as String : null,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> answer(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final value = body['answer'];
    final answerId = body['answerId'] is String
        ? body['answerId'] as String
        : null;
    // Ключ идемпотентности приходит только из действий уведомлений.
    // Обычный ответ из карточки обходится без него.
    kernel.kRequireCardOwner(
      request,
      kernel.kCardChatId(id, SseInteractionCard.question),
    );
    await kernel.kBackend.answerQuestion(
      id,
      value is String ? value : null,
      answerId: answerId,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Сохраняет черновик ответа на карточку.
  ///
  /// Карточка не принадлежит чату по id, поэтому владелец проверяется по
  /// живой записи брокера. Черновик — часть изменения общего чата: экран,
  /// которому чат передан, не должен писать в чужую карточку. Ответ на
  /// закрытую карточку — `404`, а не молчаливый успех: вызывающий код должен
  /// перестать повторять запрос.
  Future<void> cardDraft(
    HttpRequest request,
    String id,
    SseInteractionCard card,
  ) async {
    final body = await kernel.kBody(request);
    // Отсутствующий текст не считается очисткой черновика: иначе битый запрос
    // молча разослал бы всем экранам пустую версию с новой ревизией.
    final rawText = body['text'];
    if (rawText is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_draft',
        'text must be a string',
      );
    }
    final text = rawText;
    final expectedRevision = kernel.kRevisionOf(body);
    kernel.kRequireCardOwner(request, kernel.kCardChatId(id, card));
    final chat = kernel.kChatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'interaction drafts are not available',
      );
    }
    final session = kernel.kRequestSession(request);
    final author = InteractionDraftAuthor(
      sessionId: session?.id ?? '',
      clientId: session?.clientId ?? '',
      deviceName: session == null ? '' : kernel.kDeviceNameFor(session),
    );
    final draft = switch (card) {
      SseInteractionCard.question => await chat.broker.saveQuestionDraft(
        id,
        text,
        expectedRevision: expectedRevision,
        author: author,
      ),
      SseInteractionCard.approval => await chat.broker.saveApprovalDraft(
        id,
        text,
        expectedRevision: expectedRevision,
        author: author,
      ),
      SseInteractionCard.editFileChanges => throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'file changes have no answer draft',
      ),
    };
    kernel.kJson(request.response, HttpStatus.ok, {
      'draft': interactionDraftJson(draft, currentSessionId: session?.id),
    });
  }

  Future<void> editFileChanges(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final choice = switch (kernel.kString(body, 'choice')) {
      'rollbackAndContinue' => EditFileChangesChoice.rollbackAndContinue,
      'continueWithoutRollback' =>
        EditFileChangesChoice.continueWithoutRollback,
      'cancel' => EditFileChangesChoice.cancel,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_choice',
        'unknown choice: $value',
      ),
    };
    kernel.kRequireCardOwner(
      request,
      kernel.kCardChatId(id, SseInteractionCard.editFileChanges),
    );
    await kernel.kBackend.resolveEditFileChanges(
      id,
      choice,
      origin: kernel.kActionOrigin(request),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// SSE-поток всех событий или одного чата (`?chatId=`).
  ///
  /// Переподключение с `Last-Event-ID` (или `afterSeq`) продолжает журнал
  /// этого окна: сервер отдаёт пропущенные события, а при смене `instanceId`
  /// или устаревшем журнале — `reset` и свежие снимки. Заголовок
  /// `x-sse-replay` сообщает клиенту, что именно произошло, ещё до первого
  /// события в теле: по нему клиент решает, нужно ли перечитывать снимки.
  Future<void> events(HttpRequest request, {String? chatId}) async {
    final response = request.response;
    final sessionId = request.headers.value(ApiKernel.kClientSessionHeader);
    final session = sessionId == null || sessionId.isEmpty
        ? null
        : kernel.kClientSessions.byId(sessionId);
    final filterChatId = chatId ?? request.uri.queryParameters['chatId'];
    if (filterChatId != null &&
        await kernel.kBackend.chat(filterChatId) == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $filterChatId not found',
      );
    }
    final currentSessionFingerprint = sessionId == null || sessionId.isEmpty
        ? null
        : ApiAccessLog.fingerprint(sessionId);
    final currentSession = sessionId == null || sessionId.isEmpty
        ? null
        : kernel.kClientSessions.byId(sessionId);
    final currentDeviceKey = currentSession == null
        ? null
        : ClientSessionRegistry.deviceKeyOf(currentSession);

    /// Тяжёлые события нужны только открытым чатам этого экрана.
    ///
    /// `null` — ограничения нет: старый клиент без подписок или явный
    /// чат-фильтр в URL. Список читается на каждое событие, а не один раз при
    /// подключении: клиент может открыть чат уже после установки SSE.
    Set<String>? subscriptions() {
      if (filterChatId != null) return null;
      if (sessionId == null || sessionId.isEmpty) return null;
      return kernel.kClientSessions.byId(sessionId)?.chatSubscriptions;
    }

    /// Записывает событие в поток с готовым номером.
    ///
    /// Номер приходит из журнала: живое событие и его повтор должны иметь один
    /// `id`. Для событий вне общего потока (снимок шага) номер выдаётся здесь.
    void writeEntry({
      required int seq,
      required String event,
      required Map<String, Object?> data,
    }) {
      final eventId = kernel.kEventIdForSeq(seq);
      try {
        response.write(
          'id: $eventId\n'
          'event: $event\n'
          'data: ${jsonEncode({'eventId': eventId, 'seq': seq, ...data})}\n\n',
        );
      } on Object {
        // DELETE сессии или обрыв клиента уже закрыли ответ. Новые события
        // этому потоку не нужны, но общий поток не должен падать.
      }
    }

    /// Собирает событие под это соединение и записывает его в поток.
    void writeEvent(Object event) {
      // Lease терминала живёт в памяти и не попадает в журнал вместе с
      // запуском. Добавляем его в момент отправки: к этому времени PTY уже
      // открыт, а окно сразу получает кнопку управления.
      var outgoing = event;
      if (outgoing is AgentRunChanged) {
        outgoing = SseRunChanged(
          outgoing.chatId,
          outgoing.run,
          kernel.kRunControlStateForRun(outgoing.run),
        );
      }
      // Манифест читается на каждое событие: capabilities приходят в
      // рукопожатии и могут обновиться вместе с сессией, а поток живёт долго.
      final encoded = sseEvent(
        outgoing,
        currentSessionFingerprint: currentSessionFingerprint,
        currentSessionId: sessionId,
        capabilities: kernel.kRequestCapabilities(request),
        approvalPolicy: kernel.kRequestApprovalPolicy(request),
        supportsUndo: kernel.kSupportsUndo,
      );
      // Номер уже выдан общим журналом. Если события там нет (синтетическое
      // состояние для списка чатов), выдаём новый, чтобы поток оставался
      // монотонным.
      final seq = kernel.kJournal.seqOf(event) ?? kernel.kJournal.nextSeq();
      writeEntry(seq: seq, event: encoded.$1, data: encoded.$2);
    }

    // Дельты одного вида и чата склеиваются на коротком окне. Один токен —
    // одно SSE-сообщение слишком дорого: заголовки события и JSON больше
    // самого текста, а UI всё равно перерисовывается кадрами.
    final pendingDeltas = <String, SsePendingDelta>{};
    Timer? deltaTimer;
    void flushDeltas() {
      deltaTimer?.cancel();
      deltaTimer = null;
      if (pendingDeltas.isEmpty) return;
      final deltas = [...pendingDeltas.values];
      pendingDeltas.clear();
      for (final delta in deltas) {
        // Дельты не журналируются: повтор отдал бы половину текста, а свежий
        // `turnSnapshot` на переподключении даёт целую картину. Номер первой
        // дельты сохраняет порядок относительно остальных событий.
        writeEntry(
          seq: delta.seq,
          event: delta.event,
          data: {
            'chatId': delta.chatId,
            'text': delta.text.toString(),
            'reset': delta.reset,
          },
        );
      }
    }

    void scheduleDeltaFlush() {
      deltaTimer ??= Timer(const Duration(milliseconds: 40), flushDeltas);
    }

    // Сообщение чужого чата не отправляем, но списку чатов нужно знать, что
    // оно появилось. Одно лёгкое событие на всплеск вместо полного текста.
    Timer? chatListTimer;
    void scheduleChatListChanged() {
      chatListTimer ??= Timer(const Duration(milliseconds: 50), () {
        chatListTimer = null;
        // Событие списка получает новый номер. Сначала отдаём накопленные
        // дельты, иначе клиент увидит больший `seq` и отбросит их как повтор.
        flushDeltas();
        writeEvent(SseStateChanged(SharedResource.chats.area));
      });
    }

    /// Обрабатывает одно доменное событие для этого соединения.
    void forward(Object event) {
      if (event case SseHandoffEvent(:final targetSessionId)) {
        // Запрос и его отказ адресованы конкретному представлению. Остальные
        // окна не должны видеть чужой баннер и не должны знать, куда
        // пользователь собирается продолжить работу.
        if (targetSessionId != null && targetSessionId != sessionId) return;
      }
      if (event case SseCompanionEvent(:final targetSessionId)) {
        // Прогресс загрузки с телефона видит только окно, открывшее QR.
        if (targetSessionId != sessionId) return;
      }
      if (event case SseGuestHandoffEvent(:final targetSessionId)) {
        // Состояние гостевой ссылки видит только исходное устройство.
        if (targetSessionId != sessionId) return;
      }
      if (event case SseDeviceRequestEvent(:final targetDeviceKey)) {
        // Запрос адресован устройству, а не вкладке: карточку показывает любое
        // его окно, но не соседняя установка.
        if (targetDeviceKey != currentDeviceKey) return;
      }
      if (!matchesChat(event, filterChatId)) return;
      final subscribed = subscriptions();
      if (event is AgentMessageAdded &&
          subscribed != null &&
          !subscribed.contains(event.chatId)) {
        scheduleChatListChanged();
        return;
      }
      if (subscribed != null && isHeavyChatEvent(event)) {
        final eventChatId = sseEventChatId(event);
        if (eventChatId == null || !subscribed.contains(eventChatId)) return;
      }
      switch (event) {
        case AgentTextDelta():
          final key = 'textDelta:${event.chatId}';
          final current = pendingDeltas[key];
          if (current == null || event.reset) {
            pendingDeltas[key] = SsePendingDelta(
              kernel.kJournal.seqOf(event) ?? kernel.kJournal.nextSeq(),
              'textDelta',
              event.chatId,
              event.reset,
              StringBuffer(event.text),
            );
          } else {
            current.text.write(event.text);
          }
          scheduleDeltaFlush();
          return;
        case AgentReasoningDelta():
          final key = 'reasoningDelta:${event.chatId}';
          final current = pendingDeltas[key];
          if (current == null || event.reset) {
            pendingDeltas[key] = SsePendingDelta(
              kernel.kJournal.seqOf(event) ?? kernel.kJournal.nextSeq(),
              'reasoningDelta',
              event.chatId,
              event.reset,
              StringBuffer(event.text),
            );
          } else {
            current.text.write(event.text);
          }
          scheduleDeltaFlush();
          return;
        default:
          // Всё, что идёт после дельт, должно попасть в поток после них.
          flushDeltas();
          writeEvent(event);
      }
    }

    // Подписку ставим до ответа и до flush: событие, пришедшее во время
    // подготовки журнала, должно попасть в очередь, а не потеряться между
    // снимком журнала и живым потоком. До окончания подготовки события
    // копятся в [pendingEvents] и разбираются после повтора.
    final pendingEvents = <Object>[];
    var live = false;
    final subscription = kernel.kAllEvents().listen((event) {
      if (live) {
        forward(event);
      } else {
        pendingEvents.add(event);
      }
    });

    // Подготовка и сам поток живут под одним `try`: ошибка на `flush` или
    // при отдаче снимка не должна оставить подписку живой. Иначе `live`
    // навсегда останется false, а `pendingEvents` будет копить все события
    // до конца работы сервера.
    Timer? heartbeat;
    try {
      final replayPlan = session == null
          ? null
          : kernel.kSseReplayPlan(request);
      final replayAccepted = replayPlan is SseReplayAvailable;

      response
        ..bufferOutput = false
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        )
        ..headers.set(HttpHeaders.cacheControlHeader, 'no-cache')
        ..headers.set(HttpHeaders.connectionHeader, 'keep-alive');
      if (replayPlan != null) {
        response.headers.set(
          'x-sse-replay',
          replayAccepted ? 'replayed' : 'reset',
        );
      }
      kernel.kClients.add(response);
      if (session != null) {
        kernel.kClientSessions.attach(session.id, response);
      }
      response.write(': connected\n\n');
      // Сброс — не часть нумерованного журнала: у него нет `id:`, иначе клиент
      // принял бы его за прогресс и не стал бы перечитывать снимки.
      if (replayPlan case SseReplayReset(:final reason)) {
        response.write(
          'event: reset\n'
          'data: ${jsonEncode({'reason': reason, 'instanceId': kernel.instanceId})}\n\n',
        );
      }
      await response.flush();

      var replayChatListChanged = false;
      if (replayAccepted) {
        // Фильтруем повтор теми же правилами, что и живой поток: подписки
        // могли измениться, пока экран переподключался.
        final subscribedNow = subscriptions();
        for (final entry in replayPlan.entries) {
          final event = entry.event;
          if (event is AgentMessageAdded &&
              subscribedNow != null &&
              !subscribedNow.contains(event.chatId)) {
            // В открытом чате сообщение нужно целиком, а списку достаточно
            // лёгкого сигнала: он перечитает снимок.
            replayChatListChanged = true;
            continue;
          }
          if (!kernel.kReplayEventVisible(
            event,
            sessionId,
            currentDeviceKey,
            filterChatId,
            subscribedNow,
          )) {
            continue;
          }
          var outgoing = event;
          if (outgoing is AgentRunChanged) {
            outgoing = SseRunChanged(
              outgoing.chatId,
              outgoing.run,
              kernel.kRunControlStateForRun(outgoing.run),
            );
          }
          final encoded = sseEvent(
            outgoing,
            currentSessionFingerprint: currentSessionFingerprint,
            currentSessionId: sessionId,
            capabilities: kernel.kRequestCapabilities(request),
            approvalPolicy: kernel.kRequestApprovalPolicy(request),
            supportsUndo: kernel.kSupportsUndo,
          );
          writeEntry(seq: entry.seq, event: encoded.$1, data: encoded.$2);
        }
      }

      // Сначала повтор, потом всё, что пришло во время его подготовки: эти
      // события уже получили номера в журнале и обязаны идти после него.
      // Событие, попавшее и в журнал, и в очередь (подписка успела раньше
      // снимка плана), не пишем второй раз.
      final replayedSeqs = replayPlan is SseReplayAvailable
          ? {for (final entry in replayPlan.entries) entry.seq}
          : const <int>{};
      live = true;
      for (final event in pendingEvents) {
        final seq = kernel.kJournal.seqOf(event);
        if (seq != null && replayedSeqs.contains(seq)) continue;
        forward(event);
      }
      pendingEvents.clear();

      // Лёгкий сигнал списку: номер выдаётся после очереди, чтобы не обогнать
      // её и не заставить клиента отбросить более старые события как повтор.
      if (replayChatListChanged) {
        // Накопленные дельты получают меньший номер, поэтому уходят раньше
        // синтетического события списка.
        flushDeltas();
        writeEvent(SseStateChanged(SharedResource.chats.area));
      }

      // Клиент, подключившийся посреди ответа, не получит уже отправленные
      // дельты. Сразу отдаём снимок текущего шага. Он идёт после повтора и
      // очереди: свежее состояние важнее воспроизведённых фрагментов текста.
      final snapshotSubscriptions = subscriptions();
      final snapshotChats = filterChatId != null
          ? {filterChatId}
          : snapshotSubscriptions == null
          ? kernel.kBackend.runningChatIds
          : kernel.kBackend.runningChatIds
                .where(snapshotSubscriptions.contains)
                .toSet();
      // Снимки получают новые номера. Сначала отдаём накопленные дельты, чтобы
      // клиент не принял их за повтор из-за большего `seq` у снимка.
      flushDeltas();
      for (final snapshotChatId in snapshotChats) {
        final chatSession = kernel.kChatApi?.session(snapshotChatId);
        final snapshot = chatSession?.turnSnapshot;
        if (snapshot == null || !snapshot.isRunning) continue;
        // Снимок не журналируется: на следующем переподключении будет новый.
        writeEntry(
          seq: kernel.kJournal.nextSeq(),
          event: 'turnSnapshot',
          data: {'chatId': snapshotChatId, ...turnSnapshotJson(snapshot)},
        );
      }

      var pinging = false;
      Future<void> ping() async {
        if (pinging) return;
        pinging = true;
        try {
          response.write(': ping\n\n');
          await response.flush();
          // Поток жив: продлеваем сессию даже если heartbeat клиента
          // заторможен браузером в фоновой вкладке.
          if (sessionId != null && sessionId.isNotEmpty) {
            kernel.kClientSessions.keepAlive(sessionId);
          }
        } on Object {
          // Ответ закрыт: окончательную очистку сделает response.done.
        } finally {
          pinging = false;
        }
      }

      heartbeat = Timer.periodic(
        ApiKernel.kEventHeartbeat,
        (_) => unawaited(ping()),
      );
      try {
        await response.done;
      } on Object {
        // Клиент закрыл соединение.
      }
    } finally {
      heartbeat?.cancel();
      deltaTimer?.cancel();
      chatListTimer?.cancel();
      await subscription.cancel();
      kernel.kClients.remove(response);
      if (sessionId != null && sessionId.isNotEmpty) {
        kernel.kClientSessions.detach(sessionId, response);
      }
    }
  }
}
