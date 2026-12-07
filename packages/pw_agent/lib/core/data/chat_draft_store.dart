import 'dart:async';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/draft_persistence.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:uuid/uuid.dart';

/// Вид черновика, для которого возник конфликт.
enum DraftConflictKind { draft, messageEdits }

/// Один конфликт: локальная версия не перезаписывается серверной молча.
final class DraftConflict {
  const DraftConflict({
    required this.chatId,
    required this.kind,
    required this.remoteRevision,
    this.local,
    this.remote,
    this.localEdits,
    this.remoteEdits,
    this.textMerged = false,
  });

  final String chatId;
  final DraftConflictKind kind;

  /// Ревизия, которую сервер считает актуальной. С ней сохраняется
  /// выбранный локальный вариант.
  final int remoteRevision;

  final ChatDraft? local;
  final ChatDraft? remote;
  final Map<String, ChatDraft>? localEdits;
  final Map<String, ChatDraft>? remoteEdits;

  /// Текст уже слит CRDT, поэтому выбор касается только вложений и
  /// упоминаний.
  ///
  /// При `false` конфликт относится к тексту целиком: так выглядит backend
  /// без CRDT или старый демон. Текст баннера и последствия кнопок в этих
  /// случаях разные, и смешивать их нельзя.
  final bool textMerged;
}

/// Черновики полей ввода и неотправленных правок по чатам. Актуальная версия держится в памяти:
/// переключение чата и создание нового читают её сразу, без ожидания БД. В БД запись идёт с небольшой
/// задержкой, пока пользователь печатает, и сразу при закрытии чата, переносе и выходе из приложения.
@lazySingleton
class ChatDraftStore {
  ChatDraftStore(this._chats) {
    _subscribeCollaboration(_chats);
  }

  /// Черновик без backend'а: нужен в daemon-режиме до привязки профиля.
  ChatDraftStore.unbound() : _chats = const _NoopDraftPersistence();

  DraftPersistence _chats;

  final _drafts = <String, ChatDraft>{};
  final _edits = <String, Map<String, ChatDraft>>{};
  final _draftRevisions = <String, int>{};
  final _editRevisions = <String, int>{};
  final _dirty = <String>{};
  final _editsDirty = <String>{};

  /// Черновик из попытки, ответ на которую потерян.
  ///
  /// Он мог уже записаться на сервере. При следующем конфликте сверяем
  /// серверную версию с этим снимком, а не с текущим текстом: пока ответ
  /// терялся, пользователь мог продолжить печатать.
  final _unconfirmedDrafts = <String, ChatDraft>{};
  final _unconfirmedEdits = <String, Map<String, ChatDraft>>{};

  /// CRDT-документы текста. Живут рядом с [ChatDraft]: вложения и упоминания
  /// по-прежнему разрешаются ревизией, а символы сливаются автоматически.
  final _crdt = <String, DraftCrdtDocument>{};
  final _crdtDirty = <String>{};

  /// Состояние построено из текста списка, а не получено с сервера.
  ///
  /// Идентификаторы `base:N` у такого состояния совпадают с миграцией на
  /// сервере, но не с настоящими id уже отредактированного черновика. Когда
  /// приходит полный снимок, провизорное состояние заменяется, а не
  /// сливается: иначе символы удвоились бы.
  final _crdtProvisional = <String>{};

  /// Текст, из которого построено провизорное состояние.
  ///
  /// По нему восстанавливается локальная правка, сделанная во время загрузки
  /// полного чата: она накладывается на серверный снимок как замена, а не
  /// переписывает весь текст целиком. Иначе чужие символы, пришедшие в
  /// снимке, стали бы надгробиями.
  final _crdtProvisionalBase = <String, String>{};

  /// Сайт этого окна. Новый на каждый экземпляр хранилища: после перезапуска
  /// старые неподтверждённые символы не должны получить те же id.
  final _crdtSiteId = const Uuid().v4();

  /// Чаты, для которых слияние CRDT сейчас в полёте.
  ///
  /// Ответ на запрос несёт состояние, в котором уже учтено отправленное, и
  /// сам переносит поздний ввод. Снимок или SSE-событие, пришедшие раньше
  /// ответа, об этом не знают и вставили бы отправленное второй раз.
  final _crdtSending = <String>{};

  /// Вложения и упоминания, которые последний раз пришли с сервера или были
  /// им приняты.
  ///
  /// Нужны, чтобы отличить настоящий конфликт вложений от ревизии, поднятой
  /// слиянием текста: во втором случае серверные вложения не менялись, и
  /// локальную правку можно просто сохранить, не показывая баннер.
  final _serverParts =
      <
        String,
        ({List<AttachmentRef> attachments, List<MentionRef> mentions})
      >{};

  /// Backend ответил, что CRDT-маршрута нет: старый демон или 501.
  ///
  /// После этого текст снова сохраняется полным снимком через `PUT /draft`, и
  /// CRDT-запросы не повторяются. Флаг сбрасывается при смене backend'а.
  var _crdtUnsupported = false;

  /// Backend не знает маршрута курсоров черновика. Как и с CRDT, повторять
  /// заведомо отсутствующий запрос на каждое движение каретки не нужно.
  var _presenceUnsupported = false;

  final _textChanges = StreamController<String>.broadcast();
  final _cursorChanges = StreamController<List<DraftCursor>>.broadcast();
  final _cursors = <String, Map<String, DraftCursor>>{};
  final _cursorExpiry = <String, Timer>{};

  /// Позиции каретки, которые ждут отправки. Присутствие не критично, поэтому
  /// запросы склеиваются и не задерживают запись черновика.
  final _pendingCursors = <String, ({int offset, int? selectionEnd})>{};
  Timer? _cursorTimer;
  static const _cursorDelay = Duration(milliseconds: 250);
  static const _cursorTtl = Duration(seconds: 20);

  DraftCollaborationApi? _collaboration;
  StreamSubscription<DraftCrdtUpdate>? _crdtChangesSub;
  StreamSubscription<DraftPresenceUpdate>? _presenceSub;
  StreamSubscription<DraftPresenceLeft>? _presenceLeftSub;

  final _conflicts = <String, List<DraftConflict>>{};
  final _conflictChanges = StreamController<DraftConflict>.broadcast();
  Future<void>? _flushing;
  bool _flushAgain = false;

  /// Сколько раз подряд запись не удалась. Растёт только при сбое, сбрасывается
  /// при новой правке пользователя: иначе недоступный сервер получал бы запрос
  /// каждые полсекунды бесконечно.
  var _retryAttempt = 0;

  /// Конфликты, которые ждут решения пользователя. У чата может быть
  /// одновременно конфликт черновика и конфликт правок сообщений.
  Stream<DraftConflict> get conflicts => _conflictChanges.stream;

  /// Текст черновика изменился от другого устройства и уже слит локально.
  Stream<String> get textChanges => _textChanges.stream;

  /// Чужие курсоры открытого черновика. Список отсортирован по устройству.
  Stream<List<DraftCursor>> get cursorChanges => _cursorChanges.stream;

  /// Курсоры чата без устаревших записей.
  List<DraftCursor> cursorsOf(String chatId) {
    final now = DateTime.now();
    final map = _cursors[chatId];
    if (map == null) return const [];
    return [
      for (final cursor in map.values)
        if (now.difference(cursor.updatedAt) <= _cursorTtl) cursor,
    ]..sort((a, b) => a.deviceName.compareTo(b.deviceName));
  }

