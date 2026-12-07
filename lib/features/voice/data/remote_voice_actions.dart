/// Действия голосового пульта поверх обычного клиентского API.
///
/// Пульт не получает собственных маршрутов: остановка, пауза, решения и
/// черновик уже проверяются сервером так же, как действия из чата. Здесь
/// остаются только вызовы и одна повторная попытка при конфликте черновика.
library;

import 'package:probably_works/features/voice/domain/voice_remote_actions.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:uuid/uuid.dart';

/// Реализация поверх [AgentApi] и [ChatApi].
final class RemoteVoiceActions implements VoiceRemoteActions {
  RemoteVoiceActions(this._agent, this._chat);

  final AgentApi _agent;
  final ChatApi _chat;

  /// Backend ответил, что маршрута CRDT нет. Повторять его на каждую команду
  /// бессмысленно: дальше пишем полным снимком, как старый клиент.
  var _crdtUnsupported = false;

  @override
  Future<void> stop(String chatId) => _agent.stop(chatId);

  @override
  Future<void> pause(String chatId) => _agent.pause(chatId);

  @override
  Future<void> resume(String chatId) =>
      _chat.session(chatId).continueAfterStepLimit();

  @override
  Future<List<ApprovalRequest>> pendingApprovals(String chatId) =>
      _agent.pendingApprovals(chatId);

  @override
  Future<void> approve(String requestId) =>
      _agent.resolveApproval(requestId, ApprovalAction.allowOnce);

  @override
  Future<void> decline(String requestId) =>
      _agent.resolveApproval(requestId, ApprovalAction.deny);

  @override
  Future<void> appendDraft(String chatId, String text) async {
    // Две попытки: десктоп мог сохранить черновик между чтением и записью.
    // Вторая неудача — настоящий конфликт, и пульт честно сообщает об ошибке,
    // а не затирает чужой текст.
    final store = _chat.chatStore;
    // Приводим backend к базовому DraftPersistence: его реализует ChatStore,
    // поэтому проверка `is DraftCollaborationPersistence` ниже связана с ним
    // и не выглядит для DCM проверкой заведомо чужих типов.
    final DraftPersistence draftStore = store;
    final collaboration = draftStore is DraftCollaborationPersistence
        ? draftStore
        : null;
    final sessionId = collaboration?.currentSessionId;
    for (var attempt = 0; attempt < 2; attempt++) {
      // Для удалённого клиента `chatForDraft` читает только запись чата, без
      // каталога моделей, расхода и проекта. Пульту нужен черновик и ревизия.
      final chat = store is DraftRefreshSource
          ? await store.chatForDraft(chatId)
          : await store.chat(chatId);
      if (chat == null) {
        throw StateError('chat $chatId is gone');
      }
      final existing = chat.draft.text.trimRight();
      final next = existing.isEmpty ? text : '$existing\n$text';
      // ChatStore и DraftCrdtPersistence связаны через DraftPersistence:
      // старый backend не обязан уметь CRDT, а новый реализует оба.
      if (!_crdtUnsupported && draftStore is DraftCrdtPersistence) {
        // Слияние не конфликтует с набором на десктопе: продиктованный
        // фрагмент становится обычными символами, а чужие остаются. Сайт
        // уникален для команды: два пульта или два одновременных вызова с
        // одинаковым счётчиком не должны получить одинаковые id и потерять
        // часть текста.
        final siteId = sessionId == null || sessionId.isEmpty
            ? 'voice-${const Uuid().v4()}'
            : '$sessionId/${const Uuid().v4()}';
        var base = chat.draft.text;
        var desired = next;
        var state = chat.draftCrdt ?? DraftCrdtState.fromText(base);
        var revision = chat.draftRevision;
        var crdtAvailable = true;
        for (var attempt = 0; attempt < 3; attempt++) {
          final document = DraftCrdtDocument(siteId: siteId, state: state)
            ..applyText(desired);
          final DraftCrdtMergeResult result;
          try {
            result = await draftStore.mergeDraftCrdt(chatId, document.state);
          } on AgentApiException catch (error) {
            // Старый демон без маршрута CRDT: дописываем полным снимком, как
            // раньше. Остальные ошибки (сеть, конфликт) не маскируем.
            if (!_isMissingCrdtRoute(error)) rethrow;
            _crdtUnsupported = true;
            crdtAvailable = false;
            break;
          }
          if (result.accepted) {
            // Сервер слил наше состояние (возможно, сразу пересобрав историю):
            // продиктованный фрагмент уже в общем тексте. Возвращать его на
            // перенос нельзя — он вставился бы второй раз.
            return;
          }
          // Сервер отклонил состояние старой эпохи: в ответе наших символов
          // нет. Переносим продиктованный текст на новое состояние.
          desired = rebaseDraftEdit(
            base: base,
            local: desired,
            remote: result.text,
          );
          if (desired == result.text) return;
          base = result.text;
          state = result.state;
          revision = result.draftRevision;
        }
        if (crdtAvailable) {
          // Эпоха менялась слишком часто. Сохраняем уже перенесённый текст
          // полным снимком с последней известной ревизией.
          await store.saveDraft(
            chatId,
            ChatDraft(
              text: desired,
              attachments: chat.draft.attachments,
              mentions: chat.draft.mentions,
            ),
            expectedRevision: revision,
          );
          return;
        }
      }
      try {
        await store.saveDraft(
          chatId,
          ChatDraft(
            text: next,
            // Вложения и упоминания уже набранного черновика остаются на
            // месте: пульт дописывает текст, а не заменяет поле.
            attachments: chat.draft.attachments,
            mentions: chat.draft.mentions,
          ),
          expectedRevision: chat.draftRevision,
        );
        return;
      } on AgentApiException catch (error) {
        final conflict = error.status == 409 || error.code == 'draft_conflict';
        if (attempt == 0 && conflict) continue;
        rethrow;
      }
    }
  }

  /// Старый демон не знает маршрута CRDT: 404 или 501 `not_supported`.
  static bool _isMissingCrdtRoute(AgentApiException error) =>
      error.status == 404 ||
      error.status == 501 ||
      error.code == 'not_supported';
}
