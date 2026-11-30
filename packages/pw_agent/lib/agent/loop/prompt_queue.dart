import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:uuid/uuid.dart';

/// Когда элемент очереди должен попасть в ход.
///
/// [steer] — пользователь вмешивается в текущий ход: указание вливается в
/// контекст на ближайшей границе шага, после текущего батча инструментов.
/// [queue] — сообщение не трогает текущий шаг и попадает в контекст только
/// после финального ответа хода; агент отвечает на него следующим запросом.
/// Это разные намерения: «поправь курс» и «займись этим потом».
enum QueuedPromptKind { steer, queue }

/// Элемент очереди: пользовательский промпт или событие (например, фоновая команда завершилась).
///
/// [id] — устойчивая identity элемента. По ней клиент адресует действие
/// (отправить сейчас, удалить, вернуть в поле ввода), а не по позиции: пока
/// запрос летит, очередь могла измениться в другом окне.
class QueuedPrompt {
  const QueuedPrompt.user(
    this.text, {
    this.id = '',
    this.attachments = const [],
    this.mentions = const [],
    this.note,
    this.clientMessageId,
    this.origin,
    this.kind = QueuedPromptKind.steer,
  }) : isEvent = false;

  const QueuedPrompt.event(this.text, {this.id = '', this.origin})
    : attachments = const [],
      mentions = const [],
      note = null,
      clientMessageId = null,
      kind = QueuedPromptKind.steer,
      isEvent = true;

  final String id;
  final String text;
  final List<AttachmentRef> attachments;
  final List<MentionRef> mentions;
  final bool isEvent;

  /// Намерение пользователя: вмешаться в текущий ход или уйти после его
  /// финального ответа.
  ///
  /// События агента всегда относятся к текущему ходу: их нельзя откладывать
  /// до следующего, иначе фоновая команда завершилась бы уже в другом разговоре.
  final QueuedPromptKind kind;

  /// Идентификатор отправки от клиента. Переживает очередь и запись сообщения,
  /// чтобы повтор запроса после таймаута был распознан как то же действие.
  final String? clientMessageId;

  /// Служебная заметка перед промптом, отдельным событием.
  ///
  /// Так отложенная задача сообщает, что сработала позже срока, не меняя текст,
  /// который написал пользователь.
  final String? note;

  /// Кто и с какого устройства поставил элемент в очередь.
  ///
  /// `null` — старый клиент или событие без источника. Для пользовательского
  /// промпта сервер заполняет поле из клиентской сессии; это подпись, а не
  /// разрешение на действие.
  final ActionOrigin? origin;

  /// Копия элемента, адресованная текущему ходу.
  ///
  /// «Отправить сейчас» превращает отложенное сообщение во вмешательство:
  /// без этого граница шага оставила бы его в очереди до финального ответа,
  /// хотя шаг уже прерван ради него. События и так относятся к текущему ходу
  /// и возвращаются без изменений.
  QueuedPrompt asSteer() => kind == QueuedPromptKind.steer || isEvent
      ? this
      : QueuedPrompt.user(
          text,
          id: id,
          attachments: attachments,
          mentions: mentions,
          note: note,
          clientMessageId: clientMessageId,
          origin: origin,
          kind: QueuedPromptKind.steer,
        );

  /// Копия элемента с назначенной identity.
  QueuedPrompt withId(String value) => isEvent
      ? QueuedPrompt.event(text, id: value, origin: origin)
      : QueuedPrompt.user(
          text,
          id: value,
          attachments: attachments,
          mentions: mentions,
          note: note,
          clientMessageId: clientMessageId,
          origin: origin,
          kind: kind,
        );
}

/// Очередь ввода во время хода агента.
/// Soft drain: элементы вливаются в контекст на границе шага (после батча инструментов).
/// Send now: элемент встаёт в начало как вмешательство в текущий ход, шаг модели прерывается.
class PromptQueue {
  PromptQueue();

  static const _uuid = Uuid();

  final List<QueuedPrompt> _items = [];

  List<QueuedPrompt> get items => List.unmodifiable(_items);

  bool get isEmpty => _items.isEmpty;

  bool get isNotEmpty => _items.isNotEmpty;

  /// Ставит элемент в конец. Элемент без id получает сгенерированный id.
  void enqueue(QueuedPrompt prompt) => _items.add(_identified(prompt));

  /// Ставит элемент в начало (send now). Элемент без id получает id.
  void enqueueFirst(QueuedPrompt prompt) =>
      _items.insert(0, _identified(prompt));

  /// Забирает все элементы в порядке отправки.
  List<QueuedPrompt> drain() {
    final taken = List<QueuedPrompt>.of(_items);
    _items.clear();
    return taken;
  }

  /// Забирает элементы, для которых [test] истинно, сохраняя их порядок.
  ///
  /// Нужен границе шага: steering вливается в текущий ход, а очередь
  /// следующего хода остаётся на месте.
  List<QueuedPrompt> drainWhere(bool Function(QueuedPrompt item) test) {
    final taken = <QueuedPrompt>[];
    _items.removeWhere((item) {
      if (!test(item)) return false;
      taken.add(item);
      return true;
    });
    return taken;
  }

  /// Вынимает элемент по устойчивому id; null, если элемента уже нет.
  QueuedPrompt? takeById(String id) {
    final index = _items.indexWhere((item) => item.id == id);
    return index < 0 ? null : _items.removeAt(index);
  }

  /// Поднимает элемент в начало и делает его вмешательством в текущий ход.
  ///
  /// «Отправить сейчас» обещает, что сообщение попадёт в ближайший запрос:
  /// без смены [QueuedPromptKind] граница шага оставила бы его до финального
  /// ответа, хотя шаг уже прерван ради него.
  ///
  /// Возвращает false, если элемента уже нет.
  bool promoteById(String id) {
    final item = takeById(id);
    if (item == null) return false;
    _items.insert(0, item.asSteer());
    return true;
  }

  void clear() => _items.clear();

  QueuedPrompt _identified(QueuedPrompt prompt) =>
      prompt.id.isEmpty ? prompt.withId(_uuid.v4()) : prompt;
}
