// Ключи позиций и id сайтов — ASCII-строки; substring по ним не режет
// графемы, в отличие от пользовательского текста, который хранится списком.
// ignore_for_file: avoid-substring
import 'dart:convert';

import 'package:characters/characters.dart';

/// Идентификатор канонического автора базового текста.
///
/// Им подписываются символы, которые появились в черновике до включения CRDT:
/// старый текст из базы, ответ старого клиента или миграция. Детерминированные
/// `base:N` позволяют двум сторонам независимо построить одно и то же
/// состояние из одинакового текста, не дублируя символы при слиянии.
const draftCrdtBaseSite = 'base';

/// Один символ черновика в CRDT-последовательности.
///
/// [text] — не байт и не code unit, а кластер графем: пользователь удаляет
/// эмодзи или букву с диакритикой целиком, и CRDT не должен разрезать их на
/// половины.
///
/// [origin] — символ, после которого вставлен этот. Дети одного [origin]
/// образуют отдельные ветки; поэтому одновременный набор двух устройств после
/// одного места остаётся двумя непрерывными фрагментами, а не чередуется по
/// буквам. [key] задаёт порядок детей и позволяет вставить символ в начало
/// текста, где у корня уже есть дети.
final class DraftCrdtNode {
  const DraftCrdtNode({
    required this.id,
    required this.origin,
    required this.key,
    required this.text,
    this.deleted = false,
  });

  final String id;
  final String? origin;

  /// Позиция среди детей [origin]. Сравнивается лексикографически.
  final String key;
  final String text;
  final bool deleted;

  DraftCrdtNode copyWith({
    String? id,
    String? origin,
    String? key,
    String? text,
    bool? deleted,
  }) => DraftCrdtNode(
    id: id ?? this.id,
    origin: origin ?? this.origin,
    key: key ?? this.key,
    text: text ?? this.text,
    deleted: deleted ?? this.deleted,
  );

  @override
  bool operator ==(Object other) =>
      other is DraftCrdtNode &&
      other.id == id &&
      other.origin == origin &&
      other.key == key &&
      other.text == text &&
      other.deleted == deleted;

  @override
  int get hashCode => Object.hash(id, origin, key, text, deleted);
}

/// Текст черновика как state-based CRDT.
///
/// Состояние — множество символов с идентификаторами, ссылкой на
/// предшественника и неизменной позицией среди его детей, плюс надгробия
/// удалений. Слияние — объединение множеств: операция идемпотентна,
/// коммутативна и не зависит от порядка доставки. Удалённые символы не
/// выкидываются: иначе запоздавшая вставка «рядом с удалённым» потеряла бы
/// место в тексте.
final class DraftCrdtState {
  DraftCrdtState._(this._nodes, {this.epoch = 0});

  /// Пустой черновик.
  factory DraftCrdtState.empty({int epoch = 0}) =>
      DraftCrdtState._(<String, DraftCrdtNode>{}, epoch: epoch);

  /// Строит состояние из готового текста.
  ///
  /// Для [draftCrdtBaseSite] идентификаторы детерминированы: `base:0`,
  /// `base:1` и так далее, поэтому независимая инициализация из одной строки
  /// не создаёт дублей при слиянии.
  ///
  /// Каждый следующий символ — единственный ребёнок предыдущего, и позиция
  /// среди соседей у него одна. Поэтому ключ не обязан расти вместе с текстом:
  /// общий короткий ключ делает построение линейным и не плодит длинные ключи
  /// для длинных черновиков.
  factory DraftCrdtState.fromText(
    String text, {
    String site = draftCrdtBaseSite,
    int epoch = 0,
  }) {
    final nodes = <String, DraftCrdtNode>{};
    final key = _keyDigits[_keyDigits.length ~/ 2];
    var index = 0;
    String? previousId;
    for (final grapheme in text.characters) {
      final id = '$site:$index';
      nodes[id] = DraftCrdtNode(
        id: id,
        origin: previousId,
        key: key,
        text: grapheme,
      );
      previousId = id;
      index++;
    }
    return DraftCrdtState._(nodes, epoch: epoch);
  }

