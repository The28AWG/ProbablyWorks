import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

void main() {
  final now = DateTime(2026, 12, 7, 12);
  late _CrdtBackend backend;
  late ChatDraftStore store;

  setUp(() {
    backend = _CrdtBackend(now);
    store = ChatDraftStore(backend);
  });

  tearDown(() async {
    await store.dispose();
    await backend.dispose();
  });

  test('локальная правка текста уходит только в CRDT', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update('c1', const ChatDraft(text: 'hello!'));
    await store.flush();

    expect(backend.server.text, 'hello!');
    expect(backend.mergedStates, greaterThanOrEqualTo(1));
    expect(backend.savedDrafts, 0);
    expect(store.of('c1').text, 'hello!');
  });

  test('изменение вложений сохраняется отдельным снимком', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update(
        'c1',
        const ChatDraft(
          text: 'hello',
          attachments: [
            AttachmentRef(name: 'note.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
    await store.flush();

    expect(backend.savedDrafts, 1);
    expect(backend.remoteAttachments.single.name, 'note.txt');
  });

  test('состояние из списка заменяется полным снимком без дублей', () async {
    final state = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello!', siteId: 'phone');
    backend
      ..server = state
      ..revision = 1
      ..draftRevision = 1
      ..remoteText = 'hello!';
    final listChat = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'chat',
      createdAt: now,
      updatedAt: now,
      draft: const ChatDraft(text: 'hello!'),
      draftRevision: 1,
      draftCrdtRevision: 1,
    );

    store
      ..prime('c1', listChat)
      ..prime('c1', listChat.copyWith(draftCrdt: state))
      ..update('c1', const ChatDraft(text: 'hello!?'));

    await store.flush();
    expect(backend.server.text, 'hello!?');
  });

  test(
    'полный снимок не теряет чужой текст, набранный во время загрузки',
    () async {
      final listChat = Chat(
        id: 'c1',
        hostId: 'local',
        title: 'chat',
        createdAt: now,
        updatedAt: now,
        draft: const ChatDraft(text: 'hello'),
        draftRevision: 1,
        draftCrdtRevision: 1,
      );
      // Список дал старый текст, пользователь успел дописать «!» до загрузки
      // полного чата, а другое устройство — « X».
      store
        ..prime('c1', listChat)
        ..update('c1', const ChatDraft(text: 'hello!'));

      final remote = DraftCrdtState.fromText('hello')
          .editText('hello', 'hello X', siteId: 'phone');
      backend
        ..server = remote
        ..revision = 2
        ..draftRevision = 2
        ..remoteText = 'hello X';
      store.prime(
        'c1',
        listChat.copyWith(
          draft: const ChatDraft(text: 'hello X'),
          draftRevision: 2,
          draftCrdtRevision: 2,
          draftCrdt: remote,
        ),
      );

      expect(store.of('c1').text, contains('X'));
      expect(store.of('c1').text, contains('!'));
      await store.flush();
      expect(backend.server.text, contains('X'));
      expect(backend.server.text, contains('!'));
    },
  );

  test('провизорное состояние не сливается с сервером', () async {
    final state = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello X', siteId: 'phone');
    backend
      ..server = state
      ..revision = 1
      ..draftRevision = 1
      ..remoteText = 'hello X';
    final listChat = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'chat',
      createdAt: now,
      updatedAt: now,
      draft: const ChatDraft(text: 'hello X'),
      draftRevision: 1,
      draftCrdtRevision: 1,
    );

    store
      ..prime('c1', listChat)
      ..update('c1', const ChatDraft(text: 'hello X!'));
    await store.flush();

    // base-id провизорного состояния относятся к тексту списка, а не к
    // сохранённому CRDT: слияние удвоило бы « X». Поэтому текст уходит
    // полным снимком, а не запросом CRDT.
    expect(backend.mergedStates, 0);
    expect(backend.savedDrafts, 1);
    expect(store.of('c1').text, 'hello X!');
  });

  test('конфликт снимка сохраняет провизорный локальный текст', () async {
    final remote = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello X', siteId: 'phone');
    backend
      ..server = remote
      ..revision = 2
      ..draftRevision = 2
      ..remoteText = 'hello X';
    final listChat = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'chat',
      createdAt: now,
      updatedAt: now,
      draft: const ChatDraft(text: 'hello X'),
      draftRevision: 1,
      draftCrdtRevision: 1,
    );

    store
      ..prime('c1', listChat)
      ..update('c1', const ChatDraft(text: 'hello X!'));
    await store.flush();

    // Полный снимок получил 409; при разборе конфликта провизорное состояние
    // заменяется серверным, но введённый «!» не теряется.
    expect(store.conflictFor('c1'), isNull);
    expect(store.of('c1').text, 'hello X!');
  });

  test('конфликт вложений не разрешается фоновой правкой', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update(
        'c1',
        const ChatDraft(
          text: 'hello',
          attachments: [
            AttachmentRef(name: 'local.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
    backend
      ..remoteAttachments = const [
        AttachmentRef(name: 'remote.txt', mode: AttachmentMode.attach),
      ]
      ..draftRevision = 2;
    await store.flush();

    expect(store.conflictFor('c1')?.textMerged, isTrue);
    // Пользователь добавляет ещё один файл, не выбрав вариант. Фоновая
    // запись не должна молча затереть remote.txt и снять баннер.
    store.update(
      'c1',
      const ChatDraft(
        text: 'hello',
        attachments: [
          AttachmentRef(name: 'local.txt', mode: AttachmentMode.attach),
          AttachmentRef(name: 'extra.txt', mode: AttachmentMode.attach),
        ],
      ),
    );
    await store.flush();

    expect(store.conflictFor('c1'), isNotNull);
    expect(backend.remoteAttachments.single.name, 'remote.txt');

    await store.keepLocal('c1');
    expect(store.conflictFor('c1'), isNull);
    expect(
      backend.remoteAttachments.map((item) => item.name),
      containsAll(<String>['local.txt', 'extra.txt']),
    );
  });

  test('удаление всего текста не воскрешается в другом окне', () async {
    final chat = backend.chatWithState('hello');
    final other = ChatDraftStore(backend)..prime('c1', chat);
    addTearDown(other.dispose);
    store.prime('c1', chat);

    // ignore: cascade_invocations, обновление и запись разделены await
    store.update('c1', const ChatDraft());
    await store.flush();

    expect(store.of('c1').text, isEmpty);
    expect(backend.server.isEmpty, isTrue);
    expect(other.of('c1').text, 'hello');

    backend.emitState(DraftCrdtState.empty());
    await pumpEventQueue();

    expect(other.of('c1').text, isEmpty);
  });

  test('снимок старой эпохи не откатывает черновик', () async {
    final fresh = DraftCrdtState.fromText('new', epoch: 1);
    store.prime(
      'c1',
      Chat(
        id: 'c1',
        hostId: 'local',
        title: 'chat',
        createdAt: now,
        updatedAt: now,
        draft: const ChatDraft(text: 'new'),
        draftRevision: 2,
        draftCrdtRevision: 1,
        draftCrdt: fresh,
      ),
    );

    final stale = Chat(
      id: 'c1',
      hostId: 'local',
      title: 'chat',
      createdAt: now,
      updatedAt: now,
      draft: const ChatDraft(text: 'old'),
      draftRevision: 1,
      draftCrdt: DraftCrdtState.fromText('old'),
    );
    store.prime('c1', stale);

    expect(store.of('c1').text, 'new');
  });

  test('чужое состояние новой эпохи переносит локальную правку', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update('c1', const ChatDraft(text: 'hello!'));

    final next = DraftCrdtState.fromText('hello X', epoch: 1);
    backend
      ..server = next
      ..remoteText = 'hello X'
      ..emitState(next);
    await pumpEventQueue();

    expect(store.of('c1').text, 'hello! X');
  });

  test('чужое состояние сливается и сообщает об изменении текста', () async {
    store.prime('c1', backend.chatWithState('hello'));
    final changes = <String>[];
    final sub = store.textChanges.listen(changes.add);
    addTearDown(sub.cancel);

    final remote = DraftCrdtState.fromText('hello')
        .editText('hello', 'hello from phone', siteId: 'phone');
    backend.emitState(remote);
    await pumpEventQueue();

    expect(store.of('c1').text, contains('phone'));
    expect(changes, contains('c1'));
  });

  test(
    'чужой текст переносится, а вложения сохраняются после сверки ревизии',
    () async {
      store.prime('c1', backend.chatWithState('hello'));
      backend.emitState(
        DraftCrdtState.fromText('hello')
            .editText('hello', 'hello!', siteId: 'phone'),
      );
      await pumpEventQueue();

      store.update(
        'c1',
        const ChatDraft(
          text: 'hello!',
          attachments: [
            AttachmentRef(name: 'note.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
      // Событие текста не выдаёт себя за снимок вложений: первая запись
      // получит 409, сверка не найдёт чужой правки и повторит сохранение.
      await store.flush();
      await store.flush();

      expect(store.conflictFor('c1'), isNull);
      expect(backend.savedDrafts, 1);
      expect(backend.remoteAttachments.single.name, 'note.txt');
    },
  );

  test('свой курсор не показывается, чужой живёт до истечения TTL', () async {
    store.prime('c1', backend.chatWithState('hello'));
    final received = <List<DraftCursor>>[];
    final sub = store.cursorChanges.listen(received.add);
    addTearDown(sub.cancel);

    backend
      ..emitCursor(
        DraftCursor(
          chatId: 'c1',
          sessionId: 'other',
          deviceName: 'iPhone',
          offset: 3,
          updatedAt: DateTime.now(),
        ),
      )
      ..emitCursor(
        DraftCursor(
          chatId: 'c1',
          sessionId: 'me',
          deviceName: 'Mac',
          offset: 5,
          updatedAt: DateTime.now(),
          own: true,
        ),
      );
    await pumpEventQueue();

    expect(store.cursorsOf('c1'), hasLength(1));
    expect(store.cursorsOf('c1').single.deviceName, 'iPhone');
    expect(received.last, hasLength(1));
  });

  test('отсутствующий маршрут присутствия не повторяется', () async {
    store.prime('c1', backend.chatWithState('hello'));
    backend.missingPresenceRoute = true;

    await store.clearCursor('c1');
    await store.clearCursor('c1');

    expect(backend.clearPresenceCalls, 1);
  });

  test('конфликт только по тексту не показывает баннер', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update('c1', const ChatDraft(text: 'hello!'));
    backend
      ..remoteText = 'hello from laptop'
      ..draftRevision = 2
      ..server = DraftCrdtState.fromText(backend.remoteText);
    await store.flush();

    expect(store.conflictFor('c1'), isNull);
    expect(store.of('c1').text, contains('hello'));
  });

  test('конфликт вложений остаётся явным решением пользователя', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update(
        'c1',
        const ChatDraft(
          text: 'hello',
          attachments: [
            AttachmentRef(name: 'local.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
    backend
      ..remoteAttachments = const [
        AttachmentRef(name: 'remote.txt', mode: AttachmentMode.attach),
      ]
      ..draftRevision = 2;
    await store.flush();

    final conflict = store.conflictFor('c1');
    expect(conflict, isNotNull);
    expect(conflict!.kind, DraftConflictKind.draft);
    expect(conflict.local!.attachments.single.name, 'local.txt');
    expect(conflict.remote!.attachments.single.name, 'remote.txt');
  });

  test('провизорный текст уходит полным снимком без запроса CRDT', () async {
    final old = _NoCrdtRouteBackend(now);
    final oldStore = ChatDraftStore(old);
    addTearDown(oldStore.dispose);
    oldStore
      ..prime('c1', old.seed())
      ..update('c1', const ChatDraft(text: 'hello!'));
    await oldStore.flush();

    // Снимок не содержал CRDT, поэтому состояние провизорное: сливать его
    // с сервером нельзя, текст сохраняется старым маршрутом.
    expect(old.savedTexts, ['hello!']);
    expect(oldStore.of('c1').text, 'hello!');

    oldStore.update('c1', const ChatDraft(text: 'hello!!'));
    await oldStore.flush();
    expect(old.merges, 0);
    expect(old.savedTexts.last, 'hello!!');
  });

  test('маршрут CRDT пропал: текст переходит на полный снимок', () async {
    final old = _NoCrdtRouteBackend(now);
    final oldStore = ChatDraftStore(old);
    addTearDown(oldStore.dispose);
    oldStore
      ..prime('c1', old.seed(withCrdt: true))
      ..update('c1', const ChatDraft(text: 'hello!'));
    await oldStore.flush();

    expect(old.savedTexts, ['hello!']);
    expect(oldStore.of('c1').text, 'hello!');

    oldStore.update('c1', const ChatDraft(text: 'hello!!'));
    await oldStore.flush();
    expect(old.merges, 1);
    expect(old.savedTexts.last, 'hello!!');
  });

  test('без CRDT «взять серверное» берёт серверный текст', () async {
    final legacy = _LegacyBackend(now);
    final legacyStore = ChatDraftStore(legacy);
    addTearDown(legacyStore.dispose);
    legacyStore
      ..prime('c1', legacy.seed())
      ..update('c1', const ChatDraft(text: 'local'));
    await legacyStore.flush();

    expect(legacyStore.conflictFor('c1')?.kind, DraftConflictKind.draft);
    legacyStore.acceptRemote('c1');
    expect(legacyStore.of('c1').text, 'remote');
  });

  test(
    'старый демон без CRDT показывает конфликт текста, а не теряет его',
    () async {
      // Backend объявляет CRDT-контракт, но маршрута нет, а снимок чата не
      // содержит состояния. Конфликт ревизий должен остаться баннером, как до
      // появления CRDT, а не пропасть вместе с локальным текстом.
      final old = _NoCrdtStateBackend(now);
      final oldStore = ChatDraftStore(old);
      addTearDown(oldStore.dispose);
      oldStore
        ..prime('c1', old.seed('remote'))
        ..update('c1', const ChatDraft(text: 'local'));
      await oldStore.flush();

      final conflict = oldStore.conflictFor('c1');
      expect(conflict, isNotNull);
      expect(conflict!.local?.text, 'local');
      expect(conflict.remote?.text, 'remote');
      expect(oldStore.of('c1').text, 'local');

      oldStore.acceptRemote('c1');
      expect(oldStore.of('c1').text, 'remote');
    },
  );

  test('сжатие истории в ответе не дублирует ввод во время запроса', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update('c1', const ChatDraft(text: 'hello!'));
    final gate = Completer<void>();
    backend
      ..compactOnMerge = true
      ..mergeGate = gate;

    final flushing = store.flush();
    expect(backend.mergedStates, 1);

    // Пока ответ висит, пользователь допечатал, а сервер уже слил
    // отправленное и разослал событие (оно придёт раньше ответа).
    store.update('c1', const ChatDraft(text: 'hello!?'));
    await pumpEventQueue();
    gate.complete();
    await flushing;

    // Присланное уже в серверном состоянии: переносим только «?».
    expect(store.of('c1').text, 'hello!?');
    await store.flush();
    expect(backend.server.text, 'hello!?');
  });

  test('чужая правка вложений не маскируется ревизией текста', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update(
        'c1',
        const ChatDraft(
          text: 'hello',
          attachments: [
            AttachmentRef(name: 'local.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
    // Другое окно сохранило свои вложения; текст не менялся, ревизия выросла.
    backend
      ..remoteAttachments = const [
        AttachmentRef(name: 'remote.txt', mode: AttachmentMode.attach),
      ]
      ..emitPartsRevision();
    await pumpEventQueue();

    await store.flush();

    final conflict = store.conflictFor('c1');
    expect(conflict, isNotNull);
    expect(conflict!.textMerged, isTrue);
    // Чужие вложения не перезаписаны молча: решение за пользователем.
    expect(backend.remoteAttachments.single.name, 'remote.txt');
  });

  test('ревизия от чужого текста не даёт ложный конфликт вложений', () async {
    store
      ..prime('c1', backend.chatWithState('hello'))
      ..update(
        'c1',
        const ChatDraft(
          text: 'hello',
          attachments: [
            AttachmentRef(name: 'local.txt', mode: AttachmentMode.attach),
          ],
        ),
      );
    backend.emitState(
      DraftCrdtState.fromText('hello')
          .editText('hello', 'hello X', siteId: 'phone'),
    );
    await pumpEventQueue();

    // Первая запись получит 409 из-за слитого текста, повтор сохранит
    // локальные вложения без баннера: сервер их не менял.
    await store.flush();
    await store.flush();

    expect(store.conflictFor('c1'), isNull);
    expect(backend.remoteAttachments.single.name, 'local.txt');
    expect(backend.server.text, 'hello X');
  });
}

final class _CrdtBackend
    implements DraftPersistence, DraftCrdtPersistence, DraftCollaborationApi {
  _CrdtBackend(this.now);

  final DateTime now;
  late DraftCrdtState server = DraftCrdtState.fromText('hello');
  int revision = 1;
  int draftRevision = 1;
  int mergedStates = 0;
  int savedDrafts = 0;
  int clearPresenceCalls = 0;
  bool missingPresenceRoute = false;
  String remoteText = 'hello';
  List<AttachmentRef> remoteAttachments = const [];

  /// Сжать историю в том же ответе, который слил присланное состояние.
  bool compactOnMerge = false;

  /// Придержать ответ слияния: состояние и SSE-событие уже ушли, HTTP-ответ
  /// ещё нет. Нужно, чтобы проверить гонку «событие раньше ответа».
  Completer<void>? mergeGate;

  final _states = StreamController<DraftCrdtUpdate>.broadcast();
  final _cursors = StreamController<DraftPresenceUpdate>.broadcast();
  final _left = StreamController<DraftPresenceLeft>.broadcast();

  Chat chatWithState(String text) {
    server = DraftCrdtState.fromText(text);
    remoteText = text;
    revision = 1;
    draftRevision = 1;
    return Chat(
      id: 'c1',
      hostId: 'local',
      title: 'chat',
      createdAt: now,
      updatedAt: now,
      draft: ChatDraft(text: text),
      draftRevision: draftRevision,
      draftCrdtRevision: revision,
      draftCrdt: server,
    );
  }

  void emitState(DraftCrdtState state) {
    final before = server.text;
    server = _mergeServerState(server, state);
    revision++;
    if (server.text != before) draftRevision++;
    remoteText = server.text;
    _states.add(
      DraftCrdtUpdate(
        chatId: 'c1',
        revision: revision,
        draftRevision: draftRevision,
        state: server,
      ),
    );
  }

  /// Событие «другое окно изменило только вложения»: текст и состояние те же,
  /// ревизия черновика выросла.
  void emitPartsRevision() {
    revision++;
    draftRevision++;
    _states.add(
      DraftCrdtUpdate(
        chatId: 'c1',
        revision: revision,
        draftRevision: draftRevision,
        state: server,
      ),
    );
  }

  void emitCursor(DraftCursor cursor) => _cursors.add(cursor);

  @override
  Future<Chat?> chat(String id) async => Chat(
    id: 'c1',
    hostId: 'local',
    title: 'chat',
    createdAt: now,
    updatedAt: now,
    draft: ChatDraft(text: remoteText, attachments: remoteAttachments),
    draftRevision: draftRevision,
    draftCrdtRevision: revision,
    draftCrdt: server,
  );

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async {
    if (expectedRevision != null && expectedRevision != draftRevision) {
      throw const AgentApiException(409, 'draft_conflict', 'changed');
    }
    savedDrafts++;
    remoteAttachments = draft.attachments;
    remoteText = draft.text;
    draftRevision++;
    return draftRevision;
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: revision,
        draftRevision: draftRevision,
        state: server,
        draft: ChatDraft(text: server.text, attachments: remoteAttachments),
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    mergedStates++;
    final before = server;
    final accepted = state.epoch >= before.epoch;
    server = _mergeServerState(server, state);
    if (compactOnMerge) server = server.compacted();
    final stateChanged = server != before;
    final textChanged = server.text != remoteText;
    if (stateChanged) revision++;
    if (textChanged) draftRevision++;
    remoteText = server.text;
    final result = DraftCrdtMergeResult(
      revision: revision,
      draftRevision: draftRevision,
      state: server,
      text: server.text,
      stateChanged: stateChanged,
      textChanged: textChanged,
      accepted: accepted,
    );
    final gate = mergeGate;
    if (gate != null) {
      mergeGate = null;
      // Слияние уже применилось и разослало событие, но ответ ещё висит.
      _states.add(
        DraftCrdtUpdate(
          chatId: chatId,
          revision: revision,
          draftRevision: draftRevision,
          state: server,
        ),
      );
      await gate.future;
    }
    return result;
  }

  @override
  String? get currentSessionId => 'me';

  @override
  Stream<DraftCrdtUpdate> get draftCrdtChanges => _states.stream;

  @override
  Stream<DraftPresenceUpdate> get draftPresenceChanges => _cursors.stream;

  @override
  Stream<DraftPresenceLeft> get draftPresenceLeft => _left.stream;

  @override
  Future<void> saveDraftPresence(
    String chatId, {
    required int offset,
    int? selectionEnd,
  }) => Future<void>.value();

  @override
  Future<void> clearDraftPresence(String chatId) async {
    clearPresenceCalls++;
    if (missingPresenceRoute) {
      throw const AgentApiException(404, 'not_found', 'no presence route');
    }
  }

  Future<void> dispose() async {
    await _states.close();
    await _cursors.close();
    await _left.close();
  }
}

/// Backend, который объявляет CRDT-контракт, но отвечает как старый демон.
final class _NoCrdtRouteBackend implements ChatStore, DraftCrdtPersistence {
  _NoCrdtRouteBackend(this.now);

  final DateTime now;
  final savedTexts = <String>[];
  var merges = 0;

  Chat seed({bool withCrdt = false}) => Chat(
    id: 'c1',
    hostId: 'local',
    title: 'chat',
    createdAt: now,
    updatedAt: now,
    draft: const ChatDraft(text: 'hello'),
    draftRevision: 1,
    draftCrdtRevision: withCrdt ? 1 : 0,
    draftCrdt: withCrdt ? DraftCrdtState.fromText('hello') : null,
  );

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async {
    savedTexts.add(draft.text);
    return expectedRevision == null ? 1 : expectedRevision + 1;
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: 0,
        draftRevision: 0,
        state: DraftCrdtState.empty(),
        draft: const ChatDraft(text: 'hello'),
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    merges++;
    throw const AgentApiException(501, 'not_supported', 'no crdt route');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in CRDT fallback tests');
}

/// Backend без CRDT: полный снимок и обычный конфликт ревизий.
final class _LegacyBackend implements DraftPersistence {
  _LegacyBackend(this.now);

  final DateTime now;

  Chat seed() => Chat(
    id: 'c1',
    hostId: 'local',
    title: 'chat',
    createdAt: now,
    updatedAt: now,
    draft: const ChatDraft(text: 'remote'),
    draftRevision: 2,
  );

  @override
  Future<Chat?> chat(String id) async => seed();

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async => throw const AgentApiException(409, 'draft_conflict', 'changed');

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;
}

/// Старый демон: объявляет CRDT-контракт, но маршрута нет, а снимок чата не
/// содержит состояния. Так выглядит сервер до появления CRDT.
final class _NoCrdtStateBackend
    implements DraftPersistence, DraftCrdtPersistence {
  _NoCrdtStateBackend(this.now);

  final DateTime now;
  var saveCalls = 0;

  Chat seed(String text) => Chat(
    id: 'c1',
    hostId: 'local',
    title: 'chat',
    createdAt: now,
    updatedAt: now,
    draft: ChatDraft(text: text),
    draftRevision: 5,
  );

  @override
  Future<Chat?> chat(String id) async => seed('remote');

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async {
    saveCalls++;
    if (saveCalls == 1) {
      throw const AgentApiException(409, 'draft_conflict', 'changed');
    }
    return (expectedRevision ?? 0) + 1;
  }

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;

  @override
  Future<DraftCrdtSnapshot> loadDraftCrdt(String chatId) async =>
      DraftCrdtSnapshot(
        revision: 0,
        draftRevision: 0,
        state: DraftCrdtState.empty(),
        draft: const ChatDraft(text: 'remote'),
      );

  @override
  Future<DraftCrdtMergeResult> mergeDraftCrdt(
    String chatId,
    DraftCrdtState state,
  ) async {
    throw const AgentApiException(404, 'not_found', 'no crdt route');
  }
}

/// Серверное слияние для тестового backend'а: эпохи и компакция как в
/// `ChatRepository`.
DraftCrdtState _mergeServerState(
  DraftCrdtState current,
  DraftCrdtState incoming,
) {
  final DraftCrdtState merged;
  if (incoming.epoch < current.epoch) {
    merged = current;
  } else if (incoming.epoch > current.epoch) {
    merged = incoming;
  } else {
    merged = current.merge(incoming);
  }
  return merged.needsCompaction(1024) ? merged.compacted() : merged;
}
