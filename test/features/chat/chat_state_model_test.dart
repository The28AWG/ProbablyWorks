import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';

Chat _chat({
  String? model,
  ReasoningPreference reasoning = ReasoningPreference.inherit,
}) => Chat(
  id: 'c',
  hostId: 'local',
  title: '',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  model: model,
  reasoning: reasoning,
);

ModelCatalogState _loaded(List<LlmModelInfo> models) =>
    ModelCatalogState(models: models, syncedAt: DateTime(2026));

const _gpt = LlmModelInfo(id: 'openai/gpt-4o', name: 'GPT-4o');

void main() {
  test('chat without its own model uses the default model', () {
    final state = ChatState(chat: _chat(), defaultModelId: 'openai/gpt-4o');
    expect(state.effectiveModelId, 'openai/gpt-4o');
  });

  test('chat model wins over the default', () {
    final state = ChatState(
      chat: _chat(model: 'anthropic/claude'),
      defaultModelId: 'openai/gpt-4o',
    );
    expect(state.effectiveModelId, 'anthropic/claude');
  });

  test('an auto chat keeps the default model for context and status', () {
    final state = ChatState(
      chat: _chat(model: autoModelId),
      defaultModelId: 'openai/gpt-4o',
      autoModelEnabled: true,
      catalog: _loaded([_gpt]),
    );

    expect(state.isAutoModel, isTrue);
    expect(state.effectiveModelId, 'openai/gpt-4o');
    // «Auto» не модель провайдера: чип не должен показывать ложную ошибку.
    expect(state.modelStatus, ModelStatus.unknown);
    expect(state.modelUnavailable, isFalse);
  });

  test('a saved auto chat behaves as the default when Auto is disabled', () {
    final state = ChatState(
      chat: _chat(model: autoModelId),
      defaultModelId: 'openai/gpt-4o',
      catalog: _loaded([_gpt]),
    );

    expect(state.isAutoModel, isFalse);
    expect(state.effectiveModelId, 'openai/gpt-4o');
    expect(state.modelStatus, ModelStatus.available);
  });

  test('a concrete model is not an auto chat', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o'),
      defaultModelId: 'anthropic/claude',
    );

    expect(state.isAutoModel, isFalse);
  });

  test('a model missing from the loaded list is unavailable', () {
    final state = ChatState(
      chat: _chat(model: 'anthropic/claude'),
      catalog: _loaded([_gpt]),
    );
    expect(state.modelUnavailable, isTrue);
  });

  test('a listed model is available', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o'),
      catalog: _loaded([_gpt]),
    );
    expect(state.modelUnavailable, isFalse);
    expect(state.modelStatus, ModelStatus.available);
  });

  test('before the list is loaded nothing is flagged', () {
    expect(
      ChatState(chat: _chat(model: 'openai/gpt-4o')).modelUnavailable,
      isFalse,
    );
  });

  test('the default model is checked when the chat has none', () {
    final state = ChatState(
      chat: _chat(),
      defaultModelId: 'openai/gone',
      catalog: _loaded([_gpt]),
    );
    expect(state.modelUnavailable, isTrue);
  });

  test('a departed model keeps its saved name', () {
    const saved = SavedModel(id: 'anthropic/claude', name: 'Claude');
    final state = ChatState(
      chat: _chat(model: 'anthropic/claude'),
      catalog: ModelCatalogState(
        models: const [_gpt],
        syncedAt: DateTime(2026),
        saved: const {'anthropic/claude': saved},
      ),
    );
    expect(state.catalog.nameOf('anthropic/claude'), 'Claude');
    expect(state.modelUnavailable, isTrue);
  });

  test('the first load shows a spinner, later refreshes do not', () {
    expect(const ModelCatalogState(loading: true).initialLoading, isTrue);
    expect(
      ModelCatalogState(loading: true, syncedAt: DateTime(2026)).initialLoading,
      isFalse,
    );
  });

  test('no chat model and empty default means nothing is selected', () {
    expect(
      ChatState(chat: _chat(), defaultModelId: '').effectiveModelId,
      isNull,
    );
    expect(
      ChatState(chat: _chat(model: ''), defaultModelId: null).effectiveModelId,
      isNull,
    );
  });

  test('while the chat loads, a missing model is pending, not a problem', () {
    final state = ChatState(chat: _chat(), defaultModelId: null, loading: true);
    expect(state.modelPending, isTrue);
  });

  test('after loading, a missing model is a real problem', () {
    final state = ChatState(chat: _chat(), defaultModelId: null);
    expect(state.modelPending, isFalse);
  });

  test('a chat with its own model is never pending', () {
    final state = ChatState(chat: _chat(model: 'openai/gpt-4o'), loading: true);
    expect(state.modelPending, isFalse);
  });

  test('a missing-model failure is shown as a model problem, not raw text', () {
    final state = ChatState(
      chat: _chat(model: 'anthropic/claude'),
      failure: 'No endpoints found',
      failureModelMissing: true,
    );
    expect(state.failureIsModelMissing, isTrue);
    expect(ChatState(failure: 'network down').failureIsModelMissing, isFalse);
    expect(ChatState(failureModelMissing: true).failureIsModelMissing, isFalse);
  });

  test('an inherited chat uses the default reasoning', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o'),
      defaultReasoning: ReasoningPreference.high,
    );
    expect(state.chatReasoning, ReasoningPreference.inherit);
    expect(state.effectiveReasoning, ReasoningPreference.high);
  });

  test('an explicit chat reasoning wins over the default', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o', reasoning: ReasoningPreference.low),
      defaultReasoning: ReasoningPreference.high,
    );
    expect(state.effectiveReasoning, ReasoningPreference.low);
  });

  test('the effective effort is resolved for the selected model', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o', reasoning: ReasoningPreference.high),
      catalog: _loaded([
        const LlmModelInfo(
          id: 'openai/gpt-4o',
          name: 'GPT-4o',
          reasoning: LlmReasoningCapability(
            supported: true,
            efforts: [ReasoningEffort.low, ReasoningEffort.medium],
          ),
        ),
      ]),
    );
    expect(state.effectiveReasoningEffort, ReasoningEffort.medium);
  });

  test('a model without reasoning resolves to no effort', () {
    final state = ChatState(
      chat: _chat(model: 'openai/gpt-4o', reasoning: ReasoningPreference.high),
      catalog: _loaded([
        const LlmModelInfo(
          id: 'openai/gpt-4o',
          name: 'GPT-4o',
          reasoning: LlmReasoningCapability(supported: false),
        ),
      ]),
    );
    expect(state.effectiveReasoningEffort, isNull);
  });

  test('saved capabilities are used before the catalog is loaded', () {
    final state = ChatState(
      chat: _chat(model: 'llamacpp:local', reasoning: ReasoningPreference.high),
      catalog: const ModelCatalogState(
        saved: {
          'llamacpp:local': SavedModel(
            id: 'llamacpp:local',
            name: 'Local',
            reasoning: LlmReasoningCapability(
              supported: true,
              efforts: [ReasoningEffort.low],
            ),
          ),
        },
      ),
    );
    expect(state.effectiveReasoningEffort, ReasoningEffort.low);
  });

  test('queue snapshots compare by item id in order', () {
    ChatState withQueue(List<QueuedPrompt> queue) => ChatState(queue: queue);
    final first = withQueue([
      QueuedPrompt.user('first', id: 'q1'),
      QueuedPrompt.user('second', id: 'q2'),
    ]);
    // Снимок из сети приходит новыми объектами с теми же id: состояние не
    // должно считаться изменившимся и перестраивать экран зря.
    final snapshot = withQueue([
      QueuedPrompt.user('first', id: 'q1'),
      QueuedPrompt.user('second', id: 'q2'),
    ]);
    expect(first, snapshot);
    expect(first.hashCode, snapshot.hashCode);

    final reordered = withQueue([
      QueuedPrompt.user('second', id: 'q2'),
      QueuedPrompt.user('first', id: 'q1'),
    ]);
    expect(first, isNot(reordered));
  });

  test('a followed chat is read-only and exposes its source', () {
    final now = DateTime.utc(2026, 11, 30, 12);
    ClientSessionView session(
      String id, {
      bool current = false,
      String? followSession,
      String? activeChatId,
    }) => ClientSessionView(
      id: id,
      deviceId: id,
      clientApp: 'ProbablyWorks',
      clientVersion: '2.0.0',
      clientBuild: '1',
      clientPlatform: 'linux',
      activeChatId: activeChatId,
      createdAt: now,
      lastSeenAt: now,
      expiresAt: now.add(const Duration(minutes: 1)),
      focused: current,
      online: true,
      current: current,
      followSession: followSession,
    );

    final state = ChatState(
      clientSessions: [
        session('s1', current: true, followSession: 's2', activeChatId: 'c1'),
        session('s2', activeChatId: 'c1'),
      ],
    );

    expect(state.following, isTrue);
    expect(state.readOnly, isTrue);
    expect(state.followSource?.id, 's2');
    expect(state.currentSession?.id, 's1');
  });

  test('a handed off chat stays read-only without a follow source', () {
    final state = ChatState(handedOffTo: 'iPhone');
    expect(state.handedOff, isTrue);
    expect(state.following, isFalse);
    expect(state.readOnly, isTrue);
    expect(state.followSource, isNull);
  });
}