  /// Читает состояние из JSON. Битое или чужое значение читается как пустое:
  /// черновик должен открываться, даже если CRDT-запись повреждена.
  factory DraftCrdtState.fromJson(Object? json) {
    final raw = json is String ? _tryDecode(json) : json;
    if (raw is! Map) return DraftCrdtState.empty();
    final nodesJson = raw['nodes'];
    if (nodesJson is! List) return DraftCrdtState.empty();
    final rawEpoch = raw['epoch'];
    final epoch = rawEpoch is num && rawEpoch.isFinite && rawEpoch >= 0
        ? rawEpoch.toInt()
        : 0;
    final nodes = <String, DraftCrdtNode>{};
    for (final item in nodesJson) {
      if (item is! List || item.length < 4) continue;
      final id = item.first;
      final origin = item[1];
      final key = item[2];
      final text = item[3];
      if (id is! String || id.isEmpty) continue;
      if (key is! String || key.isEmpty || text is! String) continue;
      if (origin != null && origin is! String) continue;
      final deleted = item.length > 4 && item[4] == true;
      nodes[id] = DraftCrdtNode(
        id: id,
        origin: origin as String?,
        key: key,
        text: text,
        deleted: deleted,
      );
    }
    return DraftCrdtState._(nodes, epoch: epoch);
  }

