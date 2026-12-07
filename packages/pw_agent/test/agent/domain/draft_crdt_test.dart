import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:test/test.dart';

void main() {
  test('текст собирается из состояния и переживает JSON', () {
    final state = DraftCrdtState.fromText('привет');
    expect(state.text, 'привет');
    final decoded = DraftCrdtState.fromJson(state.encode());
    expect(decoded.text, 'привет');
    expect(decoded.encode(), state.encode());
  });

  test('инициализация из текста детерминирована', () {
    final first = DraftCrdtState.fromText('одинаково');
    final second = DraftCrdtState.fromText('одинаково');
    expect(first.encode(), second.encode());
  });

  test('слияние идемпотентно и коммутативно', () {
    final a = DraftCrdtState.fromText('abc')
        .editText('abc', 'abXc', siteId: 'a');
    final b = DraftCrdtState.fromText('abc')
        .editText('abc', 'abYc', siteId: 'b');
    final ab = a.merge(b);
    final ba = b.merge(a);
    expect(ab.text, ba.text);
    expect(ab.merge(b).text, ab.text);
    expect(ab.text, 'abXYc');
  });

  test('одновременная вставка в начало не теряет исходный текст', () {
    final base = DraftCrdtState.fromText('abc');
    final left = base.editText('abc', 'Xabc', siteId: 'left');
    final right = base.editText('abc', 'Yabc', siteId: 'right');
    final merged = left.merge(right);
    expect(merged.text, allOf(startsWith('XY'), endsWith('abc')));
    expect(merged.text.length, 5);
  });

  test('одновременный набор остаётся непрерывными фрагментами', () {
    final base = DraftCrdtState.fromText('основа');
    final left = base.editText('основа', 'основа один', siteId: 'left');
    final right = base.editText('основа', 'основа два', siteId: 'right');
    final merged = left.merge(right);
    expect(merged.text, anyOf('основа один два', 'основа два один'));
  });

  test('удаление одного устройства не отменяет вставку другого', () {
    final base = DraftCrdtState.fromText('hello');
    final deleted = base.editText('hello', 'heo', siteId: 'a');
    final inserted = base.editText('hello', 'hello!', siteId: 'b');
    final merged = deleted.merge(inserted);
    expect(merged.text, 'heo!');
  });

  test('офлайн-правки сливаются без потери обеих сторон', () {
    final base = DraftCrdtState.fromText('черновик');
    final phone = base
        .editText('черновик', 'черновик с телефона', siteId: 'phone')
        .editText(
          'черновик с телефона',
          'черновик с телефона!',
          siteId: 'phone',
        );
    final laptop = base
        .editText('черновик', 'правка черновика', siteId: 'laptop')
        .editText('правка черновика', 'правка черновика!', siteId: 'laptop');
    final merged = phone.merge(laptop);
    expect(merged.text, contains('телефона'));
    expect(merged.text, contains('правка'));
    expect(merged.text, contains('!'));
  });

  test('графемы не разрезаются', () {
    final state = DraftCrdtState.fromText('👨‍👩‍👧‍👦');
    final edited = state.editText('👨‍👩‍👧‍👦', '👨‍👩‍👧‍👦!', siteId: 'a');
    expect(edited.text, '👨‍👩‍👧‍👦!');
    expect(edited.nodes.where((node) => !node.deleted), hasLength(2));
  });

  test('документ сохраняет локальную версию и ревизию сервера', () {
    final document = DraftCrdtDocument(
      siteId: 'site',
      state: DraftCrdtState.fromText('a'),
    );
    expect(document.applyText('ab'), isTrue);
    expect(document.localVersion, 1);
    expect(document.text, 'ab');

    final remote = DraftCrdtState.fromText('a')
        .editText('a', 'a!', siteId: 'remote');
    expect(document.absorb(remote, revision: 4), isTrue);
    expect(document.revision, 4);
    // Обе вставки идут после «a»: порядок решает id сайта, но не теряется
    // ни одна из них.
    expect(document.text, 'a!b');
  });

  test('битый JSON читается как пустой черновик', () {
    expect(DraftCrdtState.fromJson('{oops').text, isEmpty);
    expect(DraftCrdtState.fromJson({'nodes': 'nope'}).text, isEmpty);
  });

  test('повторная вставка в начало сохраняет порядок', () {
    var state = DraftCrdtState.fromText('abc');
    // Больше шести вставок подряд: старый алгоритм на седьмой получал
    // минимальный ключ '0' и ставил символ после предыдущего.
    for (var i = 0; i < 8; i++) {
      final current = state.text;
      state = state.editText(current, '$i$current', siteId: 's');
    }
    expect(state.text, '76543210abc');
  });

  test('resetFromText строится каноническими base-идентификаторами', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('старое')
          .editText('старое', 'старое!', siteId: 'local'),
    );
    final reset = document..resetFromText('новый');
    final merged = reset.state.merge(DraftCrdtState.fromText('новый'));
    expect(merged.text, 'новый');
  });

  test('длинный черновик не переполняет стек при обходе', () {
    // Линейный черновик вырождается в цепочку предшественников: рекурсивный
    // обход падал на тексте около 20 тысяч символов.
    final text = 'a' * 20000;
    final state = DraftCrdtState.fromText(text);
    expect(state.text.length, text.length);
    expect(state.text, text);
  });

  test('пустое состояние сервера не воскрешает удалённый текст', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 1,
    );
    expect(document.text, 'hello');

    // Другое устройство удалило весь черновик. Своего несохранённого текста
    // здесь нет, поэтому удаление должно победить.
    final changed = document.absorb(DraftCrdtState.empty(), revision: 2);

    expect(changed, isTrue);
    expect(document.text, isEmpty);
    expect(document.state.isEmpty, isTrue);
  });

  test('пустое состояние сохраняет только несохранённую локальную правку', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 1,
    )..applyText('hello!');

    // «!» ещё не на сервере, а сам «hello» уже был сохранён и удалён другим
    // устройством. Переносим только «!», а не весь текст.
    final changed = document.absorb(DraftCrdtState.empty(), revision: 2);

    expect(changed, isTrue);
    expect(document.text, '!');
    expect(document.localVersion, 2);
    final visible = document.state.nodes.where((node) => !node.deleted);
    expect(visible, hasLength(1));
    expect(document.state.nodes, hasLength(visible.length));
  });

  test('свежий клиент сохраняет текст при пустом сервере', () {
    final document =
        DraftCrdtDocument(siteId: 'local', state: DraftCrdtState.empty())
          ..applyText('hello')
          ..absorb(DraftCrdtState.empty(), revision: 1);

    expect(document.text, 'hello');
  });

  test('устаревшее пустое состояние не очищает черновик', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 3,
    );

    final changed = document.absorb(DraftCrdtState.empty(), revision: 2);

    expect(changed, isFalse);
    expect(document.text, 'hello');
  });

  test('эпоха входит в состояние и переживает JSON', () {
    final state = DraftCrdtState.fromText('hello', epoch: 3);
    final decoded = DraftCrdtState.fromJson(state.encode());

    expect(state.epoch, 3);
    expect(decoded.epoch, 3);
    expect(decoded.text, 'hello');
    expect(DraftCrdtState.fromJson({'nodes': []}).epoch, 0);
  });

  test('компакция пересобирает историю в новой эпохе', () {
    final edited = DraftCrdtState.fromText('abcdef')
        .editText('abcdef', 'ab', siteId: 'local');
    expect(edited.text, 'ab');
    expect(edited.needsCompaction(5), isTrue);

    final compacted = edited.compacted();
    expect(compacted.epoch, 1);
    expect(compacted.text, 'ab');
    expect(compacted.nodes, hasLength(2));
    expect(compacted.nodes.every((node) => !node.deleted), isTrue);
  });

  test('пустой текст сжимается, а большой чистый — нет', () {
    final deleted = DraftCrdtState.fromText('hello')
        .editText('hello', '', siteId: 'local');
    expect(deleted.needsCompaction(1024), isTrue);

    final long = DraftCrdtState.fromText('a' * 2000);
    expect(long.needsCompaction(1024), isFalse);
  });

  test('absorb новой эпохи переносит только несохранённую правку', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 1,
    )..applyText('hello!');

    final remote = DraftCrdtState.fromText('hello X', epoch: 1);
    final changed = document.absorb(remote, revision: 2);

    expect(changed, isTrue);
    expect(document.epoch, 1);
    expect(document.text, 'hello! X');
    expect(document.localVersion, 2);
  });

  test('подтверждённое слияние со сжатием не дублирует отправленное', () {
    final server = DraftCrdtState.fromText('hello');
    final document = DraftCrdtDocument(siteId: 'local', state: server)
      ..applyText('hello!');
    final sentText = document.text;

    // Сервер слил наше состояние, другое устройство дописало « X», и история
    // пересобралась в том же ответе. Наше «!» уже в серверном тексте.
    final other = server.editText('hello', 'hello X', siteId: 'phone');
    final compacted = server.merge(document.state).merge(other).compacted();
    expect(compacted.text, 'hello! X');

    document.absorb(compacted, revision: 2, accepted: true, sentText: sentText);

    expect(document.text, 'hello! X');
    expect('!'.allMatches(document.text), hasLength(1));
  });

  test('отклонённое состояние переносит весь несохранённый ввод', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 1,
    )..applyText('hello!');
    final sentText = document.text;

    // Эпоха в ответе уже пересобрана, а наше состояние в неё не попало:
    // сравнивать с отправленным нельзя, иначе «!» потеряется.
    document.absorb(
      DraftCrdtState.fromText('hello X', epoch: 1),
      revision: 2,
      accepted: false,
      sentText: sentText,
    );

    expect(document.text, 'hello! X');
    expect('!'.allMatches(document.text), hasLength(1));
  });

  test('absorb новой пустой эпохи не воскрешает сохранённый текст', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('hello'),
      revision: 1,
    )..applyText('hello!');

    final changed = document.absorb(
      DraftCrdtState.empty(epoch: 1),
      revision: 2,
    );

    expect(changed, isTrue);
    expect(document.epoch, 1);
    expect(document.text, '!');
  });

  test('absorb старой эпохи игнорируется', () {
    final document = DraftCrdtDocument(
      siteId: 'local',
      state: DraftCrdtState.fromText('new', epoch: 2),
      revision: 2,
    );

    final changed = document.absorb(
      DraftCrdtState.fromText('old', epoch: 1),
      revision: 3,
    );

    expect(changed, isFalse);
    expect(document.text, 'new');
    expect(document.epoch, 2);
  });

  test('состояния разных эпох нельзя сливать напрямую', () {
    final first = DraftCrdtState.fromText('a', epoch: 1);
    final second = DraftCrdtState.fromText('b', epoch: 2);

    expect(() => first.merge(second), throwsArgumentError);
  });

  test('rebaseDraftEdit переносит вставку в конец чужого текста', () {
    expect(
      rebaseDraftEdit(base: 'hello', local: 'hello!', remote: 'hello X'),
      'hello! X',
    );
  });

  test('rebaseDraftEdit не удаляет чужую вставку перед правкой', () {
    // Локально заменён последний символ, а другое устройство вставило символ
    // перед ним. Чужая вставка должна остаться.
    expect(rebaseDraftEdit(base: 'abc', local: 'abd', remote: 'abXc'), 'abXd');
  });

  test('rebaseDraftEdit сохраняет обе стороны при пересечении', () {
    // Оба устройства заменили один и тот же символ: точное место неизвестно,
    // поэтому локальный текст вставляется, а серверный не удаляется.
    final result = rebaseDraftEdit(base: 'abc', local: 'aXc', remote: 'aYc');
    expect(result, contains('X'));
    expect(result, contains('Y'));
  });
}
