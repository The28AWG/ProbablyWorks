import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';

/// Черновики, CRDT и необязательные интерфейсы чата.
extension ChatApiKernel on ApiKernel {
  /// Хранилище с CRDT-черновиком. Старый backend отвечает `501`, а клиент
  /// остаётся на ревизиях и баннере конфликта.
  DraftCrdtPersistence kRequireDraftCrdt() {
    final dynamic store = kRequireChatApi().chatStore;
    if (store is DraftCrdtPersistence) return store;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'draft collaboration is not available',
    );
  }

  void kEmitDraftCrdt(String chatId, DraftCrdtMergeResult result) {
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseDraftCrdtChanged(
        chatId: chatId,
        revision: result.revision,
        draftRevision: result.draftRevision,
        state: result.state,
      ),
    );
  }

  void kPublishDraft(String chatId, int revision) {
    if (!kStateEvents.isClosed) {
      kStateEvents.add(SseDraftChanged(chatId, revision));
    }
  }

  /// Сообщает CRDT-подписчикам о тексте, сохранённом старым маршрутом.
  ///
  /// Так совместный набор продолжает работать, даже если один экран ещё
  /// присылает черновик полным снимком: сервер превратил его правку в
  /// обычные вставки, и остальным нужно увидеть общее состояние.
  Future<void> kPublishCurrentCrdt(
    String chatId, {
    required int draftRevision,
  }) async {
    final store = kChatApi?.chatStore;
    if (store is! DraftCrdtPersistence) return;
    final DraftCrdtSnapshot snapshot;
    try {
      snapshot = await (store as DraftCrdtPersistence).loadDraftCrdt(chatId);
    } on Object catch (error, stack) {
      // Вызывается через unawaited после успешной записи: чат могли удалить
      // параллельно. Ошибка не должна всплывать как необработанная.
      AppLog.root.warning('cannot publish draft CRDT $chatId', error, stack);
      return;
    }
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseDraftCrdtChanged(
        chatId: chatId,
        revision: snapshot.revision,
        draftRevision: draftRevision,
        state: snapshot.state,
      ),
    );
  }

  ChatApi kRequireChatApi() {
    final chat = kChatApi;
    if (chat == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'chat API is not available',
      );
    }
    return chat;
  }

  /// Бэкенд, умеющий боковые ветки. Старый или тестовый адаптер их не
  /// поддерживает: маршрут отвечает 501, а экран просто не показывает действие.
  SideChatsApi kRequireSideChatsApi() {
    final Object backend = kBackend;
    if (backend is SideChatsApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'side chats are not available',
    );
  }

  /// Сообщает ли текущий бэкенд о поддержке боковых веток.
  ///
  /// Ответ уходит в рукопожатие и снимки присутствия. Проверка через [Object]
  /// нужна по той же причине, что и в [kRequireSideChatsApi]: интерфейсы не
  /// связаны иерархией, и анализатор иначе считает проверку невозможной.
  bool get kSupportsSideChats {
    final Object backend = kBackend;
    return backend is SideChatsApi;
  }
}