  /// Первый нерешённый конфликт чата (сначала черновик, затем правки).
  DraftConflict? conflictFor(String chatId) {
    final conflicts = _conflicts[chatId];
    return conflicts == null || conflicts.isEmpty ? null : conflicts.first;
  }

  DraftConflict? _conflictFor(String chatId, DraftConflictKind kind) {
    final conflicts = _conflicts[chatId];
    if (conflicts == null) return null;
    for (final conflict in conflicts) {
      if (conflict.kind == kind) return conflict;
    }
    return null;
  }

  void _removeConflict(String chatId, DraftConflictKind kind) {
    final conflicts = _conflicts[chatId];
    if (conflicts == null) return;
    conflicts.removeWhere((conflict) => conflict.kind == kind);
    if (conflicts.isEmpty) _conflicts.remove(chatId);
  }

  /// Привязывает хранилище к backend'у профиля: локальной БД или HTTP API.
  ///
  /// Незаписанный черновик предыдущего профиля отправляется в старый backend
  /// до переключения, иначе он мог бы уйти в чужой профиль.
  void bind(DraftPersistence backend) {
    if (identical(_chats, backend)) return;
    _unsubscribeCollaboration();
    final previous = _chats;
    _chats = backend;
    // У нового backend'а свои возможности и своё CRDT-хранилище.
    _crdtUnsupported = false;
    _presenceUnsupported = false;
    _subscribeCollaboration(backend);
    unawaited(
      _flushTo(previous).whenComplete(() {
        // Отказ старого backend'а не должен отключать CRDT у нового: при
        // переключении профиля флаг относится к тому backend'у, который
        // ответил, а не к текущему.
        if (!identical(_chats, previous)) _crdtUnsupported = false;
      }),
    );
  }

  void _subscribeCollaboration(DraftPersistence backend) {
    // ChatStore и DraftCollaborationApi — независимые контракты: старый
    // backend не обязан уметь живые курсоры, а новый реализует оба.
    final dynamic candidate = backend;
    if (candidate is! DraftCollaborationApi) return;
    final collaboration = candidate;
    _collaboration = collaboration;
    _crdtChangesSub = collaboration.draftCrdtChanges.listen(_applyRemoteCrdt);
    _presenceSub = collaboration.draftPresenceChanges.listen(_applyPresence);
    _presenceLeftSub = collaboration.draftPresenceLeft.listen(_dropPresence);
  }

  void _unsubscribeCollaboration() {
    unawaited(_crdtChangesSub?.cancel());
    unawaited(_presenceSub?.cancel());
    unawaited(_presenceLeftSub?.cancel());
    _crdtChangesSub = null;
    _presenceSub = null;
    _presenceLeftSub = null;
    _collaboration = null;
  }

  Timer? _timer;

  static const _saveDelay = Duration(milliseconds: 500);

  /// Пауза перед повтором после сбоя: растёт вдвое и упирается в [_retryMaxDelay].
  static const _retryBaseDelay = Duration(seconds: 2);
  static const _retryMaxDelay = Duration(seconds: 30);
  static const _maxRetryShift = 4;

  /// Черновик чата из памяти. Если в памяти его нет — из [fallback] (запись из списка чатов).
  ChatDraft of(String chatId, {Chat? fallback}) =>
      _drafts[chatId] ?? fallback?.draft ?? ChatDraft.empty;

  /// Запоминает черновик и правки из записи чата, если в памяти их ещё нет
  /// или серверная версия новее.
  ///
  /// Возвращает true, если изменился сам черновик или набор правок. Этим
  /// пользуется открытие чата: если серверная версия новее, поле ввода нужно
  /// переписать, даже когда запись в памяти уже была.
  bool prime(String chatId, Chat? stored) {
    if (stored == null) return false;
    _updateConflictRemote(chatId, stored);
    final crdtChanged = _supportsCrdt && _absorbStoredCrdt(chatId, stored);
    if (crdtChanged) _applyDocText(chatId);
    final draftRevision = _draftRevisions[chatId];
    final editRevision = _editRevisions[chatId];
    final draftDirty = _dirty.contains(chatId);
    final editsDirty = _editsDirty.contains(chatId);
    final draftConflict = _conflictFor(chatId, DraftConflictKind.draft);
    final editsConflict = _conflictFor(chatId, DraftConflictKind.messageEdits);
    var changed = crdtChanged;
    if (draftConflict == null &&
        !draftDirty &&
        (crdtChanged ||
            draftRevision == null ||
            stored.draftRevision > draftRevision)) {
      final next = ChatDraft(
        text: _docText(chatId) ?? stored.draft.text,
        attachments: stored.draft.attachments,
        mentions: stored.draft.mentions,
      );
      if (_drafts[chatId] != next) changed = true;
      _drafts[chatId] = next;
      _draftRevisions[chatId] = stored.draftRevision;
      _recordServerParts(chatId, next);
    }
    if (editsConflict == null &&
        !editsDirty &&
        (editRevision == null || stored.messageEditsRevision > editRevision)) {
      if (!_sameEdits(_edits[chatId], stored.messageEdits)) changed = true;
      _edits[chatId] = stored.messageEdits;
      _editRevisions[chatId] = stored.messageEditsRevision;
    }
    if (!_drafts.containsKey(chatId)) {
      _drafts[chatId] =
          draftConflict?.local ??
          ChatDraft(
            text: _docText(chatId) ?? stored.draft.text,
            attachments: stored.draft.attachments,
            mentions: stored.draft.mentions,
          );
      if (draftConflict == null) _recordServerParts(chatId, _drafts[chatId]!);
      changed = true;
    }
    if (!_edits.containsKey(chatId)) {
      _edits[chatId] = editsConflict?.localEdits ?? stored.messageEdits;
      changed = true;
    }
    _draftRevisions.putIfAbsent(chatId, () => stored.draftRevision);
    _editRevisions.putIfAbsent(chatId, () => stored.messageEditsRevision);
    return changed;
  }

