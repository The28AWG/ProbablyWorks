import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';

void main() {
  late AppDatabase db;
  late ChatRepository chats;
  final now = DateTime(2026, 12, 7, 12);

  setUp(() async {
    db = openInMemoryDatabase();
    chats = ChatRepository(db);
    await HostRepository(db, MemorySecretStore()).ensureLocalHost(now);
    await chats.saveChat(
      Chat(
        id: 'c1',
        hostId: 'local',
        title: 'CRDT',
        createdAt: now,
        updatedAt: now,
      ),
    );
  });

  tearDown(() => db.close());

  test('первое чтение строит состояние из сохранённого текста', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'старый текст'));

    final snapshot = await chats.loadDraftCrdt('c1');
    expect(snapshot.revision, 1);
    expect(snapshot.state.text, 'старый текст');

    // Повторное чтение не создаёт новую ревизию и не меняет идентификаторы.
    final again = await chats.loadDraftCrdt('c1');
    expect(again.revision, snapshot.revision);
    expect(again.state.encode(), snapshot.state.encode());
  });

  test('правка старого клиента становится CRDT-вставкой', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'abc'));
    final before = await chats.loadDraftCrdt('c1');

    await chats.saveDraft('c1', const ChatDraft(text: 'abXc'));

    final after = await chats.loadDraftCrdt('c1');
    expect(after.state.text, 'abXc');
    expect(after.revision, greaterThan(before.revision));

    final chat = await chats.chat('c1');
    expect(chat!.draft.text, 'abXc');
    expect(chat.draftCrdt?.text, 'abXc');
  });

  test('офлайн-состояния сливаются без потери текста', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'hello'));

    final phone = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello from phone', siteId: 'phone');
    final laptop = DraftCrdtState.fromText('hello')
        .editText('hello', 'laptop hello', siteId: 'laptop');

    final first = await chats.mergeDraftCrdt('c1', phone);
    final second = await chats.mergeDraftCrdt('c1', laptop);

    expect(first.state.text, contains('phone'));
    expect(second.state.text, contains('laptop'));
    expect(second.state.text, contains('phone'));

    final chat = await chats.chat('c1');
    expect(chat!.draft.text, second.state.text);
    expect(chat.draftCrdtRevision, second.revision);
  });

  test('повторное слияние того же состояния идемпотентно', () async {
    final state = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello!', siteId: 'phone');

    final first = await chats.mergeDraftCrdt('c1', state);
    final second = await chats.mergeDraftCrdt('c1', state);

    expect(second.revision, first.revision);
    expect(second.stateChanged, isFalse);
    expect(second.textChanged, isFalse);
    expect(second.state.text, 'hello!');
  });

  test('очистка черновика не оставляет историю набора', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'hello'));
    await chats.saveDraft('c1', const ChatDraft());

    final empty = await chats.loadDraftCrdt('c1');
    expect(empty.state.isEmpty, isTrue);
    expect(empty.state.text, isEmpty);
    expect(empty.state.epoch, 1);
    expect(empty.draftRevision, 2);

    final next = DraftCrdtState.fromText(
      '',
      epoch: 1,
    ).editText('', 'new', siteId: 'phone');
    final merged = await chats.mergeDraftCrdt('c1', next);
    expect(merged.state.text, 'new');
    expect(merged.state.nodes, hasLength(3));
    expect(merged.state.epoch, 1);
  });

  test('удаление последнего символа сжимает состояние через слияние', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'hello'));
    final before = (await chats.loadDraftCrdt('c1')).state;
    final text = before.text;
    final deleted = before.editText(text, '', siteId: 'phone');

    final merged = await chats.mergeDraftCrdt('c1', deleted);
    expect(merged.text, isEmpty);
    expect(merged.state.isEmpty, isTrue);
    expect(merged.state.epoch, 1);

    final snapshot = await chats.loadDraftCrdt('c1');
    expect(snapshot.state.isEmpty, isTrue);
    expect(snapshot.draftRevision, merged.draftRevision);
  });

  test('устаревшая эпоха не возвращает удалённый текст', () async {
    await chats.saveDraft('c1', const ChatDraft(text: 'hello'));
    final before = (await chats.loadDraftCrdt('c1')).state;
    final text = before.text;
    await chats.mergeDraftCrdt('c1', before.editText(text, '', siteId: 'a'));

    final stale = before.editText(text, 'hello!', siteId: 'old');
    final merged = await chats.mergeDraftCrdt('c1', stale);

    expect(merged.state.epoch, 1);
    expect(merged.text, isEmpty);
    // Состояние отклонено: клиент обязан перенести на ответ все правки.
    expect(merged.accepted, isFalse);
    expect((await chats.loadDraftCrdt('c1')).state.text, isEmpty);
  });

  test('компакция по порогу пересобирает непустой черновик', () async {
    final base = DraftCrdtState.fromText('x' * 1001);
    final text = base.text;
    final removed = base.editText(text, '', siteId: 'a');
    final incoming = removed.editText('', 'y' * 1001, siteId: 'a');
    expect(incoming.needsCompaction(1024), isTrue);

    final merged = await chats.mergeDraftCrdt('c1', incoming);

    expect(merged.state.text, 'y' * 1001);
    expect(merged.state.epoch, 1);
    expect(merged.state.nodes, hasLength(1001));
    // Эпоха поднялась от сжатия уже после слияния: присланное принято.
    expect(merged.accepted, isTrue);
  });
}
