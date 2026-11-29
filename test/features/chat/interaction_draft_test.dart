import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

/// Черновик ответа на карточку живёт в блоке, а не в контроллере одного
/// окна: правка уходит на сервер с паузой, а устаревшая ревизия превращается
/// в выбор пользователя, а не в потерю текста.
void main() {
  late _DraftInteractions interactions;
  late ChatBloc bloc;

  setUp(() {
    interactions = _DraftInteractions();
    bloc = ChatBloc(
      _FakeHub(interactions),
      LiveOutputBus(),
      ChatDraftStore.unbound(),
      initialState: const ChatState(
        chatId: 'c1',
        questions: [
          UserQuestion(id: 'q1', chatId: 'c1', text: 'Why this file?'),
        ],
      ),
    );
  });

  tearDown(() async {
    await bloc.close();
  });

  test('sends the answer draft after a pause', () async {
    final updated = bloc.stream.firstWhere(
      (state) => state.questions.single.answerDraft.text.isNotEmpty,
    );
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'because the test covers it',
      ),
    );

    // Поле обновляется сразу, без ожидания сети.
    final state = await updated.timeout(const Duration(seconds: 1));
    expect(
      state.questions.single.answerDraft.text,
      'because the test covers it',
    );

    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(interactions.saved.single.cardId, 'q1');
    expect(interactions.saved.single.text, 'because the test covers it');
    expect(bloc.state.questions.single.answerDraft.revision, 1);
  });

  test('typing during a save continues from the accepted revision', () async {
    interactions.saveDelay = const Duration(milliseconds: 600);

    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'first part',
      ),
    );
    // Первая запись уже ушла, но ещё не завершилась: продолжение не должно
    // получить 409 и превратиться в конфликт с самим собой.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'first part, continued',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 2200));

    expect([for (final save in interactions.saved) save.revision], [0, 1]);
    expect(bloc.state.interactionDraftConflicts, isEmpty);
    expect(
      bloc.state.questions.single.answerDraft.text,
      'first part, continued',
    );
  });

  test('a stale revision opens a conflict instead of losing text', () async {
    interactions
      ..remote = const InteractionDraft(
        text: 'because it is safer',
        revision: 4,
        authorDeviceName: 'iPhone',
      )
      ..failNext = true;

    final conflict = bloc.stream.firstWhere(
      (state) => state.interactionDraftConflicts.containsKey('q1'),
    );
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'because I was here first',
      ),
    );

    final state = await conflict.timeout(const Duration(seconds: 3));
    final found = state.interactionDraftConflicts['q1']!;
    expect(found.local.text, 'because I was here first');
    expect(found.remote.text, 'because it is safer');
    expect(found.remote.authorDeviceName, 'iPhone');
  });

  test('accepting the remote draft replaces the local text', () async {
    interactions
      ..remote = const InteractionDraft(
        text: 'from the phone',
        revision: 2,
        authorDeviceName: 'iPhone',
      )
      ..failNext = true;

    final conflict = bloc.stream.firstWhere(
      (state) => state.interactionDraftConflicts.containsKey('q1'),
    );
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'local text',
      ),
    );
    await conflict.timeout(const Duration(seconds: 3));

    final accepted = bloc.stream.firstWhere(
      (state) =>
          state.interactionDraftConflicts.isEmpty &&
          state.questions.single.answerDraft.text == 'from the phone',
    );
    bloc.add(
      const ChatInteractionDraftAcceptRemote(
        InteractionDraftKind.question,
        'q1',
      ),
    );
    final state = await accepted.timeout(const Duration(seconds: 3));
    expect(state.questions.single.answerDraft.revision, 2);
  });

  test('a rejected draft is not retried forever', () async {
    interactions.failWith = const AgentApiException(
      409,
      'chat_handed_off',
      'the chat is controlled by another screen',
    );
    bloc.add(
      const ChatInteractionDraftEdited(
        InteractionDraftKind.question,
        'q1',
        'reason on this screen',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 700));
    expect(interactions.saved, hasLength(1));
    // Текст остаётся у пользователя: повторять запись нечего, но и терять
    // набранное из-за передачи чата нельзя.
    expect(
      bloc.state.questions.single.answerDraft.text,
      'reason on this screen',
    );

    // По прежней логике повтор ушёл бы через две секунды и дальше по кругу.
    await Future<void>.delayed(const Duration(milliseconds: 2100));
    expect(interactions.saved.map((save) => save.cardId), ['q1']);
  });
}

/// Хаб, которому нужен только брокер карточек.
final class _FakeHub implements ChatApi {
  _FakeHub(this.broker);

  @override
  final InteractionsStore broker;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

/// Записывает черновики и умеет отклонить запись по устаревшей ревизии.
final class _DraftInteractions implements InteractionsStore {
  final saved = <({String cardId, String text, int? revision})>[];
  InteractionDraft remote = InteractionDraft.empty;
  var failNext = false;

  /// Постоянная ошибка записи: повторять такой запрос бессмысленно.
  AgentApiException? failWith;
  Duration saveDelay = Duration.zero;

  @override
  Future<InteractionDraft> saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) async {
    saved.add((cardId: questionId, text: text, revision: expectedRevision));
    if (saveDelay > Duration.zero) {
      await Future<void>.delayed(saveDelay);
    }
    if (failNext) {
      failNext = false;
      throw const AgentApiException(409, 'draft_conflict', 'changed');
    }
    final permanent = failWith;
    if (permanent != null) throw permanent;
    final next = InteractionDraft(
      text: text,
      revision: remote.revision + 1,
      authorDeviceName: 'Mac',
      own: true,
    );
    remote = next;
    return next;
  }

  @override
  Future<InteractionDraft> saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) => throw UnsupportedError('approval draft is not used');

  @override
  List<UserQuestion> pendingQuestions(String chatId) => [
    UserQuestion(
      id: 'q1',
      chatId: chatId,
      text: 'Why this file?',
      answerDraft: remote,
    ),
  ];

  @override
  Future<void> refresh(String chatId) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('InteractionsStore is not used in this test');
}