  /// Подтягивает CRDT-состояние из записи чата.
  ///
  /// Если сервер прислал только текст (список чатов, старый демон), состояние
  /// строится каноническими `base:N` и считается провизорным. Такое состояние
  /// нельзя сливать с сервером: его id относятся к тексту списка. Оно живёт до
  /// полного снимка, а набранное локально сохраняется полным снимком и затем
  /// переносится на настоящий снимок через [rebaseDraftEdit].
  bool _absorbStoredCrdt(String chatId, Chat stored) {
    if (_crdtSending.contains(chatId)) {
      // В полёте слияние: его ответ несёт состояние, где учтено и наше
      // отправленное, и чужое. Снимок мог быть прочитан до слияния и не
      // знает, что отправленные символы уже на сервере.
      return false;
    }
    final remote = stored.draftCrdt;
    final doc = _crdt[chatId];
    // Снимок из прошлой эпохи описывает уже другую историю. Он не должен
    // откатывать текущий документ, даже если текст в нём отличается.
    if (doc != null && remote != null && remote.epoch < doc.epoch) {
      return false;
    }
    final untracked = remote == null || remote.text != stored.draft.text;
    if (untracked) {
      // Старый сервер или список чатов без состояния: единственный источник
      // текста — сама запись. Локальные несохранённые символы не трогаем.
      // Более старая ревизия не должна откатывать уже слитый текст.
      final knownDraftRevision = _draftRevisions[chatId];
      if (knownDraftRevision != null &&
          stored.draftRevision < knownDraftRevision) {
        return false;
      }
      if (doc == null) {
        _crdt[chatId] = DraftCrdtDocument(
          siteId: _crdtSiteId,
          state: DraftCrdtState.fromText(stored.draft.text),
          revision: stored.draftCrdtRevision,
        );
        _markProvisional(chatId, stored.draft.text);
        return false;
      }
      final hasLocal = _dirty.contains(chatId) || _crdtDirty.contains(chatId);
      if (!hasLocal && doc.text != stored.draft.text) {
        doc
          ..resetFromText(stored.draft.text)
          ..revision = stored.draftCrdtRevision;
        _markProvisional(chatId, stored.draft.text);
        return true;
      }
      return false;
    }
    if (doc == null) {
      // Снимок мог быть прочитан до последней записи этого окна. Строить из
      // него документ нельзя: текст снимка не совпадёт с серверным, и первое
      // же слияние увидит расхождение как чужие правки. Ждём свежий снимок,
      // а пока сохраняем полным текстом.
      final knownDraftRevision = _draftRevisions[chatId];
      final localText = _drafts[chatId]?.text;
      final hasLocal = _dirty.contains(chatId) || _crdtDirty.contains(chatId);
      final textUnsynced =
          hasLocal && localText != null && localText != remote.text;
      if (textUnsynced ||
          (knownDraftRevision != null &&
              stored.draftRevision < knownDraftRevision)) {
        return false;
      }
      _crdt[chatId] = DraftCrdtDocument(
        siteId: _crdtSiteId,
        state: remote,
        revision: stored.draftCrdtRevision,
      );
      _crdtProvisional.remove(chatId);
      _crdtProvisionalBase.remove(chatId);
      return false;
    }
    if (_crdtProvisional.remove(chatId)) {
      return _adoptRemote(chatId, remote, stored.draftCrdtRevision);
    }
    if (stored.draftCrdtRevision < doc.revision) return false;
    final version = doc.localVersion;
    final changed = doc.absorb(remote, revision: stored.draftCrdtRevision);
    if (doc.localVersion != version) {
      // Сжатие пустого состояния вернуло локальный текст в новый документ:
      // его нужно отправить заново.
      _crdtDirty.add(chatId);
      _scheduleEdit();
    }
    return changed;
  }

  /// Помечает состояние провизорным и запоминает текст-основу.
  void _markProvisional(String chatId, String baseText) {
    _crdtProvisional.add(chatId);
    _crdtProvisionalBase[chatId] = baseText;
  }

  /// Запоминает вложения и упоминания, с которыми локальный черновик сейчас
  /// совпадает с сервером.
  ///
  /// Обновляется только когда правка принята (сохранена или взята серверная):
  /// иначе «известная серверная версия» съехала бы на чужую, и следующий
  /// конфликт сравнивался бы не с тем снимком.
  void _recordServerParts(String chatId, ChatDraft draft) {
    _serverParts[chatId] = (
      attachments: List<AttachmentRef>.of(draft.attachments),
      mentions: List<MentionRef>.of(draft.mentions),
    );
  }

  /// Заменяет провизорное состояние настоящим снимком сервера.
  ///
  /// Если пользователь успел напечатать до загрузки полного чата, локальная
  /// правка восстанавливается относительно текста списка и накладывается на
  /// серверный снимок. Нельзя применять весь локальный текст как замену:
  /// символы, которые за это время добавило другое устройство, стали бы
  /// надгробиями. Путь нужен только на гонку загрузки.
  ///
  /// [localText] передаётся, когда вызывающий уже знает локальную версию, но
  /// грязные наборы успели снять с очереди (например, при разрешении
  /// конфликта полного снимка). Иначе локальный текст брался бы из документа
  /// и мог потеряться.
  bool _adoptRemote(
    String chatId,
    DraftCrdtState remote,
    int revision, {
    String? localText,
  }) {
    final previous = _crdt[chatId];
    final local = localText ?? previous?.text;
    final baseText = _crdtProvisionalBase.remove(chatId);
    final hasLocal =
        localText != null ||
        _dirty.contains(chatId) ||
        _crdtDirty.contains(chatId);
    final next = DraftCrdtDocument(
      siteId: _crdtSiteId,
      state: remote,
      revision: revision,
    );
    if (hasLocal && local != null && local != remote.text) {
      final rebased = baseText == null
          ? local
          : rebaseDraftEdit(base: baseText, local: local, remote: remote.text);
      if (next.applyText(rebased)) {
        _crdtDirty.add(chatId);
        _scheduleEdit();
      }
    }
    _crdt[chatId] = next;
    return local != null && next.text != local;
  }

