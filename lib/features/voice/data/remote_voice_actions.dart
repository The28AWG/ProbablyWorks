/// Действия голосового пульта поверх обычного клиентского API.
///
/// Пульт не получает собственных маршрутов: остановка, пауза, решения и
/// черновик уже проверяются сервером так же, как действия из чата. Здесь
/// остаются только вызовы и одна повторная попытка при конфликте черновика.
library;

import 'package:probably_works/features/voice/domain/voice_remote_actions.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';

/// Реализация поверх [AgentApi] и [ChatApi].
final class RemoteVoiceActions implements VoiceRemoteActions {
  const RemoteVoiceActions(this._agent, this._chat);

  final AgentApi _agent;
  final ChatApi _chat;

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
}
