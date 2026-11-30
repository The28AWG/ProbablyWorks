import 'package:probably_works/app/ui/run_terminal_binding.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

/// Блок чата, который сразу показывает заготовленное состояние. Агент и БД не нужны:
/// виджет-тесты проверяют только отрисовку и реакцию UI.
///
/// Черновики по умолчанию пишутся в пустышку; [drafts] нужен тестам, которые проверяют сохранение.
/// [hub] подменяет заглушку агента: например, тесту handoff нужен поток событий
/// и снимок владения, а не `UnsupportedError`.
class SeededChatBloc extends ChatBloc {
  SeededChatBloc(
    ChatState seed, {
    ChatDraftStore? drafts,
    ChatApi? hub,
    super.settings,
  }) : super(
         hub ?? _UnusedHub(),
         _UnusedBus(),
         drafts ?? ChatDraftStore(_DiscardingChats()),
         // Начальное состояние задано сразу: хаб не нужен даже для пустого чата.
         initialState: seed,
         modelRuntime: const _EmptyRuntime(),
       ) {
    // ignore: invalid_use_of_visible_for_testing_member, seed state for widget tests
    emit(seed);
  }

  /// Без агента терминалов нет: активные шаги показывают текстовый вывод.
  @override
  RunTerminalBinding? terminalFor(String runId) => null;
}

class _UnusedHub implements ChatApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in widget tests');
}

/// В тестах моделей нет: runtime всегда пустой.
final class _EmptyRuntime implements ModelRuntimeSource {
  const _EmptyRuntime();

  @override
  ModelRuntimeState get runtime => const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() =>
      Stream.value(const ModelRuntimeState());

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) => Future<void>.value();

  @override
  Future<void> unloadModel(String modelId) => Future<void>.value();
}

class _UnusedBus implements LiveOutputBus {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('LiveOutputBus is not available in widget tests');
}

/// Черновики в виджет-тестах не нужно хранить: запись просто не происходит.
class _DiscardingChats implements ChatRepository {
  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async => 0;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatRepository is not available in widget tests');
}