  /// Новый черновик чата: сразу в памяти, в БД — с задержкой.
  ///
  /// Текст превращается в CRDT-правку относительно уже известного состояния;
  /// вложения и упоминания остаются обычным снимком и разрешаются ревизией.
  void update(String chatId, ChatDraft draft) {
    if (_drafts[chatId] == draft) return;
    final previous = _drafts[chatId];
    final doc = _supportsCrdt ? _crdt[chatId] : null;
    var text = draft.text;
    if (doc != null && draft.text != doc.text) {
      if (doc.applyText(draft.text)) _crdtDirty.add(chatId);
      text = doc.text;
    }
    final next = ChatDraft(
      text: text,
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
    if (previous == next) return;
    _drafts[chatId] = next;
    // При CRDT текст сохраняется отдельным слиянием. Полный снимок нужен
    // только вложениям, упоминаниям и старому backend'у без CRDT.
    final partsChanged =
        previous == null ||
        !_sameAttachments(previous.attachments, next.attachments) ||
        !_sameMentions(previous.mentions, next.mentions);
    final textTracked = doc != null || text == (previous?.text ?? '');
    if (!_supportsCrdt || !textTracked || partsChanged) {
      _dirty.add(chatId);
    }
    _scheduleEdit();
  }

  bool get _supportsCrdt {
    if (_crdtUnsupported) return false;
    final dynamic backend = _chats;
    return backend is DraftCrdtPersistence;
  }

  /// Текст CRDT-документа, если он относится к текущему backend'у.
  ///
  /// После отказа от CRDT или смены backend'а старые документы нельзя
  /// показывать как актуальный черновик: источником остаётся запись чата.
  String? _docText(String chatId) => _supportsCrdt ? _crdt[chatId]?.text : null;

  /// Неотправленные правки сообщений чата. Пустая карта, если их не было.
  Map<String, ChatDraft> editsOf(String chatId, {Chat? fallback}) =>
      _edits[chatId] ?? fallback?.messageEdits ?? const {};

  /// Черновик правки одного сообщения или null, если пользователь его не менял.
  ChatDraft? editOf(String chatId, String messageId) =>
      editsOf(chatId)[messageId];

  /// Запоминает правку сообщения. Пустой текст тоже хранится: пользователь мог стереть
  /// исходный текст и уйти, а потом вернуться к пустому полю.
  void updateEdit(String chatId, String messageId, ChatDraft draft) {
    final current = Map<String, ChatDraft>.of(_edits[chatId] ?? const {});
    if (current[messageId] == draft) return;
    current[messageId] = draft;
    _edits[chatId] = current;
    _editsDirty.add(chatId);
    _scheduleEdit();
  }

  /// Убирает правку: сообщение отправили или текст снова совпал с исходным.
  void removeEdit(String chatId, String messageId) {
    final current = _edits[chatId];
    if (current == null || !current.containsKey(messageId)) return;
    _edits[chatId] = Map<String, ChatDraft>.of(current)..remove(messageId);
    _editsDirty.add(chatId);
    _scheduleEdit();
  }

  void _schedule([Duration delay = _saveDelay]) {
    _timer?.cancel();
    _timer = Timer(delay, () => unawaited(flush()));
  }

  /// Отложенная запись после правки пользователя: короткая пауза, повторы
  /// сбрасываются — данные появились заново.
  void _scheduleEdit() {
    _retryAttempt = 0;
    _schedule();
  }

  /// Повтор после сбоя с удвоением паузы. Растущая задержка не даёт
  /// недоступному серверу получать запрос на каждое событие.
  void _scheduleRetry() {
    final shift = _retryAttempt > _maxRetryShift
        ? _maxRetryShift
        : _retryAttempt;
    final millis = _retryBaseDelay.inMilliseconds * (1 << shift);
    final delay = millis > _retryMaxDelay.inMilliseconds
        ? _retryMaxDelay
        : Duration(milliseconds: millis);
    if (_retryAttempt < _maxRetryShift) _retryAttempt++;
    _schedule(delay);
  }

  /// Переносит черновик из [fromId] в [toId] (например, в только что созданный чат) и очищает исходный.
  Future<void> move(String fromId, String toId, {Chat? fallback}) async {
    final draft = of(fromId, fallback: fallback);
    if (draft.isEmpty) return;
    update(toId, draft);
    update(fromId, ChatDraft.empty);
    await flush();
  }

  /// Записывает все изменённые черновики в текущий backend.
  ///
  /// Параллельные вызовы не запускают вторую запись: второй вызов только
  /// просит текущий цикл пройти ещё раз. Это не даёт двум запросам уйти с
  /// одной `expectedRevision` и получить ложный конфликт.
  Future<void> flush() {
    final running = _flushing;
    if (running != null) {
      _flushAgain = true;
      return running;
    }
    final future = _flushLoop();
    _flushing = future;
    return future;
  }

  Future<void> _flushLoop() async {
    try {
      do {
        _flushAgain = false;
        await _flushTo(_chats);
      } while (_flushAgain &&
          (_crdtDirty.isNotEmpty ||
              _dirty.isNotEmpty ||
              _editsDirty.isNotEmpty));
    } finally {
      _flushing = null;
    }
  }

  Future<void> _flushTo(DraftPersistence backend) async {
    _timer?.cancel();
    _timer = null;
    final crdtIds = _crdtDirty.toList();
    final ids = _dirty.toList();
    final editIds = _editsDirty.toList();
    _crdtDirty.removeAll(crdtIds);
    _dirty.removeAll(ids);
    _editsDirty.removeAll(editIds);
    var failed = false;
    // Провизорные состояния не сливаются с сервером: их `base:N` относятся к
    // тексту списка, а не к сохранённому CRDT. До настоящего снимка текст
    // идёт полным снимком, как у старого клиента.
    final provisionalIds = <String>{};
    // Сначала текст: снимок вложений дальше берёт уже слитый текст, и
    // ревизия не откатывает чужие символы.
    for (final id in crdtIds) {
      if (_crdtProvisional.contains(id)) {
        provisionalIds.add(id);
        _dirty.add(id);
        continue;
      }
      if (await _saveCrdt(id, backend)) failed = true;
    }
    if (_crdtUnsupported || provisionalIds.isNotEmpty) {
      // Маршрута CRDT нет или состояние ещё провизорное: грязные тексты уходят
      // полным снимком в этом же цикле, не дожидаясь следующего таймера. Иначе
      // при выходе сразу после первой ошибки последний текст мог бы не
      // записаться.
      final fullSnapshotIds = <String>{
        if (_crdtUnsupported) ...crdtIds,
        ...provisionalIds,
      };
      for (final id in fullSnapshotIds) {
        if (_dirty.remove(id)) ids.add(id);
      }
    }
    for (final id in ids) {
      if (await _saveDraft(id, backend)) failed = true;
    }
    // Если провизорный текст записался полным снимком, локальный CRDT-документ
    // больше не описывает серверное состояние. Убираем его: следующие правки
    // продолжают идти снимком, пока полный чат не принесёт настоящий CRDT.
    // Всё, что пользователь успел набрать во время записи, переносим в
    // отложенный снимок, иначе последние символы остались бы только в памяти.
    for (final id in provisionalIds) {
      if (_crdtUnsupported || !_crdtProvisional.contains(id)) continue;
      final pendingCrdt = _crdtDirty.remove(id);
      final pendingDraft = _dirty.contains(id);
      _crdtProvisional.remove(id);
      _crdtProvisionalBase.remove(id);
      _crdt.remove(id);
      if (pendingCrdt || pendingDraft) {
        _dirty.add(id);
        _scheduleEdit();
      }
    }
    for (final id in editIds) {
      if (await _saveEdits(id, backend)) failed = true;
    }
    // Повтор только после сбоя. Если грязными остались свежие правки, их
    // запись уже запланирована `_scheduleEdit`.
    if (failed) _scheduleRetry();
  }

  /// Отправляет накопленные символы и надгробия на сервер.
  ///
  /// Успех не означает, что локальный текст больше не изменится: пока запрос
  /// летел, пользователь мог напечатать ещё. Такая правка остаётся грязной и
  /// уходит следующим flush. Ответ сервера сливается в локальный документ,
  /// поэтому чужие вставки появляются сразу, не дожидаясь SSE.
  Future<bool> _saveCrdt(String id, DraftPersistence backend) async {
    if (_crdtUnsupported) {
      // Маршрут уже признан недоступным: текст сохранит обычный снимок.
      _dirty.add(id);
      return false;
    }
    final doc = _crdt[id];
    final dynamic candidate = backend;
    if (doc == null || candidate is! DraftCrdtPersistence) {
      // Backend без CRDT: текст сохранит обычный снимок. Таймер нужен, если
      // документ исчез между постановкой в очередь и этой записью.
      _dirty.add(id);
      _scheduleEdit();
      return false;
    }
    if (_crdtProvisional.contains(id)) {
      // Состояние построено из текста списка, а не из серверного снимка.
      // Сливать его с сервером нельзя: `base:N` могли относиться к другой
      // версии текста, и чужие символы удвоятся. Сохраняем полным снимком,
      // пока не придёт настоящий CRDT-снимок.
      _dirty.add(id);
      return false;
    }
    final crdt = candidate;
    final version = doc.localVersion;
    // Что именно ушло на сервер. При подтверждённом слиянии это граница
    // применённого: если ответ ещё и сжал историю, переносить нужно только
    // более поздний ввод, иначе отправленный текст вставится второй раз.
    final sentText = doc.state.text;
    final previousRevision = _draftRevisions[id];
    _crdtSending.add(id);
    try {
      final result = await crdt.mergeDraftCrdt(id, doc.state);
      final changed = doc.absorb(
        result.state,
        revision: result.revision,
        accepted: result.accepted,
        sentText: sentText,
      );
      _advanceDraftRevision(id, result, previousRevision: previousRevision);
      if (changed) _applyDocText(id);
      if (doc.localVersion != version) {
        _crdtDirty.add(id);
        _scheduleEdit();
      }
      return false;
    } on AgentApiException catch (error) {
      if (error.code == 'chat_handed_off') {
        return _holdForHandoff(id, DraftConflictKind.draft);
      }
      if (_isTerminal(error)) {
        discard(id);
        return false;
      }
      if (_isMissingRoute(error)) {
        // Старый демон или backend без CRDT: дальше сохраняем текст обычным
        // снимком и не повторяем заведомо отсутствующий маршрут.
        _disableCrdt();
        _dirty.add(id);
        return false;
      }
      _crdtDirty.add(id);
      return true;
    } on Object {
      _crdtDirty.add(id);
      return true;
    } finally {
      _crdtSending.remove(id);
    }
  }

  /// Поднимает известную ревизию черновика после слияния текста.
  ///
  /// Только когда ревизия выросла ровно на наше слияние: тогда между запросом
  /// и ответом не было чужих записей, и вложения на сервере не менялись.
  /// В любом другом случае ревизию не трогаем. Иначе следующая запись
  /// вложений ушла бы с чужой ревизией и молча перезаписала правку другого
  /// окна. Запись получит `409`, а [_mergeDraftConflict] сравнит вложения с
  /// последними серверными и покажет баннер только при реальном конфликте.
  void _advanceDraftRevision(
    String id,
    DraftCrdtMergeResult result, {
    required int? previousRevision,
  }) {
    final ownBump =
        result.textChanged &&
        previousRevision != null &&
        result.draftRevision == previousRevision + 1;
    if (!ownBump) return;
    final known = _draftRevisions[id];
    if (known == null || result.draftRevision > known) {
      _draftRevisions[id] = result.draftRevision;
    }
  }

  /// Ошибка «маршрута нет»: старый демон отвечает 404, backend без
  /// поддержки — 501 `not_supported`.
  static bool _isMissingRoute(AgentApiException error) =>
      error.status == 404 ||
      error.status == 501 ||
      error.code == 'not_supported';

  /// Ошибка «маршрута присутствия нет».
  ///
  /// Удалённый чат и отозванный доступ тоже дают 404, но это не признак
  /// старого демона: отключать присутствие для остальных чатов из-за них
  /// нельзя.
  static bool _isMissingPresenceRoute(AgentApiException error) =>
      error.code != 'chat_not_found' &&
      error.code != 'unauthorized' &&
      _isMissingRoute(error);

  /// Переключает хранилище на полные снимки текста.
  ///
  /// Документы и провизорные состояния были построены для CRDT-сервера; после
  /// отказа их нельзя смешивать с обычным текстом. Накопленные тексты
  /// сохраняются обычным снимком, иначе пользователь потерял бы последнюю
  /// правку.
  void _disableCrdt() {
    _crdtUnsupported = true;
    _dirty.addAll(_crdtDirty);
    _crdtDirty.clear();
    _crdt.clear();
    _crdtProvisional.clear();
    _crdtProvisionalBase.clear();
    _scheduleEdit();
  }

  /// Сохраняет черновик. `true` — изменение осталось несохранённым и требует
  /// повтора; `false` — записано, разрешено конфликтом или уже не нужно.
  Future<bool> _saveDraft(String id, DraftPersistence backend) async {
    if (_conflictFor(id, DraftConflictKind.draft) != null) {
      // Пока пользователь не выбрал «оставить моё» или «взять серверное»,
      // фоновая запись вложений не должна молча затирать чужую версию и
      // снимать баннер. Правки остаются грязными до явного решения.
      _dirty.add(id);
      return false;
    }
    final draft = _drafts[id] ?? ChatDraft.empty;
    try {
      _draftRevisions[id] = await backend.saveDraft(
        id,
        draft,
        expectedRevision: _draftRevisions[id],
      );
      // Сервер принял эти вложения и упоминания: теперь это известная
      // серверная версия для будущих конфликтов.
      _recordServerParts(id, draft);
      _unconfirmedDrafts.remove(id);
      _removeConflict(id, DraftConflictKind.draft);
      return false;
    } on AgentApiException catch (error) {
      if (error.code == 'draft_conflict') {
        final dynamic candidate = backend;
        if (!_crdtUnsupported && candidate is DraftCrdtPersistence) {
          return _mergeDraftConflict(id, backend);
        }
        return _rememberConflict(id, backend, DraftConflictKind.draft);
      }
      if (error.code == 'chat_handed_off') {
        return _holdForHandoff(id, DraftConflictKind.draft);
      }
      if (_isTerminal(error)) {
        // Чат удалён или токен отозван: повтор не поможет и только крутит цикл.
        discard(id);
        return false;
      }
      // Ответ мог потеряться уже после записи на сервере: запоминаем, что
      // именно ушло, чтобы следующий конфликт не считался чужим изменением.
      _unconfirmedDrafts[id] = draft;
      _markDirty(id, DraftConflictKind.draft);
      return true;
    } on Object {
      // Сеть, таймаут или битый ответ: изменение не должно исчезнуть.
      _unconfirmedDrafts[id] = draft;
      _markDirty(id, DraftConflictKind.draft);
      return true;
    }
  }

  /// Сохраняет правки сообщений. См. [_saveDraft] о возвращаемом значении.
  Future<bool> _saveEdits(String id, DraftPersistence backend) async {
    final edits = _edits[id] ?? const {};
    try {
      _editRevisions[id] = await backend.saveMessageEdits(
        id,
        edits,
        expectedRevision: _editRevisions[id],
      );
      _unconfirmedEdits.remove(id);
      _removeConflict(id, DraftConflictKind.messageEdits);
      return false;
    } on AgentApiException catch (error) {
      if (error.code == 'draft_conflict') {
        return _rememberConflict(id, backend, DraftConflictKind.messageEdits);
      }
      if (error.code == 'chat_handed_off') {
        return _holdForHandoff(id, DraftConflictKind.messageEdits);
      }
      if (_isTerminal(error)) {
        discard(id);
        return false;
      }
      _unconfirmedEdits[id] = edits;
      _markDirty(id, DraftConflictKind.messageEdits);
      return true;
    } on Object {
      // Сеть, таймаут или битый ответ: изменение не должно исчезнуть.
      _unconfirmedEdits[id] = edits;
      _markDirty(id, DraftConflictKind.messageEdits);
      return true;
    }
  }

  /// Ошибка, при которой повтор бессмысленен: чата больше нет или доступ
  /// отозван. Данные уже не восстановить, поэтому черновик убирается.
  static bool _isTerminal(AgentApiException error) =>
      error.code == 'chat_not_found' || error.code == 'unauthorized';

  /// Чат передан другому экрану: сервер отклоняет запись, пока управление не
  /// вернут. Изменение остаётся грязным и уйдёт следующей записью или flush,
  /// но не повтором по таймеру: иначе отклонённый запрос повторялся бы каждые
  /// полминуты, пока пользователь работает на другом экране.
  bool _holdForHandoff(String id, DraftConflictKind kind) {
    _markDirty(id, kind);
    return false;
  }

  /// Применяет слитый текст к черновику, сохраняя вложения и упоминания.
  void _applyDocText(String id) {
    final doc = _crdt[id];
    final current = _drafts[id];
    if (doc == null || current == null || current.text == doc.text) return;
    _drafts[id] = ChatDraft(
      text: doc.text,
      attachments: current.attachments,
      mentions: current.mentions,
    );
    if (!_textChanges.isClosed) _textChanges.add(id);
  }

  /// Разрешает конфликт полного снимка при включённом CRDT.
  ///
  /// Текст не выбирается «мой или серверный»: состояния сливаются, и чужие
  /// символы остаются. Баннер нужен только для вложений и упоминаний, где
  /// намерение пользователя не восстановить слиянием.
  Future<bool> _mergeDraftConflict(String id, DraftPersistence backend) async {
    try {
      final chat = backend is DraftRefreshSource
          ? await backend.chatForDraft(id)
          : await backend.chat(id);
      if (chat == null) {
        _markDirty(id, DraftConflictKind.draft);
        return true;
      }
      // Какими вложениями и упоминаниями сервер располагал до этого
      // конфликта. Если он их не менял, ревизию поднял только текст.
      final knownParts = _serverParts[id];
      final partsChangedRemotely =
          knownParts == null ||
          !_sameAttachments(knownParts.attachments, chat.draft.attachments) ||
          !_sameMentions(knownParts.mentions, chat.draft.mentions);
      final doc = _crdt[id];
      final remoteState = chat.draftCrdt;
      if (doc == null || remoteState == null) {
        // CRDT-состояния нет (старый демон или неполный снимок): текстовый
        // конфликт нельзя считать слитым. Разбираем его обычным баннером,
        // иначе локальный текст молча не сохранится.
        return await _rememberConflict(id, backend, DraftConflictKind.draft);
      }
      final version = doc.localVersion;
      final bool textChanged;
      if (_crdtProvisional.contains(id)) {
        // Провизорное состояние нельзя сливать с серверным: его base-id
        // относятся к тексту списка. Переезжаем на настоящий снимок, сохраняя
        // локальный текст, даже если грязный набор уже снят с очереди.
        textChanged = _adoptRemote(
          id,
          remoteState,
          chat.draftCrdtRevision,
          localText: doc.text,
        );
      } else {
        textChanged = doc.absorb(remoteState, revision: chat.draftCrdtRevision);
        if (doc.localVersion != version) {
          _crdtDirty.add(id);
          _scheduleEdit();
        }
      }
      if (textChanged) _applyDocText(id);
      // Ревизия не должна откатываться: SSE мог поднять её выше, пока шёл
      // запрос снимка.
      final knownRevision = _draftRevisions[id];
      if (knownRevision == null || chat.draftRevision > knownRevision) {
        _draftRevisions[id] = chat.draftRevision;
      }
      final local = _drafts[id] ?? ChatDraft.empty;
      final sameParts =
          _sameAttachments(local.attachments, chat.draft.attachments) &&
          _sameMentions(local.mentions, chat.draft.mentions);
      if (sameParts) {
        // Расходился только текст: он уже слит, повторять нечего.
        _recordServerParts(id, chat.draft);
        _removeConflict(id, DraftConflictKind.draft);
        _dirty.remove(id);
        return false;
      }
      if (!partsChangedRemotely) {
        // Серверные вложения не менялись: ревизию поднял текст (наш или
        // чужой набор). Локальная правка не конфликтует — сохраняем её с
        // актуальной ревизией без баннера.
        _dirty.add(id);
        _scheduleEdit();
        return false;
      }
      final localText = _crdt[id]?.text ?? local.text;
      _drafts[id] = ChatDraft(
        text: localText,
        attachments: local.attachments,
        mentions: local.mentions,
      );
      final conflict = DraftConflict(
        chatId: id,
        kind: DraftConflictKind.draft,
        remoteRevision: chat.draftRevision,
        local: ChatDraft(
          text: localText,
          attachments: local.attachments,
          mentions: local.mentions,
        ),
        remote: chat.draft,
        textMerged: true,
      );
      _conflicts.putIfAbsent(id, () => [])
        ..removeWhere((item) => item.kind == DraftConflictKind.draft)
        ..add(conflict);
      if (!_conflictChanges.isClosed) _conflictChanges.add(conflict);
      return false;
    } on Object {
      _markDirty(id, DraftConflictKind.draft);
      return true;
    }
  }

  /// Применяет CRDT-состояние, пришедшее по SSE.
  ///
  /// Локальные неотправленные символы уже лежат в документе, поэтому слияние
  /// их не теряет: объединяются оба множества.
  ///
  /// Ревизию черновика событие не поднимает: оно не несёт вложения, и нельзя
  /// считать, что клиент их видел. Следующий снимок (`draftChanged`) применит
  /// вложения и ревизию вместе, а если пользователь уже правит их локально,
  /// запись получит `409` и [_mergeDraftConflict] сравнит вложения с сервером.
  void _applyRemoteCrdt(DraftCrdtUpdate update) {
    if (!_supportsCrdt) return;
    final doc = _crdt[update.chatId];
    if (doc != null &&
        _crdtSending.contains(update.chatId) &&
        update.state.epoch > doc.epoch) {
      // Ответ на нашу отправку сам перенесёт поздний ввод: он знает, что
      // отправленное уже слито. Событие пришло раньше и вставило бы текст
      // второй раз.
      return;
    }
    if (doc == null) {
      // Локальный текст, ещё не попавший на сервер, нельзя заменить чужим
      // состоянием. Дождёмся полного снимка, который разрешит ревизию, или
      // следующего события после записи.
      final localText = _drafts[update.chatId]?.text;
      final hasLocal =
          _dirty.contains(update.chatId) || _crdtDirty.contains(update.chatId);
      if (hasLocal && localText != null && localText != update.state.text) {
        return;
      }
      _crdt[update.chatId] = DraftCrdtDocument(
        siteId: _crdtSiteId,
        state: update.state,
        revision: update.revision,
      );
      _crdtProvisional.remove(update.chatId);
      _crdtProvisionalBase.remove(update.chatId);
      _applyDocText(update.chatId);
      return;
    }
    if (_crdtProvisional.remove(update.chatId)) {
      if (_adoptRemote(update.chatId, update.state, update.revision)) {
        _applyDocText(update.chatId);
      }
      return;
    }
    final version = doc.localVersion;
    final changed = doc.absorb(update.state, revision: update.revision);
    if (doc.localVersion != version) {
      _crdtDirty.add(update.chatId);
      _scheduleEdit();
    }
    if (changed) _applyDocText(update.chatId);
  }

  /// Публикует позицию каретки с коротким склеиванием частых нажатий.
  void publishCursor(String chatId, {required int offset, int? selectionEnd}) {
    if (_collaboration == null || _presenceUnsupported) return;
    _pendingCursors[chatId] = (offset: offset, selectionEnd: selectionEnd);
    _cursorTimer ??= Timer(_cursorDelay, () => unawaited(_flushCursors()));
  }

  /// Убирает курсор окна из чата.
  Future<void> clearCursor(String chatId) async {
    _pendingCursors.remove(chatId);
    final collaboration = _collaboration;
    if (collaboration == null || _presenceUnsupported) return;
    try {
      await collaboration.clearDraftPresence(chatId);
    } on AgentApiException catch (error) {
      if (_isMissingPresenceRoute(error)) _presenceUnsupported = true;
    } on Object {
      // TTL всё равно уберёт запись; ошибка присутствия не влияет на черновик.
    }
  }

  Future<void> _flushCursors() async {
    _cursorTimer = null;
    final pending = Map<String, ({int offset, int? selectionEnd})>.of(
      _pendingCursors,
    );
    _pendingCursors.clear();
    final collaboration = _collaboration;
    if (collaboration == null || _presenceUnsupported) return;
    for (final entry in pending.entries) {
      try {
        await collaboration.saveDraftPresence(
          entry.key,
          offset: entry.value.offset,
          selectionEnd: entry.value.selectionEnd,
        );
      } on AgentApiException catch (error) {
        if (_isMissingPresenceRoute(error)) {
          // Старый демон: не повторяем запрос на каждое движение каретки.
          _presenceUnsupported = true;
          return;
        }
        // Присутствие эфемерно: следующий сдвиг каретки повторит попытку.
      } on Object {
        // Присутствие эфемерно: следующий сдвиг каретки повторит попытку.
      }
    }
  }

  void _applyPresence(DraftPresenceUpdate cursor) {
    // Сервер сам помечает своё соединение флагом own, а id в событии —
    // непрозрачный fingerprint, а не секрет сессии.
    if (cursor.own) return;
    if (DateTime.now().difference(cursor.updatedAt) > _cursorTtl) return;
    _cursors.putIfAbsent(cursor.chatId, () => {})[cursor.sessionId] = cursor;
    _scheduleCursorExpiry(cursor.chatId);
    _notifyCursors(cursor.chatId);
  }

  void _dropPresence(DraftPresenceLeft left) {
    final map = _cursors[left.chatId];
    if (map == null || map.remove(left.sessionId) == null) return;
    if (map.isEmpty) _cursors.remove(left.chatId);
    _notifyCursors(left.chatId);
  }

  void _scheduleCursorExpiry(String chatId) {
    _cursorExpiry[chatId]?.cancel();
    _cursorExpiry[chatId] = Timer(_cursorTtl, () {
      _cursorExpiry.remove(chatId);
      final map = _cursors[chatId];
      if (map == null) return;
      final now = DateTime.now();
      map.removeWhere(
        (_, cursor) => now.difference(cursor.updatedAt) > _cursorTtl,
      );
      if (map.isEmpty) _cursors.remove(chatId);
      _notifyCursors(chatId);
    });
  }

  void _notifyCursors(String chatId) {
    if (_cursorChanges.isClosed) return;
    _cursorChanges.add(cursorsOf(chatId));
  }

  /// Читает удалённую версию для конфликта.
  ///
  /// `true` — запись осталась грязной и требует повтора: серверный снимок не
  /// получен или после потерянного ответа у пользователя появился новый текст.
  Future<bool> _rememberConflict(
    String id,
    DraftPersistence backend,
    DraftConflictKind kind,
  ) async {
    try {
      final chat = backend is DraftRefreshSource
          ? await backend.chatForDraft(id)
          : await backend.chat(id);
      if (chat == null) {
        _markDirty(id, kind);
        return true;
      }
      // Ответ на первую запись мог потеряться: на сервере уже лежит ровно
      // наша версия, а повтор пришёл со старой ревизией. Это успех, а не
      // конфликт: обновляем ревизию и не показываем баннер пользователю.
      //
      // Сверяемся со снимком, который ушёл в потерянной попытке, а не с
      // текущим текстом: пока ответ терялся, пользователь мог напечатать
      // больше, и тогда текущий текст заведомо не совпадёт с серверным.
      final localDraft = _drafts[id] ?? ChatDraft.empty;
      if (kind == DraftConflictKind.draft) {
        final sentDraft = _unconfirmedDrafts.remove(id) ?? localDraft;
        // Совпадение с текущим текстом тоже успех: сервер уже содержит то,
        // что пользователь видит, и терять нечего.
        if (_sameDraft(sentDraft, chat.draft) ||
            _sameDraft(localDraft, chat.draft)) {
          _draftRevisions[id] = chat.draftRevision;
          _removeConflict(id, kind);
          if (!_sameDraft(localDraft, chat.draft)) {
            // Пользователь успел напечатать больше: этот текст ещё не на
            // сервере и уходит обычной отложенной записью, а не повтором сбоя.
            _markDirty(id, kind);
            _scheduleEdit();
          }
          return false;
        }
      }
      final localEdits = _edits[id] ?? const {};
      if (kind == DraftConflictKind.messageEdits) {
        final sentEdits = _unconfirmedEdits.remove(id) ?? localEdits;
        if (_sameEdits(sentEdits, chat.messageEdits) ||
            _sameEdits(localEdits, chat.messageEdits)) {
          _editRevisions[id] = chat.messageEditsRevision;
          _removeConflict(id, kind);
          if (!_sameEdits(localEdits, chat.messageEdits)) {
            _markDirty(id, kind);
            _scheduleEdit();
          }
          return false;
        }
      }
      final conflict = kind == DraftConflictKind.draft
          ? DraftConflict(
              chatId: id,
              kind: kind,
              remoteRevision: chat.draftRevision,
              local: localDraft,
              remote: chat.draft,
            )
          : DraftConflict(
              chatId: id,
              kind: kind,
              remoteRevision: chat.messageEditsRevision,
              localEdits: localEdits,
              remoteEdits: chat.messageEdits,
            );
      _conflicts.putIfAbsent(id, () => [])
        ..removeWhere((item) => item.kind == kind)
        ..add(conflict);
      // Новые правки, появившиеся во время загрузки серверного снимка,
      // остаются грязными и будут отправлены следующим flush.
      if (!_conflictChanges.isClosed) _conflictChanges.add(conflict);
      return false;
    } on Object {
      // Оставляем изменение грязным: следующая запись повторит попытку.
      _markDirty(id, kind);
      return true;
    }
  }

  void _markDirty(String id, DraftConflictKind kind) {
    if (kind == DraftConflictKind.draft) {
      _dirty.add(id);
    } else {
      _editsDirty.add(id);
    }
  }

  /// Подтягивает удалённую часть уже показанного конфликта.
  ///
  /// Пока пользователь читает баннер, другой клиент может изменить чат ещё
  /// раз. «Взять серверное» должно взять последнюю версию, а «оставить моё» —
  /// текущий локальный текст, а не снимок на момент появления баннера.
  void _updateConflictRemote(String chatId, Chat chat) {
    final draftConflict = _conflictFor(chatId, DraftConflictKind.draft);
    if (draftConflict != null &&
        chat.draftRevision > draftConflict.remoteRevision) {
      _replaceConflict(
        DraftConflict(
          chatId: chatId,
          kind: DraftConflictKind.draft,
          remoteRevision: chat.draftRevision,
          local: _drafts[chatId] ?? draftConflict.local,
          remote: chat.draft,
          textMerged: draftConflict.textMerged,
        ),
      );
    }
    final editsConflict = _conflictFor(chatId, DraftConflictKind.messageEdits);
    if (editsConflict != null &&
        chat.messageEditsRevision > editsConflict.remoteRevision) {
      _replaceConflict(
        DraftConflict(
          chatId: chatId,
          kind: DraftConflictKind.messageEdits,
          remoteRevision: chat.messageEditsRevision,
          localEdits: _edits[chatId] ?? editsConflict.localEdits,
          remoteEdits: chat.messageEdits,
        ),
      );
    }
  }

  void _replaceConflict(DraftConflict conflict) {
    final conflicts = _conflicts[conflict.chatId];
    if (conflicts == null) return;
    final index = conflicts.indexWhere((item) => item.kind == conflict.kind);
    if (index >= 0) conflicts[index] = conflict;
  }

  /// Черновики совпадают по сохранённым полям.
  ///
  /// Обычное `==` у [ChatDraft] сравнивает вложения по ссылке: сервер
  /// возвращает новые объекты, поэтому после успешной записи оно всегда
  /// ложно. Байты вложений в сравнение не входят — они не сохраняются.
  bool _sameDraft(ChatDraft a, ChatDraft b) =>
      a.text == b.text &&
      _sameAttachments(a.attachments, b.attachments) &&
      _sameMentions(a.mentions, b.mentions);

  bool _sameAttachments(List<AttachmentRef> a, List<AttachmentRef> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.name != right.name ||
          left.mode != right.mode ||
          left.content != right.content ||
          left.mimeType != right.mimeType ||
          left.sizeBytes != right.sizeBytes) {
        return false;
      }
    }
    return true;
  }

  bool _sameMentions(List<MentionRef> a, List<MentionRef> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final left = a[i];
      final right = b[i];
      if (left.kind != right.kind ||
          left.path != right.path ||
          left.start != right.start ||
          left.end != right.end) {
        return false;
      }
    }
    return true;
  }

  bool _sameEdits(Map<String, ChatDraft>? a, Map<String, ChatDraft> b) {
    if (a == null || a.length != b.length) return false;
    for (final entry in a.entries) {
      final other = b[entry.key];
      if (other == null || !_sameDraft(entry.value, other)) return false;
    }
    return true;
  }

  /// Принимает версию чата с сервера: например, после SSE о чужом изменении.
  /// Возвращает true, если версия действительно новее локальной.
  bool applyRemote(String chatId, Chat chat) {
    _updateConflictRemote(chatId, chat);
    final crdtChanged = _supportsCrdt && _absorbStoredCrdt(chatId, chat);
    if (crdtChanged) _applyDocText(chatId);
    final draftRevision = _draftRevisions[chatId];
    final editRevision = _editRevisions[chatId];
    final draftChanged =
        _conflictFor(chatId, DraftConflictKind.draft) == null &&
        !_dirty.contains(chatId) &&
        (crdtChanged ||
            draftRevision == null ||
            chat.draftRevision > draftRevision);
    final editsChanged =
        _conflictFor(chatId, DraftConflictKind.messageEdits) == null &&
        !_editsDirty.contains(chatId) &&
        (editRevision == null || chat.messageEditsRevision > editRevision);
    if (!draftChanged && !editsChanged) return false;
    if (draftChanged) {
      _drafts[chatId] = ChatDraft(
        text: _docText(chatId) ?? chat.draft.text,
        attachments: chat.draft.attachments,
        mentions: chat.draft.mentions,
      );
      _draftRevisions[chatId] = chat.draftRevision;
      _recordServerParts(chatId, chat.draft);
    }
    if (editsChanged) {
      _edits[chatId] = chat.messageEdits;
      _editRevisions[chatId] = chat.messageEditsRevision;
    }
    return true;
  }

  /// Оставляет локальный вариант и повторяет сохранение с ревизией,
  /// которую сервер считал актуальной на момент конфликта.
  Future<void> keepLocal(String chatId, {DraftConflictKind? kind}) async {
    final conflict = kind == null
        ? conflictFor(chatId)
        : _conflictFor(chatId, kind);
    if (conflict == null) return;
    _removeConflict(chatId, conflict.kind);
    _unconfirmedDrafts.remove(chatId);
    _unconfirmedEdits.remove(chatId);
    if (conflict.kind == DraftConflictKind.draft) {
      // Пользователь мог продолжить печатать под баннером: сохраняем самую
      // свежую локальную версию, а не снимок на момент конфликта.
      _drafts[chatId] = _drafts[chatId] ?? conflict.local ?? ChatDraft.empty;
      // Текст и вложения меняются разными путями: `_saveCrdt` мог уже
      // поднять ревизию выше конфликтной. Не откатываем её назад, иначе
      // сохранение выбранного варианта получит ложный 409.
      final known = _draftRevisions[chatId];
      if (known == null || known < conflict.remoteRevision) {
        _draftRevisions[chatId] = conflict.remoteRevision;
      }
      _dirty.add(chatId);
    } else {
      _edits[chatId] = _edits[chatId] ?? conflict.localEdits ?? const {};
      _editRevisions[chatId] = conflict.remoteRevision;
      _editsDirty.add(chatId);
    }
    await flush();
  }

  /// Принимает серверный вариант и снимает конфликт.
  void acceptRemote(String chatId, {DraftConflictKind? kind}) {
    final conflict = kind == null
        ? conflictFor(chatId)
        : _conflictFor(chatId, kind);
    if (conflict == null) return;
    _removeConflict(chatId, conflict.kind);
    _unconfirmedDrafts.remove(chatId);
    _unconfirmedEdits.remove(chatId);
    if (conflict.kind == DraftConflictKind.draft) {
      final remote = conflict.remote ?? ChatDraft.empty;
      // При CRDT «взять серверное» относится к вложениям: слитый текст уже
      // содержит и чужие, и свои символы, откатывать его нельзя. Без CRDT
      // берётся именно серверный текст, иначе кнопка ничего бы не меняла.
      // Провизорное состояние — ещё не слитый текст: для него тоже нужен
      // серверный вариант.
      final text = _crdtProvisional.contains(chatId)
          ? remote.text
          : (_docText(chatId) ?? remote.text);
      _drafts[chatId] = ChatDraft(
        text: text,
        attachments: remote.attachments,
        mentions: remote.mentions,
      );
      if (_crdtProvisional.remove(chatId)) {
        // Провизорный документ описывает отброшенный локальный текст.
        _crdtProvisionalBase.remove(chatId);
        _crdt.remove(chatId);
        _crdtDirty.remove(chatId);
      }
      final known = _draftRevisions[chatId];
      if (known == null || known < conflict.remoteRevision) {
        _draftRevisions[chatId] = conflict.remoteRevision;
      }
      _recordServerParts(chatId, remote);
      _dirty.remove(chatId);
    } else {
      _edits[chatId] = conflict.remoteEdits ?? const {};
      _editRevisions[chatId] = conflict.remoteRevision;
      _editsDirty.remove(chatId);
    }
  }

  /// Чат удалён: его черновик и правки больше не нужны.
  void discard(String chatId) {
    _drafts.remove(chatId);
    _dirty.remove(chatId);
    _edits.remove(chatId);
    _editsDirty.remove(chatId);
    _draftRevisions.remove(chatId);
    _editRevisions.remove(chatId);
    _unconfirmedDrafts.remove(chatId);
    _unconfirmedEdits.remove(chatId);
    _conflicts.remove(chatId);
    _crdt.remove(chatId);
    _crdtDirty.remove(chatId);
    _crdtProvisional.remove(chatId);
    _crdtProvisionalBase.remove(chatId);
    _serverParts.remove(chatId);
    _cursors.remove(chatId);
    _pendingCursors.remove(chatId);
    _cursorExpiry.remove(chatId)?.cancel();
  }

  /// Закрывает поток конфликтов, сохраняя несохранённые правки.
  ///
  /// Отложенная запись к этому моменту может ещё не сработать, а вызывающий
  /// закрывает хранилище на выходе из приложения: терять последний черновик
  /// нельзя.
  Future<void> dispose() async {
    _timer?.cancel();
    _timer = null;
    _cursorTimer?.cancel();
    _cursorTimer = null;
    for (final timer in _cursorExpiry.values) {
      timer.cancel();
    }
    _cursorExpiry.clear();
    _unsubscribeCollaboration();
    await flush();
    _timer?.cancel();
    _timer = null;
    await _conflictChanges.close();
    await _textChanges.close();
    await _cursorChanges.close();
  }
}

final class _NoopDraftPersistence implements DraftPersistence {
  const _NoopDraftPersistence();

  @override
  Future<Chat?> chat(String id) async => null;

  @override
  Future<int> saveDraft(
    String chatId,
    ChatDraft draft, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;

  @override
  Future<int> saveMessageEdits(
    String chatId,
    Map<String, ChatDraft> edits, {
    int? expectedRevision,
  }) async => expectedRevision ?? 0;
}