  static Object? _tryDecode(String raw) {
    if (raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  /// Эпоха истории. Меняется только при пересборке состояния: после этого
  /// старые id означают уже другие символы, и два состояния разных эпох
  /// сливать нельзя. Обычные правки и слияния эпоху не меняют.
  final int epoch;

  final Map<String, DraftCrdtNode> _nodes;
  String? _cachedText;

  /// Нет ни одного символа, включая надгробия.
  bool get isEmpty => _nodes.isEmpty;

  /// Видимый текст черновика.
  String get text => _cachedText ??= _materialize(includeDeleted: false);

  /// Пора ли пересобрать историю.
  ///
  /// Пустой текст сжимается всегда: надгробия больше некому использовать.
  /// Непустой — только когда узлов много и хотя бы половина из них удалена.
  /// Порог нужен, чтобы компакция не срабатывала на каждый ввод и не
  /// заставляла клиентов постоянно переносить правки на новую эпоху.
  bool needsCompaction(int maxNodes) {
    if (_nodes.isEmpty) return false;
    var deleted = 0;
    for (final node in _nodes.values) {
      if (node.deleted) deleted++;
    }
    // Все символы удалены: видимого текста нет, надгробия не нужны.
    if (deleted == _nodes.length) return true;
    if (_nodes.length <= maxNodes) return false;
    return deleted * 2 >= _nodes.length;
  }

  /// Пересобирает состояние из видимого текста в новой эпохе.
  ///
  /// Старые узлы и надгробия исчезают, поэтому состояние обрезается до
  /// текущего текста. Клиенты обязаны не сливать его со своими старыми
  /// узлами, а перенести на него локальные несохранённые правки.
  DraftCrdtState compacted() => text.isEmpty
      ? DraftCrdtState.empty(epoch: epoch + 1)
      : DraftCrdtState.fromText(text, epoch: epoch + 1);

  /// Все символы, включая надгробия, в порядке текста.
  List<DraftCrdtNode> get nodes => _ordered(_nodes.values);

  String _materialize({required bool includeDeleted}) {
    final buffer = StringBuffer();
    for (final node in _ordered(_nodes.values)) {
      if (includeDeleted || !node.deleted) buffer.write(node.text);
    }
    return buffer.toString();
  }

  /// Обходит дерево в порядке текста.
  ///
  /// Оригинал, которого нет в состоянии, считается корнем: такой символ не
  /// должен исчезать до того, как придёт его предшественник. Когда
  /// предшественник появится, тот же расчет перенесёт ребёнка на место.
  ///
  /// Обход намеренно итеративный: дерево линейного черновика вырождается в
  /// цепочку, и рекурсия по символам переполняла бы стек на длинном тексте.
  static List<DraftCrdtNode> _ordered(Iterable<DraftCrdtNode> nodes) {
    final known = <String>{for (final node in nodes) node.id};
    final children = <String?, List<DraftCrdtNode>>{};
    for (final node in nodes) {
      final origin = node.origin != null && known.contains(node.origin)
          ? node.origin
          : null;
      children.putIfAbsent(origin, () => []).add(node);
    }
    for (final list in children.values) {
      list.sort(_compareSiblings);
    }
    final result = <DraftCrdtNode>[];
    final visited = <String>{};
    final stack = <DraftCrdtNode>[];
    final roots = children[null] ?? const <DraftCrdtNode>[];
    for (var i = roots.length - 1; i >= 0; i--) {
      stack.add(roots[i]);
    }
    while (stack.isNotEmpty) {
      final node = stack.removeLast();
      if (!visited.add(node.id)) continue;
      result.add(node);
      final descendants = children[node.id];
      if (descendants == null) continue;
      for (var i = descendants.length - 1; i >= 0; i--) {
        stack.add(descendants[i]);
      }
    }
    return result;
  }

  static int _compareSiblings(DraftCrdtNode a, DraftCrdtNode b) {
    final byKey = a.key.compareTo(b.key);
    return byKey != 0 ? byKey : a.id.compareTo(b.id);
  }

  /// Объединяет это состояние с [other].
  ///
  /// Возвращает новое состояние; исходные не меняются. Одинаковые
  /// идентификаторы считаются одним символом, а надгробие одного побеждает:
  /// удаление нельзя «воскресить» запоздавшей вставкой.
  ///
  /// Состояния разных эпох сливать нельзя: id и ссылки на предшественников в
  /// них означают разные символы. Вызывающий обязан сначала выбрать эпоху и,
  /// если нужно, перенести локальную правку на новое состояние.
  DraftCrdtState merge(DraftCrdtState other) {
    if (identical(this, other)) return this;
    if (other.epoch != epoch) {
      throw ArgumentError(
        'cannot merge draft CRDT states from epochs $epoch and ${other.epoch}',
      );
    }
    final merged = Map<String, DraftCrdtNode>.of(_nodes);
    var changed = false;
    for (final entry in other._nodes.entries) {
      final existing = merged[entry.key];
      if (existing == null) {
        merged[entry.key] = entry.value;
        changed = true;
      } else if (!existing.deleted && entry.value.deleted) {
        merged[entry.key] = existing.copyWith(deleted: true);
        changed = true;
      }
    }
    if (!changed) return this;
    return DraftCrdtState._(merged, epoch: epoch);
  }

  /// Применяет локальную правку текста и возвращает новое состояние.
  ///
  /// [oldText] — то, что пользователь видел до правки. Расхождение с
  /// [newText] превращается в удаления и вставки; вставки подписываются сайтом
  /// [siteId] и получают следующие номера. Если тексты совпали, возвращает
  /// это же состояние.
  DraftCrdtState editText(
    String oldText,
    String newText, {
    required String siteId,
  }) {
    if (oldText == newText) return this;
    final oldGraphemes = oldText.characters.toList(growable: false);
    final newGraphemes = newText.characters.toList(growable: false);
    final prefix = _commonPrefix(oldGraphemes, newGraphemes);
    final suffix = _commonSuffix(oldGraphemes, newGraphemes, prefix: prefix);
    final oldMiddleEnd = oldGraphemes.length - suffix;
    final newMiddleEnd = newGraphemes.length - suffix;

    final visible = _ordered(_nodes.values)
        .where((node) => !node.deleted)
        .toList(growable: false);
    if (visible.length != oldGraphemes.length) {
      // Состояние и текст разошлись (например, битая запись). Это не повод
      // терять ввод: начинаем с текста, который видит пользователь, сохраняя
      // эпоху: пересборка внутри той же истории не меняет её границы.
      return DraftCrdtState.fromText(newText, site: siteId, epoch: epoch);
    }

    final merged = Map<String, DraftCrdtNode>.of(_nodes);
    for (var i = prefix; i < oldMiddleEnd; i++) {
      final node = visible[i];
      merged[node.id] = node.copyWith(deleted: true);
    }

    var counter = _nextCounter(siteId);
    final left = prefix > 0 ? visible[prefix - 1] : null;
    // Первый символ вставки должен оказаться сразу после [left] и до всех
    // его уже существующих веток. Ключ ребёнка сравнивается только с ключами
    // других детей [left], поэтому нижняя граница — начало списка детей, а не
    // ключ самого [left]: уровни дерева не должны влиять друг на друга.
    var parentId = left?.id;
    var previousId = parentId;
    String? previousKey;
    final minChildKey = _minChildKey(parentId);
    for (var i = prefix; i < newMiddleEnd; i++) {
      final key = previousId == parentId
          ? _keyBetween(null, minChildKey)
          : _keyBetween(previousKey, null);
      final id = '$siteId:$counter';
      counter++;
      merged[id] = DraftCrdtNode(
        id: id,
        origin: previousId,
        key: key,
        text: newGraphemes[i],
      );
      previousId = id;
      previousKey = key;
    }
    return DraftCrdtState._(merged, epoch: epoch);
  }

  /// Минимальный ключ среди прямых детей [origin].
  ///
  /// Дети с отсутствующим оригиналом считаются корневыми, как и при обходе.
  String? _minChildKey(String? origin) {
    String? min;
    for (final node in _nodes.values) {
      final parent = node.origin != null && _nodes.containsKey(node.origin)
          ? node.origin
          : null;
      if (parent != origin) continue;
      if (min == null || node.key.compareTo(min) < 0) min = node.key;
    }
    return min;
  }

  /// Следующий свободный номер для [siteId].
  int _nextCounter(String siteId) {
    var max = -1;
    for (final id in _nodes.keys) {
      final index = id.lastIndexOf(':');
      if (index <= 0) continue;
      if (id.substring(0, index) != siteId) continue;
      final counter = int.tryParse(id.substring(index + 1));
      if (counter != null && counter > max) max = counter;
    }
    return max + 1;
  }

  /// Компактное JSON-представление:
  /// `{"epoch": N, "nodes": [[id, origin, key, text, deleted]]}`.
  ///
  /// Массив короче объектов и не содержит служебных ключей на каждый символ:
  /// состояние уходит на сервер при каждом всплеске набора.
  Map<String, Object?> toJson() => {
    'epoch': epoch,
    'nodes': [
      for (final node in _sortedForEncoding())
        [node.id, node.origin, node.key, node.text, if (node.deleted) true],
    ],
  };

  String encode() => jsonEncode(toJson());

  List<DraftCrdtNode> _sortedForEncoding() =>
      _nodes.values.toList()..sort((a, b) => a.id.compareTo(b.id));

  @override
  bool operator ==(Object other) =>
      other is DraftCrdtState && other.encode() == encode();

  @override
  int get hashCode => encode().hashCode;
}

/// Локальный документ черновика: состояние, сайт и счётчик ревизии сервера.
///
/// [revision] — последняя известная ревизия сервера. Она нужна не для
/// разрешения конфликтов (его делает слияние), а чтобы понять, что пришло
/// новое состояние. [localVersion] растёт только от локальных правок: по нему
/// видно, успел ли пользователь напечатать во время отправки.
final class DraftCrdtDocument {
  factory DraftCrdtDocument({
    required String siteId,
    required DraftCrdtState state,
    int revision = 0,
  }) => DraftCrdtDocument._(siteId, state, revision);

  DraftCrdtDocument._(this.siteId, this._state, this.revision)
    : _baseText = _state.text;

  final String siteId;
  DraftCrdtState _state;
  int revision;
  int localVersion = 0;

  /// Текст серверного состояния, на которое опираются локальные правки.
  ///
  /// Нужен при сжатии пустого черновика: без него нельзя отличить уже
  /// сохранённый текст (его удаление с другого устройства должно победить)
  /// от локальной несохранённой вставки (её надо сохранить).
  String _baseText;

  DraftCrdtState get state => _state;

  String get text => _state.text;

  /// Эпоха истории текущего состояния.
  int get epoch => _state.epoch;

  /// Применяет локальную правку. `true` — текст действительно изменился.
  bool applyText(String text) {
    final current = _state.text;
    final next = _state.editText(current, text, siteId: siteId);
    // `editText` возвращает это же состояние, когда тексты совпали, поэтому
    // отдельное сравнение `next == _state` не нужно: оно сериализовало бы
    // всё состояние на каждое нажатие.
    if (identical(next, _state)) return false;
    _state = next;
    localVersion++;
    return true;
  }

  /// Переносит локальную несохранённую правку на серверный текст.
  ///
  /// [base] — текст, который сервер уже точно учёл. Если локальный текст
  /// совпадает с базой, правок нет и нужен серверный текст. Если он уже
  /// совпадает с серверным, сервер успел применить нашу правку (например,
  /// ответ потерялся) — повторять её нельзя, иначе символ удвоится.
  String _rebasePending(String remoteText, {required String base}) {
    final local = _state.text;
    if (local == base || local == remoteText) return remoteText;
    return rebaseDraftEdit(base: base, local: local, remote: remoteText);
  }

  /// Принимает состояние с сервера. `true` — видимый текст изменился.
  ///
  /// Состояние с другой эпохой — это пересобранная история: узлы и id в ней
  /// означают другие символы, поэтому слияние запрещено. Серверный текст
  /// становится новым основанием, а локальная несохранённая правка
  /// переносится на него через [rebaseDraftEdit]. Сохранённый локальный текст
  /// при этом не воскрешается: его мог удалить другой экран.
  ///
  /// [accepted] и [sentText] описывают последнюю отправку этого документа.
  /// Если сервер подтвердил слияние, присланное уже входит в [remote], и
  /// переносить нужно только ввод после [sentText]. Без подтверждения (и для
  /// снимков без ответа на нашу запись) основанием остаётся сохранённый текст:
  /// иначе уже слитые символы вставились бы второй раз.
  ///
  /// Состояние с меньшей эпохой — устаревшее; оно игнорируется.
  bool absorb(
    DraftCrdtState remote, {
    required int revision,
    bool accepted = false,
    String? sentText,
  }) {
    assert(!accepted || sentText != null, 'accepted requires sentText');
    final before = _state.text;
    if (remote.epoch < _state.epoch) return false;
    if (remote.epoch > _state.epoch) {
      if (revision > this.revision) this.revision = revision;
      final base = accepted ? (sentText ?? _baseText) : _baseText;
      final rebased = _rebasePending(remote.text, base: base);
      _state = remote;
      if (rebased != remote.text) {
        _state = _state.editText(remote.text, rebased, siteId: siteId);
        localVersion++;
      }
      _baseText = remote.text;
      return _state.text != before;
    }
    if (remote.isEmpty) {
      if (revision < this.revision) return false;
      if (revision > this.revision) this.revision = revision;
      final pending = _rebasePending('', base: _baseText);
      final epoch = _state.epoch;
      _state = DraftCrdtState.empty(epoch: epoch);
      if (pending.isNotEmpty) {
        // Сервер пуст, а локальная правка ещё не сохранена: переносим только
        // её, а не весь локальный текст. Возвращать весь текст нельзя: так
        // удаление, сделанное на другом устройстве, отменилось бы.
        _state = _state.editText('', pending, siteId: siteId);
        localVersion++;
      }
      _baseText = '';
      return _state.text != before;
    }
    final isNewest = revision >= this.revision;
    if (revision > this.revision) this.revision = revision;
    _state = _state.merge(remote);
    if (isNewest) _baseText = remote.text;
    return _state.text != before;
  }

  /// Убирает расхождение между состоянием и текстом, который видит
  /// пользователь. Нужен только при повреждённой записи или старом сервере,
  /// который не хранит CRDT.
  ///
  /// Идентификаторы строятся каноническими `base:N`, как миграция на сервере:
  /// если провизорное состояние всё же уйдёт в слияние, общий текст не
  /// удвоится. Локальный [siteId] здесь не подходит — он был бы вторым
  /// комплектом тех же символов.
  void resetFromText(String text) {
    _state = DraftCrdtState.fromText(text, epoch: _state.epoch);
    _baseText = text;
    localVersion++;
  }
}

/// Курсор другого устройства в общем черновике.
final class DraftCursor {
  const DraftCursor({
    required this.chatId,
    required this.sessionId,
    required this.deviceName,
    required this.offset,
    this.selectionEnd,
    required this.updatedAt,
    this.own = false,
  });

  final String chatId;

  /// Непрозрачный идентификатор соединения.
  ///
  /// Это fingerprint, а не секрет клиентской сессии: сырой id позволил бы
  /// другому окну выдать себя за это соединение. Значение используется только
  /// как ключ и seed цвета.
  final String sessionId;

  final String deviceName;

  /// Смещение каретки в code units, как его понимает TextField.
  final int offset;

  /// Конец выделения. Null — курсор без выделения.
  final int? selectionEnd;

  final DateTime updatedAt;

  /// Курсор этого же соединения. Сервер помечает его, чтобы окно не рисовало
  /// собственную каретку второй раз.
  final bool own;

  DraftCursor copyWith({
    String? chatId,
    String? sessionId,
    String? deviceName,
    int? offset,
    int? selectionEnd,
    DateTime? updatedAt,
    bool? own,
  }) => DraftCursor(
    chatId: chatId ?? this.chatId,
    sessionId: sessionId ?? this.sessionId,
    deviceName: deviceName ?? this.deviceName,
    offset: offset ?? this.offset,
    selectionEnd: selectionEnd ?? this.selectionEnd,
    updatedAt: updatedAt ?? this.updatedAt,
    own: own ?? this.own,
  );

  @override
  bool operator ==(Object other) =>
      other is DraftCursor &&
      other.chatId == chatId &&
      other.sessionId == sessionId &&
      other.deviceName == deviceName &&
      other.offset == offset &&
      other.selectionEnd == selectionEnd &&
      other.updatedAt == updatedAt &&
      other.own == own;

  @override
  int get hashCode => Object.hash(
    chatId,
    sessionId,
    deviceName,
    offset,
    selectionEnd,
    updatedAt,
    own,
  );
}

/// Событие «черновик изменился на сервере».
final class DraftCrdtUpdate {
  const DraftCrdtUpdate({
    required this.chatId,
    required this.revision,
    required this.draftRevision,
    required this.state,
  });

  final String chatId;

  /// Ревизия CRDT-состояния.
  final int revision;

  /// Ревизия привычного текста черновика, с которой пришло состояние.
  ///
  /// Клиент не поднимает по ней свою ревизию вложений: событие не содержит
  /// вложений, и такой подъём скрыл бы чужую правку. Вложения и ревизию
  /// приносит следующий снимок; если локальные вложения уже ждут записи,
  /// сервер ответит `409`, и конфликт сравнивается по самим вложениям.
  final int draftRevision;

  final DraftCrdtState state;
}

/// Событие «курсор другого окна сдвинулся».
typedef DraftPresenceUpdate = DraftCursor;

/// Событие «окно больше не редактирует черновик».
final class DraftPresenceLeft {
  const DraftPresenceLeft({required this.chatId, required this.sessionId});

  final String chatId;
  final String sessionId;
}

// ---- дробные ключи ---------------------------------------------------------

/// Алфавит позиций. Порядок символов задаёт порядок текста.
const _keyDigits = '0123456789abcdefghijklmnopqrstuvwxyz';

/// Ключ строго между [a] и [b].
///
/// `null` означает границу: начало или конец списка детей. Ключи никогда не
/// заканчиваются нулём, поэтому между любыми двумя соседями всегда можно
/// вставить ещё один. Одновременные вставки в один промежуток могут получить
/// одинаковый ключ — порядок тогда решает id символа.
String _keyBetween(String? a, String? b) {
  if (a != null && b != null && a.compareTo(b) >= 0) {
    // Повреждённое состояние: не падаем и не зацикливаемся, а даём ключ
    // после левого. Следующая правка перестроит порядок.
    return '$a${_keyDigits[_keyDigits.length ~/ 2]}';
  }
  return _midpoint(a ?? '', b);
}

/// Середина между [a] и [b] в лексикографическом порядке.
///
/// `null` у [b] означает конец списка. Функция итеративная: ключ в худшем
/// случае состоит из многих цифр, и рекурсия по ним переполняла бы стек.
String _midpoint(String a, String? b) {
  var aStart = 0;
  var bStart = 0;
  var right = b;
  final prefix = StringBuffer();
  while (true) {
    final aLength = a.length - aStart;
    final bLength = right == null ? 0 : right.length - bStart;
    if (right != null && _compareSlices(a, aStart, right, bStart) >= 0) {
      // Повреждённое состояние: не падаем и не зацикливаемся, а даём ключ
      // после левой границы.
      prefix
        ..write(a.substring(aStart))
        ..write(_keyDigits[_keyDigits.length ~/ 2]);
      return prefix.toString();
    }
    if (right != null) {
      var shared = 0;
      while (shared < bLength &&
          (shared < aLength ? a[aStart + shared] : '0') ==
              right[bStart + shared]) {
        shared++;
      }
      if (shared > 0) {
        // Отсутствующие цифры [a] считаем нулями: лексикографически так и
        // есть. Без этого `midpoint('', '0i')` возвращал бы готовую `'0'`,
        // после которой вставить в начало уже некуда.
        prefix.write(right.substring(bStart, bStart + shared));
        aStart += shared;
        if (aStart > a.length) aStart = a.length;
        bStart += shared;
        continue;
      }
    }
    final digitA = aLength == 0 ? 0 : _digitOf(a[aStart]);
    final digitB = right == null ? _keyDigits.length : _digitOf(right[bStart]);
    if (digitB - digitA > 1) {
      prefix.write(_keyDigits[(digitA + digitB) ~/ 2]);
      return prefix.toString();
    }
    if (right != null && bLength > 1) {
      prefix.write(right[bStart]);
      return prefix.toString();
    }
    if (right != null && digitB == _keyDigits.length) {
      prefix.write(a.substring(aStart));
      return prefix.toString();
    }
    prefix.write(_keyDigits[digitA]);
    if (aLength > 0) aStart++;
    right = null;
    bStart = 0;
  }
}

/// Лексикографически сравнивает суффиксы [a] и [b] без создания подстрок.
int _compareSlices(String a, int aStart, String b, int bStart) {
  var left = aStart;
  var right = bStart;
  while (left < a.length && right < b.length) {
    final difference = a.codeUnitAt(left) - b.codeUnitAt(right);
    if (difference != 0) return difference;
    left++;
    right++;
  }
  if (left < a.length) return 1;
  if (right < b.length) return -1;
  return 0;
}

int _digitOf(String char) {
  final index = _keyDigits.indexOf(char);
  return index < 0 ? _keyDigits.length : index;
}

int _commonPrefix(List<String> a, List<String> b) {
  final limit = a.length < b.length ? a.length : b.length;
  var index = 0;
  while (index < limit && a[index] == b[index]) {
    index++;
  }
  return index;
}

int _commonSuffix(List<String> a, List<String> b, {required int prefix}) {
  final limit = (a.length < b.length ? a.length : b.length) - prefix;
  var index = 0;
  while (index < limit && a[a.length - 1 - index] == b[b.length - 1 - index]) {
    index++;
  }
  return index;
}

/// Накладывает локальную правку [local], сделанную относительно [base], на
/// текст [remote], изменённый другим устройством.
///
/// Правка восстанавливается по общему префиксу и суффиксу [base]/[local].
/// Если она целиком лежит в общем префиксе или суффиксе [base]/[remote], то
/// переносится точно: чужие символы остаются на месте. Если правка пересекает
/// расходящуюся середину, точное место неизвестно, поэтому новый текст
/// вставляется в начало расхождения, а [remote] не удаляется: так чужие
/// символы не теряются даже при одновременной правке одного места.
String rebaseDraftEdit({
  required String base,
  required String local,
  required String remote,
}) {
  if (base == local) return remote;
  if (base == remote) return local;
  final baseGraphemes = base.characters.toList(growable: false);
  final localGraphemes = local.characters.toList(growable: false);
  final remoteGraphemes = remote.characters.toList(growable: false);
  final prefix = _commonPrefix(baseGraphemes, localGraphemes);
  final suffix = _commonSuffix(baseGraphemes, localGraphemes, prefix: prefix);
  final oldEnd = baseGraphemes.length - suffix;
  final inserted = localGraphemes.sublist(
    prefix,
    localGraphemes.length - suffix,
  );
  final remotePrefix = _commonPrefix(baseGraphemes, remoteGraphemes);
  final remoteSuffix = _commonSuffix(
    baseGraphemes,
    remoteGraphemes,
    prefix: remotePrefix,
  );
  final int start;
  final int end;
  if (oldEnd <= remotePrefix) {
    // Правка целиком в общей части: позиции совпадают.
    start = prefix;
    end = oldEnd;
  } else if (prefix >= baseGraphemes.length - remoteSuffix) {
    // Правка целиком в общем хвосте: он сдвинут на разницу длин.
    final delta = remoteGraphemes.length - baseGraphemes.length;
    start = prefix + delta;
    end = oldEnd + delta;
  } else {
    start = remotePrefix;
    end = remotePrefix;
  }
  return [
    ...remoteGraphemes.sublist(0, start),
    ...inserted,
    ...remoteGraphemes.sublist(end),
  ].join();
}
