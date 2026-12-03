import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/run_terminal_binding.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_stream.dart';
import 'package:probably_works/features/chat/presentation/widgets/anchored_sliver_list.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_column.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_density.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_message_tile.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_step_ledger.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_viewport.dart';
import 'package:probably_works/features/workspace/presentation/widgets/presence_lifecycle.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/tools/tool_catalog.dart';
import 'package:pw_agent/core/domain/host.dart';

/// Лента чата: сообщения, журнал шагов и текст, который сейчас печатается.
///
/// Лента сверху вниз: новое внизу. Внизу всегда остаётся пустой отступ в треть высоты окна. Последний ход
/// (сообщение пользователя и ответ агента) имеет минимальную высоту, которая заполняет окно до этого отступа.
/// Поэтому сообщение пользователя прилипает к верху окна, а ответ растёт вниз. Пока пользователь следит за
/// концом, прокрутка едет вместе с новым текстом. Прокрутка вверх отключает слежение, и текст под взглядом
/// не уезжает: коррекция считается в layout (см. [AnchoredSliverList]), без кадров с рывком.
/// Кнопка «к новым сообщениям» возвращает к концу. Отправка своего сообщения всегда возвращает к концу.
class ChatTimeline extends StatefulWidget {
  const ChatTimeline({
    required this.state,
    this.stream,
    this.jumpToMessageId,
    this.unreadMessageId,
    this.onReadUpTo,
    this.onAnchorChanged,
    this.terminalFor,
    this.editingMessageId,
    this.messageEditor,
    this.onEditMessage,
    this.onRegenerate,
    this.onForkMessage,
    this.onSideChatMessage,
    this.editDraftTexts = const {},
    super.key,
  });

  final ChatState state;

  /// Текст ответа, рассуждение и живой вывод. Меняется отдельно от
  /// [ChatState], чтобы токен не перестраивал весь экран.
  final ValueListenable<ChatStreamState>? stream;

  /// Сообщение, к которому нужно прокрутить ленту после открытия.
  ///
  /// Это явный переход (поиск, ссылка): цель подсвечивается на пару секунд.
  final String? jumpToMessageId;

  /// Первое непрочитанное сообщение чата.
  ///
  /// В отличие от [jumpToMessageId], сюда лента только доезжает, чтобы
  /// показать контекст. Подсветка не нужна: границу внимания рисует
  /// разделитель «Новые сообщения», а цветной пузырь выглядел бы как
  /// отдельный статус сообщения.
  final String? unreadMessageId;

  /// Лента дошла до конца. Вызывающий двигает общий курсор прочтения.
  final ValueChanged<int>? onReadUpTo;

  /// Позиция ленты на этом устройстве: `seq` верхнего видимого сообщения.
  ///
  /// `null` — пользователь у нижней границы, якорь не нужен. Локальную
  /// позицию запоминает вызывающий, а не сервер: у другого устройства своя
  /// лента, и прочтение на телефоне не должно перетягивать десктоп.
  final ValueChanged<int?>? onAnchorChanged;

  /// Терминал активного запуска по его id; `null`, если запуск не выполняется в PTY.
  final RunTerminalBinding? Function(String runId)? terminalFor;

  /// Сообщение пользователя, пузырь которого заменён композером правки.
  final String? editingMessageId;

  /// Композер правки. Показывается вместо пузыря [editingMessageId].
  final Widget? messageEditor;

  /// «Изменить» или нажатие по пузырю пользователя. Null — правку из ленты не начать.
  final ValueChanged<ChatMessage>? onEditMessage;

  /// Перезапуск последнего ответа. Null — действие недоступно.
  final VoidCallback? onRegenerate;

  /// Форк истории до завершённого ответа. Null — действие недоступно.
  final ValueChanged<ChatMessage>? onForkMessage;

  /// Боковая ветка от ответа. Null — адаптер или экран действие не поддерживает.
  final ValueChanged<ChatMessage>? onSideChatMessage;

  /// Неотправленный текст правки по id сообщения. Пузырь показывает его вместо исходного и окрашен.
  final Map<String, String> editDraftTexts;

  @override
  State<ChatTimeline> createState() => _ChatTimelineState();
}

class _ChatTimelineState extends State<ChatTimeline>
    with WidgetsBindingObserver {
  /// Расстояние до конца, в пределах которого считаем, что пользователь «внизу».
  static const _followThreshold = 80.0;

  /// Доля высоты окна, которая остаётся пустой под последним сообщением.
  static const _bottomGapFraction = 1 / 3;

  /// Пауза перед записью якоря: прокрутка сообщает позицию на каждом кадре,
  /// а настройки — это диск или `localStorage`.
  static const _anchorWriteDelay = Duration(milliseconds: 400);

  /// Выравнивание восстановленного якоря: верхнее сообщение снова стоит у
  /// верхнего края окна, как при уходе из чата.
  static const _anchorAlignment = 0.0;

  /// Допуск на границе окна: строка, чей низ почти касается верхнего края,
  /// больше не считается видимой. Без него погрешность раскладки сдвигала бы
  /// якорь на сообщение вверх при каждом переоткрытии.
  static const _anchorTolerance = 1.0;

  late final ScrollController _scroll;
  var _follow = true;

  /// Ключ окна прокрутки: по нему считаем, какое сообщение видно сверху.
  final _scrollKey = GlobalKey();

  /// `seq` сообщений, которые сейчас в ленте. Нужен для вычисления якоря по
  /// построенным строкам.
  final _seqById = <String, int>{};

  /// Последняя вычисленная позиция верхнего сообщения. Null — пользователь
  /// у конца ленты.
  int? _anchorSeq;
  Timer? _anchorTimer;

  /// Источник и его последняя опубликованная позиция для режима слежения.
  ///
  /// Храним последний применённый `seq`, чтобы не дёргать ленту на каждый
  /// снимок присутствия: heartbeat меняет `lastSeenAt`, а не внимание.
  String? _followSourceId;
  int? _followSeq;
  bool _followPending = false;
  bool _hasFollowSnapshot = false;

  /// Сколько раз подряд сообщение источника не нашлось в загруженной ленте.
  ///
  /// Источник может опубликовать `seq` раньше, чем наблюдатель догрузит это
  /// сообщение. Несколько повторов переживают такую задержку, но бесконечный
  /// повтор означал бы, что сообщение удалено или источник ушёл за пределы
  /// загруженного. Тогда показываем конец ленты, а не зависаем на месте.
  int _followAttempts = 0;

  /// Последний `seq` ленты, при котором считался повтор поиска.
  ///
  /// Пока источник опережает загруженное, повторяем только когда лента выросла:
  /// иначе каждый снимок присутствия заново перебирал бы сообщения впустую.
  int _followAttemptBaseline = 0;

  /// Предел повторов поиска сообщения источника.
  static const _maxFollowAttempts = 3;

  /// Куда сообщить, находится ли лента у нижней границы. Присутствие
  /// использует это, чтобы не подавлять push, пока пользователь читает старые
  /// сообщения при открытом чате.
  ValueChanged<bool>? _reportAtEnd;

  /// Чат, к которому относится текущая позиция прокрутки.
  String? _chatId;

  /// Идёт программный переход к сообщению. В это время промежуточные
  /// положения прокрутки не должны включать слежение или отмечать прочтение.
  var _jumping = false;

  /// Текущий переход восстанавливает якорь, а не ведёт к найденному
  /// сообщению: верхнюю строку ставим ровно к верхнему краю.
  var _restoringAnchor = false;

  /// Пока пользователь читает историю, пришли новые сообщения. Показываем
  /// подсказку, но ленту не двигаем: читаемое не должно уезжать из-под глаз.
  var _newArrivals = false;

  /// Вкладка видима и её анимации включены. Скрытая вкладка не должна
  /// отмечать новые сообщения прочитанными: пользователь их не видит.
  var _tickerEnabled = true;

  /// Маршрут показывает именно этот чат. На вкладке настроек стек чатов жив, но
  /// лента не видна, и отмечать её прочитанной нельзя.
  var _routeVisible = true;

  /// Ключи сообщений для точной прокрутки. Создаются только для видимых строк.
  final _messageKeys = <String, GlobalKey>{};
  String? _pendingJumpId;

  /// Текущий прыжок — явный переход, а не открытие на непрочитанном.
  var _highlightPendingJump = false;
  String? _highlightId;
  Timer? _highlightTimer;

  /// Сообщение пользователя, после которого ход только что начался: его ход выезжает снизу к верху окна.
  String? _sentId;

  /// Id элементов, построенных в текущем проходе. По ним убираем ключи тех, кого больше нет.
  final _liveIds = <String>{};

  /// Id элементов, которые уже показывались. Новые элементы появляются плавно, остальные нет.
  final _seenIds = <String>{};
  var _built = false;

  /// Готовая лента на прошлом кадре. Ширина окна меняется при сворачивании
  /// панели и перетаскивании, но высота и состояние те же: строки можно не
  /// пересобирать, пока не изменилась плотность или данные.
  ChatState? _cachedState;
  double? _cachedHeight;
  ChatDensity? _cachedDensity;
  bool? _cachedFollow;
  bool? _cachedNewArrivals;
  String? _cachedHighlightId;
  String? _cachedSentId;
  Widget? _cachedTimeline;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scroll = ScrollController()..addListener(_onScroll);
    _chatId = widget.state.chatId;
    final target = _initialTarget(widget.state);
    _pendingJumpId = target;
    _highlightPendingJump = widget.jumpToMessageId != null;
    _restoringAnchor = _isAnchorTarget(widget.state, target);
    if (widget.state.unreadFromSeq != null || target != null) {
      // Открытие на непрочитанном не должно утаскивать ленту вниз: сначала
      // показываем первое новое сообщение.
      _follow = false;
    }
    // Экран мог открыться уже в режиме follow: первый снимок присутствия
    // приходит не через didUpdateWidget, а вместе с загрузкой чата.
    final followScheduled = _syncFollow();
    if (!followScheduled && _pendingJumpId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToPending());
    } else if (!followScheduled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportRead());
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cachedTimeline = null;
    final enabled = TickerMode.valuesOf(context).enabled;
    final scope = VisibleChatScope.maybeOf(context);
    _reportAtEnd = scope?.onAtEndChanged;
    final routeVisible = scope == null || scope.chatId == widget.state.chatId;
    if ((enabled && !_tickerEnabled) || (routeVisible && !_routeVisible)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportRead());
    }
    // Лента уходит с глаз (вкладка, маршрут, фон) — запоминаем место сразу,
    // не полагаясь на отложенную запись прокрутки.
    if ((!enabled && _tickerEnabled) || (!routeVisible && _routeVisible)) {
      _anchorTimer?.cancel();
      _anchorTimer = null;
      _flushAnchor();
    }
    _tickerEnabled = enabled;
    _routeVisible = routeVisible;
    // Лента могла открыться сразу на непрочитанном или наоборот у конца:
    // после кадра сообщаем фактическую позицию, а не догадку присутствия.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _publishAtEnd();
    });
  }

  /// Сообщает присутствию текущее положение ленты.
  ///
  /// Скрытая вкладка или чат в стеке под другим маршрутом не должен диктовать
  /// `activeChatAtEnd` видимому чату.
  void _publishAtEnd() {
    if (!_routeVisible) return;
    _reportAtEnd?.call(_follow);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportRead());
    } else {
      // Приложение уходит в фон: позиция могла измениться после последней
      // отложенной записи, а окно могут убить без `dispose`.
      _anchorTimer?.cancel();
      _anchorTimer = null;
      _flushAnchor();
    }
  }

  @override
  void didUpdateWidget(covariant ChatTimeline oldWidget) {
    super.didUpdateWidget(oldWidget);
    _cachedTimeline = null;
    final messages = widget.state.messages;
    if (widget.state.chatId != oldWidget.state.chatId ||
        widget.state.chatId != _chatId) {
      _chatId = widget.state.chatId;
      _pendingJumpId = null;
      _jumping = false;
      _highlightTimer?.cancel();
      _highlightId = null;
      _sentId = null;
      _seenIds.clear();
      _anchorTimer?.cancel();
      _anchorTimer = null;
      _anchorSeq = null;
      _followSourceId = null;
      _followSeq = null;
      _followPending = false;
      _hasFollowSnapshot = false;
      _newArrivals = false;
      final target = _initialTarget(widget.state);
      _follow = widget.state.unreadFromSeq == null && target == null;
      _restoringAnchor = _isAnchorTarget(widget.state, target);
      if (target != null) {
        _pendingJumpId = target;
        _highlightPendingJump = widget.jumpToMessageId != null;
      }
      // Слежение важнее обычного открытия: экран встаёт на место источника,
      // а не на сохранённый якорь этого устройства. Иначе после смены чата
      // наблюдатель остался бы на своей позиции до следующего снимка.
      final followScheduled = _syncFollow();
      if (!followScheduled && _pendingJumpId != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToPending());
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _publishAtEnd();
      });
      return;
    }
    var jumpScheduled = false;
    final target = widget.jumpToMessageId;
    if (target != null && target != oldWidget.jumpToMessageId) {
      _pendingJumpId = target;
      _highlightPendingJump = true;
      _restoringAnchor = false;
      jumpScheduled = true;
    }
    if (widget.state.unreadFromSeq != null &&
        widget.state.unreadFromSeq != oldWidget.state.unreadFromSeq) {
      final unread =
          widget.unreadMessageId ??
          _firstUnreadId(widget.state, widget.state.unreadFromSeq);
      if (unread != null) {
        _pendingJumpId = unread;
        _highlightPendingJump = false;
        _restoringAnchor = false;
        _follow = false;
        jumpScheduled = true;
      }
    }
    // Новый запрос перехода к сохранённому месту. Сравниваем номер, а не
    // только `seq`: handoff может вернуть ленту на то же место, с которого
    // пользователь уже ушёл вперёд, и повторный переход всё равно нужен.
    // Непрочитанное здесь не приоритет: handoff — явное действие пользователя,
    // а не обычное открытие чата.
    if (widget.state.restoreAnchorRevision !=
            oldWidget.state.restoreAnchorRevision &&
        widget.state.restoreAnchorSeq != null &&
        widget.jumpToMessageId == null) {
      final anchorId = _anchorMessageId(
        widget.state,
        widget.state.restoreAnchorSeq,
      );
      if (anchorId != null) {
        _pendingJumpId = anchorId;
        _highlightPendingJump = false;
        _restoringAnchor = true;
        _follow = false;
        jumpScheduled = true;
      }
    }
    // Второй экран повторяет внимание источника: его верхнее сообщение или
    // конец ленты. Проверка идёт после непрочитанного и восстановленного
    // якоря, потому что слежение — явное действие пользователя.
    final followScheduled = _syncFollow();
    if (jumpScheduled && !followScheduled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToPending());
    }
    final sentNow =
        messages.length > oldWidget.state.messages.length &&
        messages.isNotEmpty &&
        messages.last.role == MessageRole.user;
    if (sentNow) {
      // Перестроение уже идёт: достаточно поменять поля, setState здесь не нужен.
      _sentId = messages.last.id;
      _follow = true;
      _newArrivals = false;
    } else if (!_follow) {
      final before = oldWidget.state.messages.isEmpty
          ? 0
          : oldWidget.state.messages.last.seq;
      final after = messages.isEmpty ? 0 : messages.last.seq;
      // Лента стоит выше, а в чате появилось новое: показываем подсказку, но
      // не прыгаем. Иначе чтение истории обрывалось бы на каждом шаге агента.
      if (after > before) _newArrivals = true;
    }
    // Новое сообщение при видимом конце ленты тоже считается прочитанным.
    if (_follow) {
      _newArrivals = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => _reportRead());
    }
  }

  /// Синхронизирует ленту с позицией экрана-источника.
  ///
  /// Сравниваем не только `seq`, но и источник: после переключения на другого
  /// наблюдаемого экран должен перейти к его позиции, даже если номер совпал.
  /// `seq == null` означает конец ленты, а не отсутствие данных.
  ///
  /// Возвращает `true`, если переход уже запланирован: вызывающий не должен
  /// планировать свой, иначе один и тот же прыжок выполнится дважды.
  bool _syncFollow() {
    final sourceId = widget.state.following
        ? widget.state.currentSession?.followSession
        : null;
    if (sourceId == null) {
      _followSourceId = null;
      _followSeq = null;
      _followPending = false;
      _hasFollowSnapshot = false;
      _followAttempts = 0;
      _followAttemptBaseline = 0;
      return false;
    }
    final seq = widget.state.followSource?.lastVisibleSeq;
    final first = !_hasFollowSnapshot || _followSourceId != sourceId;
    final changed = first || seq != _followSeq;
    _followSourceId = sourceId;
    _followSeq = seq;
    _hasFollowSnapshot = true;
    if (changed) {
      _followPending = true;
      _followAttempts = 0;
      _followAttemptBaseline = widget.state.messages.isEmpty
          ? 0
          : widget.state.messages.last.seq;
    }
    if (!_followPending) return false;
    if (seq == null) {
      // Источник у конца: остаёмся у конца и дальше следуем за новыми
      // сообщениями. Переход откладываем, чтобы не менять состояние во время
      // сборки.
      _followPending = false;
      _followAttempts = 0;
      _pendingJumpId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followSourceId == sourceId) _jumpToLatest();
      });
      return true;
    }
    final lastSeq = widget.state.messages.isEmpty
        ? 0
        : widget.state.messages.last.seq;
    if (seq > lastSeq) {
      // Источник опережает загруженную ленту: сообщения ещё нет, искать нечего.
      // Считаем повтор только когда лента выросла, иначе каждый снимок
      // присутствия заново перебирал бы сообщения без пользы.
      if (_followAttemptBaseline != lastSeq) {
        _followAttemptBaseline = lastSeq;
        _followAttempts++;
      }
      if (_followAttempts < _maxFollowAttempts) return false;
      _followPending = false;
      _followAttempts = 0;
      _pendingJumpId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followSourceId == sourceId) _jumpToLatest();
      });
      return true;
    }
    _followAttemptBaseline = lastSeq;
    final anchorId = _anchorMessageId(widget.state, seq);
    if (anchorId == null) {
      // Сообщение могло ещё не догрузиться. Повторяем переход на следующих
      // обновлениях ленты, но не бесконечно: если сообщение удалено или
      // источник ушёл за пределы загруженного, показываем конец ленты.
      if (++_followAttempts < _maxFollowAttempts) return false;
      _followPending = false;
      _followAttempts = 0;
      _pendingJumpId = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _followSourceId == sourceId) _jumpToLatest();
      });
      return true;
    }
    _followPending = false;
    _followAttempts = 0;
    _pendingJumpId = anchorId;
    _highlightPendingJump = false;
    _restoringAnchor = false;
    _follow = false;
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToPending());
    return true;
  }

  /// Первое видимое сообщение после границы непрочитанного.
  static String? _firstUnreadId(ChatState state, int? from) {
    if (from == null) return null;
    for (final message in state.messages) {
      if (message.seq > from && message.role != MessageRole.tool) {
        return message.id;
      }
    }
    return null;
  }

  /// Сообщение, с которого открывается лента: явный переход, непрочитанное
  /// или сохранённый на устройстве якорь.
  ///
  /// Непрочитанное важнее якоря: сначала пользователь видит новые сообщения,
  /// а не место, где он остановился до них. Если сообщение из якоря уже
  /// удалено, берём первое уцелевшее после него; если таких нет — лента
  /// откроется внизу.
  String? _initialTarget(ChatState state) {
    final jump = widget.jumpToMessageId;
    if (jump != null) return jump;
    if (state.unreadFromSeq != null) {
      return widget.unreadMessageId ??
          _firstUnreadId(state, state.unreadFromSeq);
    }
    return _anchorMessageId(state, state.restoreAnchorSeq);
  }

  /// Текущий переход ведёт к сохранённому якорю, а не к новому сообщению.
  bool _isAnchorTarget(ChatState state, String? target) =>
      target != null &&
      widget.jumpToMessageId == null &&
      state.unreadFromSeq == null;

  /// Первое сообщение после позиции якоря, включая само сообщение.
  static String? _anchorMessageId(ChatState state, int? seq) {
    if (seq == null) return null;
    for (final message in state.messages) {
      if (message.role == MessageRole.tool) continue;
      if (message.seq >= seq) return message.id;
    }
    return null;
  }

  /// Сообщает наверх последний `seq` ленты, если пользователь у нижней границы.
  void _reportRead() {
    if (!mounted || !_follow || !_tickerEnabled || !_routeVisible) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    var seq = 0;
    for (final message in widget.state.messages) {
      if (message.seq > seq) seq = message.seq;
    }
    if (seq <= 0) return;
    widget.onReadUpTo?.call(seq);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _highlightTimer?.cancel();
    _anchorTimer?.cancel();
    _anchorTimer = null;
    _flushAnchor();
    _scroll
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  void _jumpToPending() {
    final id = _pendingJumpId;
    if (id == null || !mounted) return;
    _jumping = true;
    if (_follow) setState(() => _follow = false);
    _attemptJump(id, 0);
  }

  /// Завершает программный переход: только теперь положение прокрутки
  /// считается намерением пользователя.
  void _endJump() {
    final wasRestoring = _restoringAnchor;
    _jumping = false;
    _restoringAnchor = false;
    if (!mounted || !_scroll.hasClients) return;
    final atEnd = _scroll.position.extentAfter <= _followThreshold;
    if (atEnd != _follow) setState(() => _follow = atEnd);
    // Прочтение не отмечается самим переходом: иначе открытие непрочитанного
    // у нижней границы сразу гасит разделитель, и пользователь не видит, что
    // именно было новым. Отметит следующая прокрутка или «К последним».
    //
    // Восстановленный якорь не пересчитываем по границе окна: соседняя строка
    // может выглядывать на доли пикселя, и позиция уползала бы вверх при
    // каждом переоткрытии. Пока пользователь не прокрутил сам, держим
    // сохранённое значение. У конца якорь всё равно не нужен.
    final saved = widget.state.restoreAnchorSeq;
    if (wasRestoring && !atEnd && saved != null) {
      _anchorSeq = saved;
      widget.onAnchorChanged?.call(saved);
      return;
    }
    // Якорь обновляем сразу: переход — это новая позиция ленты, и уход из
    // чата до следующей прокрутки не должен вернуть прежнее место.
    _flushAnchor();
  }

  /// Доезжает до найденной строки и только после этого снова разрешает
  /// обычную логику слежения и прочтения.
  Future<void> _animateToContext(
    BuildContext context, {
    required double alignment,
  }) async {
    try {
      await Scrollable.ensureVisible(
        context,
        alignment: alignment,
        duration: AppDurations.normal,
        curve: Curves.easeOutCubic,
      );
    } finally {
      if (mounted) _endJump();
    }
  }

  /// Точная прокрутка работает, только когда строка построена. Для далёкого
  /// сообщения сначала прыгаем на примерную долю ленты, затем уточняем.
  void _attemptJump(String id, int attempt) {
    if (!mounted || _pendingJumpId != id) return;
    final context = _messageKeys[id]?.currentContext;
    if (context != null) {
      final highlight = _highlightPendingJump;
      final restoring = _restoringAnchor;
      _pendingJumpId = null;
      _highlightPendingJump = false;
      if (highlight) {
        setState(() => _highlightId = id);
        _highlightTimer?.cancel();
        _highlightTimer = Timer(const Duration(seconds: 2), () {
          if (mounted) setState(() => _highlightId = null);
        });
      }
      unawaited(
        _animateToContext(
          context,
          alignment: restoring ? _anchorAlignment : 0.12,
        ),
      );
      return;
    }
    if (attempt >= 5 || !_scroll.hasClients) {
      if (attempt >= 5) {
        _pendingJumpId = null;
        _highlightPendingJump = false;
        _endJump();
      }
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _attemptJump(id, attempt + 1),
      );
      return;
    }
    final visible = [
      for (final message in widget.state.messages)
        if (message.role != MessageRole.tool) message,
    ];
    final index = visible.indexWhere((message) => message.id == id);
    if (index < 0) {
      _pendingJumpId = null;
      _highlightPendingJump = false;
      _endJump();
      return;
    }
    final max = _scroll.position.maxScrollExtent;
    final ratio = visible.length <= 1 ? 0.0 : index / (visible.length - 1);
    _scroll.jumpTo((max * ratio).clamp(0.0, max));
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _attemptJump(id, attempt + 1),
    );
  }

  void _onScroll() {
    if (!_scroll.hasClients || _jumping) return;
    // Внизу — когда конец ответа виден. Нижний отступ входит в прокрутку, поэтому конец — это maxScrollExtent.
    final atEnd = _scroll.position.extentAfter <= _followThreshold;
    if (atEnd == _follow) {
      _refreshAnchor();
      if (atEnd) {
        _reportRead();
      } else {
        _scheduleAnchor();
      }
      return;
    }
    setState(() {
      _follow = atEnd;
      if (atEnd) _newArrivals = false;
    });
    _publishAtEnd();
    // Позицию держим актуальной на каждом событии, а на диск пишем с
    // задержкой: уход из чата может случиться раньше таймера, а в `dispose`
    // измерить ленту уже нельзя.
    _refreshAnchor();
    if (atEnd) {
      _reportRead();
      _flushAnchor();
    } else {
      _scheduleAnchor();
    }
  }

  /// Обновляет запомненную позицию по текущей раскладке.
  ///
  /// У нижней границы якорь не нужен. Если строки ещё не разложены, оставляем
  /// прежнее значение, а не стираем его случайно.
  void _refreshAnchor() {
    if (!_scroll.hasClients || widget.onAnchorChanged == null) return;
    _anchorSeq = _follow ? null : (_visibleAnchorSeq() ?? _anchorSeq);
  }

  /// Откладывает запись якоря: прокрутка сообщает позицию десятки раз в
  /// секунду, а хранилищу нужно одно актуальное значение.
  void _scheduleAnchor() {
    _anchorTimer ??= Timer(_anchorWriteDelay, () {
      _anchorTimer = null;
      _flushAnchor();
    });
  }

  /// Сообщает вызывающему позицию верхнего видимого сообщения.
  ///
  /// У нижней границы якорь очищается: при следующем открытии конец и так
  /// виден. В обычном кадре позицию измеряем заново: раскладка могла
  /// сдвинуться после последнего события прокрутки. В `dispose` поддерево уже
  /// снято, и остаётся последнее значение из [_refreshAnchor].
  void _flushAnchor() {
    if (!mounted || !_routeVisible) return;
    final callback = widget.onAnchorChanged;
    if (callback == null) return;
    final int? seq;
    if (_follow) {
      seq = null;
    } else {
      seq = _visibleAnchorSeq() ?? _anchorSeq;
      if (seq == null) return;
    }
    _anchorSeq = seq;
    callback(seq);
  }

  /// `seq` верхнего сообщения, которое видно в окне.
  ///
  /// Считаем по построенным строкам, а не по индексу в списке: ключи есть
  /// только у тех сообщений, которые уже были в ленте, а их положение в окне
  /// знает рендер. Верхним считается строка, чей низ ниже верхнего края, —
  /// частично прокрученное сообщение тоже якорь, иначе позиция «уезжала» бы
  /// на одно сообщение вверх. После размонтирования рендер уже отвязан:
  /// измерять нечего, и вызывающий берёт последнее вычисленное значение.
  int? _visibleAnchorSeq() {
    final scrollBox = _scrollKey.currentContext?.findRenderObject();
    if (scrollBox is! RenderBox || !scrollBox.hasSize || !scrollBox.attached) {
      return null;
    }
    final viewportTop = scrollBox.localToGlobal(Offset.zero).dy;
    final viewportBottom = viewportTop + scrollBox.size.height;
    int? result;
    for (final entry in _messageKeys.entries) {
      final context = entry.value.currentContext;
      final seq = _seqById[entry.key];
      if (context == null || seq == null) continue;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) continue;
      final top = box.localToGlobal(Offset.zero).dy;
      final bottom = top + box.size.height;
      if (bottom <= viewportTop + _anchorTolerance ||
          top >= viewportBottom - _anchorTolerance) {
        continue;
      }
      if (result == null || seq < result) result = seq;
    }
    return result;
  }

  /// Плавно возвращает к концу ленты и отмечает её прочитанной.
  void _jumpToLatest() {
    if (!mounted) return;
    _pendingJumpId = null;
    _jumping = false;
    _restoringAnchor = false;
    setState(() {
      _follow = true;
      _newArrivals = false;
    });
    _publishAtEnd();
    unawaited(_animateToLatest());
  }

  /// Довозит ленту до конца и только после этого отмечает её прочитанной:
  /// случайное нажатие не должно скрывать unread раньше времени.
  Future<void> _animateToLatest() async {
    if (_scroll.hasClients) {
      await _scroll.animateTo(
        _scroll.position.maxScrollExtent,
        duration: AppDurations.normal,
        curve: Curves.easeOutCubic,
      );
    }
    if (!mounted) return;
    if (!_follow) setState(() => _follow = true);
    _publishAtEnd();
    _reportRead();
    _flushAnchor();
  }

  /// Элемент новый, если его ещё не было в ленте. Первую отрисовку не анимируем: чат открывается сразу.
  bool _isFresh(String id) => _built && !_seenIds.contains(id);

  @override
  Widget build(BuildContext context) => _ChatTimelineBody(
    state: widget.state,
    stream: widget.stream,
    buildTimeline: _buildTimeline,
  );

  Widget _buildTimeline(
    List<ChatMessage> visible,
    double viewportHeight,
    ValueListenable<ChatStreamState>? stream,
  ) {
    final state = widget.state;
    final density = ChatDensityScope.of(context);
    final cached = _cachedTimeline;
    if (cached != null &&
        identical(state, _cachedState) &&
        viewportHeight == _cachedHeight &&
        density == _cachedDensity &&
        _follow == _cachedFollow &&
        _newArrivals == _cachedNewArrivals &&
        _highlightId == _cachedHighlightId &&
        _sentId == _cachedSentId) {
      return cached;
    }
    final chat = state.chat;
    final runsByMessage = <String, List<ToolRun>>{};
    for (final run in state.runs) {
      runsByMessage.putIfAbsent(run.messageId, () => []).add(run);
    }
    final boundary = _compactionBoundary(chat, visible);
    final lastUser = visible.lastIndexWhere((m) => m.role == MessageRole.user);
    final lastAnswer = visible.lastIndexWhere(
      (m) => m.role == MessageRole.assistant && m.text.trim().isNotEmpty,
    );
    final answerIds = _answerIds(state.messages, running: state.isRunning);
    final taskTimes = _taskDurations(state.messages, running: state.isRunning);

    // Строки собираем от старого к новому: лента сверху вниз.
    // Шаги (рассуждения и команды) подряд, без видимого текста между ними, образуют одну группу.
    _liveIds.clear();
    _seqById
      ..clear()
      ..addEntries([
        for (final message in visible) MapEntry(message.id, message.seq),
      ]);
    final unreadFrom = widget.state.unreadFromSeq;
    final dividerIndex = unreadFrom == null
        ? -1
        : visible.indexWhere((message) => message.seq > unreadFrom);
    final display = state.stepsDisplay;
    final rows = <Widget>[];
    var anchor = 'start';
    var steps = <LedgerStep>[];
    // Слоты шагов сегмента дают стабильные ключи строкам, когда группировка выключена.
    var slots = <String>[];
    var stepsAnchor = anchor;
    var thoughts = 0;
    // Индекс строки, с которой начинается последний ход: сообщение пользователя и всё после него.
    var turnStart = 0;

    void ledger(String id, List<LedgerStep> value) {
      _liveIds.add(id);
      rows.add(
        _KeyedTimelineItem(
          id: id,
          fresh: _isFresh(id),
          child: ChatColumn.item(
            context,
            _LiveLedger(
              stream: stream,
              steps: value,
              terminalFor: widget.terminalFor,
              expandThoughts: display.thoughts == ThoughtsVisibility.expanded,
              expandTools: display.tools == ToolsVisibility.expanded,
              expandWhileActive: display.expandWhileActive,
              workspace: _projectWorkspace(state),
              windows: _hostWindows(state),
            ),
          ),
        ),
      );
    }

    void flush() {
      final segment = steps;
      final segmentSlots = slots;
      steps = [];
      slots = [];
      thoughts = 0;
      if (segment.isEmpty) return;
      if (display.group) {
        ledger('steps:$stepsAnchor', segment);
        return;
      }
      for (var i = 0; i < segment.length; i++) {
        ledger('steps:$stepsAnchor/${segmentSlots[i]}', [segment[i]]);
      }
    }

    void step(LedgerStep value, String slot) {
      if (steps.isEmpty) stepsAnchor = anchor;
      steps.add(value);
      slots.add(slot);
    }

    void item(String id, Widget child, {String? messageId}) {
      flush();
      _liveIds.add(id);
      rows.add(
        _KeyedTimelineItem(
          id: id,
          fresh: _isFresh(id),
          anchorKey: messageId == null
              ? null
              : _messageKeys.putIfAbsent(messageId, GlobalKey.new),
          highlighted: messageId != null && messageId == _highlightId,
          child: ChatColumn.item(context, child),
        ),
      );
      anchor = id;
    }

    for (var i = 0; i < visible.length; i++) {
      final message = visible[i];
      if (i == dividerIndex) {
        item('unread-divider', const _UnreadDivider());
      }
      if (i == boundary) {
        item(
          'compaction',
          ChatCompactionMarker(summary: chat?.compactionSummary),
        );
      }
      if (i == lastUser) {
        flush();
        turnStart = rows.length;
      }
      final isAssistant = message.role == MessageRole.assistant;
      if (isAssistant && message.reasoning.isNotEmpty) {
        // Номер считаем и для скрытых мыслей: ключ строки не должен зависеть от настройки.
        final slot = 'thought#${thoughts++}';
        if (display.thoughts != ThoughtsVisibility.current) {
          step(
            ThoughtStep(id: 'thought:${message.id}', text: message.reasoning),
            slot,
          );
        }
      }
      // Пустой текст ассистента не рисуем, но его шаги остаются в журнале.
      if (!isAssistant || message.text.trim().isNotEmpty) {
        final edit = widget.onEditMessage;
        final tile = ChatMessageTile(
          key: const ValueKey('bubble'),
          message: message,
          editable: !state.isRunning,
          isLastAnswer: answerIds.contains(message.id),
          turnElapsed: taskTimes[message.id],
          onEdit: message.role == MessageRole.user && edit != null
              ? () => edit(message)
              : null,
          onRegenerate: i == lastAnswer && !state.isRunning
              ? widget.onRegenerate
              : null,
          onFork:
              answerIds.contains(message.id) &&
                  !state.isRunning &&
                  widget.onForkMessage != null
              ? () => widget.onForkMessage!(message)
              : null,
          // Ветка от промежуточного шага скопировала бы вызов инструмента без
          // результата; копия выглядела бы незавершённым ходом. Поэтому действие
          // только у финального ответа без вызовов, как и условие форка выше.
          onSideChat:
              answerIds.contains(message.id) &&
                  message.toolCalls.isEmpty &&
                  !state.isRunning &&
                  widget.onSideChatMessage != null
              ? () => widget.onSideChatMessage!(message)
              : null,
          editText: widget.editDraftTexts[message.id],
        );
        // Смена пузыря и композера правки меняет высоту: слот сглаживает только этот переход.
        // Сворачивание текста анимировать нельзя: пузырь уже короткий, а слот ещё держит
        // прежнюю высоту, и под сообщением остаётся пустота. У остальных строк слота нет,
        // чтобы первое появление ленты не анимировало каждую высоту.
        final editor = widget.messageEditor;
        final editing =
            message.role == MessageRole.user &&
            message.id == widget.editingMessageId &&
            editor != null;
        item(
          message.id,
          messageId: message.id,
          message.role == MessageRole.user
              ? _UserBubbleSlot(
                  editing: editing,
                  child: AnimatedSwitcher(
                    duration: AppDurations.fast,
                    child: editing
                        ? KeyedSubtree(
                            key: const ValueKey('editing'),
                            child: editor,
                          )
                        : tile,
                  ),
                )
              : tile,
        );
      }
      for (final run in runsByMessage[message.id] ?? const <ToolRun>[]) {
        if (display.tools != ToolsVisibility.active || run.isActive) {
          step(RunStep(run), run.id);
        }
      }
    }
    // Рассуждение и текст, которые ещё стримятся, живут в отдельном виджете:
    // он слушает поток и не перестраивает историю.
    flush();

    final liveTail = _LiveTail(
      stream: stream,
      display: display,
      terminalFor: widget.terminalFor,
      workspace: _projectWorkspace(state),
      windows: _hostWindows(state),
    );

    // Ключи нужны только строкам текущей ленты: якорь считается по ним на
    // каждом событии прокрутки, и удалённые сообщения не должны копить мусор.
    _messageKeys.removeWhere((id, _) => !_liveIds.contains(id));
    _seenIds.addAll(_liveIds);
    _built = true;

    final gap = viewportHeight * _bottomGapFraction;
    // Последний ход заполняет окно от верхнего отступа до низа. Отступ внизу входит в ход.
    final turnMinHeight = math.max(0.0, viewportHeight - AppSpacing.md);
    // Лента сверху вниз: старое выше, новое ниже. Отступ внизу входит в последний элемент: он и есть
    // хвост ленты, к которому прокрутка держит конец. Ход заполняет окно до отступа.
    final gapBox = SizedBox(key: const ValueKey('timeline-gap'), height: gap);
    final List<Widget> children;
    if (lastUser < 0) {
      children = [
        ...rows,
        Column(
          key: const ValueKey('tail'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [liveTail, gapBox],
        ),
      ];
    } else {
      final userId = visible[lastUser].id;
      final turn = [...rows.sublist(turnStart), liveTail, gapBox];
      children = [
        ...rows.sublist(0, turnStart),
        // Высота выезжает от нуля, когда пользователь только отправил сообщение.
        TweenAnimationBuilder<double>(
          key: ValueKey('turn:$userId'),
          tween: Tween<double>(begin: _sentId == userId ? 0.0 : 1.0, end: 1.0),
          duration: AppDurations.normal,
          curve: Curves.easeOutCubic,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: turn,
          ),
          builder: (context, fill, child) => ConstrainedBox(
            constraints: BoxConstraints(minHeight: fill * turnMinHeight),
            child: child,
          ),
        ),
      ];
    }

    final timeline = ChatViewport(
      height: viewportHeight,
      child: Stack(
        children: [
          CustomScrollView(
            key: _scrollKey,
            controller: _scroll,
            slivers: [
              AnchoredSliverList(
                following: _follow,
                delegate: SliverChildListDelegate([
                  const SizedBox(height: AppSpacing.md),
                  ...children,
                ]),
              ),
            ],
          ),
          if (!_follow)
            Positioned(
              right: AppSpacing.lg,
              bottom: AppSpacing.md,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_newArrivals) ...[
                    const _NewArrivalsNotice(),
                    const SizedBox(height: AppSpacing.sm),
                  ],
                  FilledButton.tonalIcon(
                    onPressed: _jumpToLatest,
                    icon: const Icon(Icons.arrow_downward, size: 18),
                    label: Text(AppLocalizations.of(context).chatJumpToLatest),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
    _cachedState = state;
    _cachedHeight = viewportHeight;
    _cachedDensity = density;
    _cachedFollow = _follow;
    _cachedNewArrivals = _newArrivals;
    _cachedHighlightId = _highlightId;
    _cachedSentId = _sentId;
    _cachedTimeline = timeline;
    return timeline;
  }

  /// Id ответов, под которыми стоит «Копировать»: закрывающее сообщение каждого законченного хода.
  ///
  /// Ход — сообщение пользователя и всё до следующего такого сообщения. У каждого законченного хода
  /// свой ответ. Пока агент отвечает, у текущего хода ответа нет: это процесс, он ещё может дописать
  /// текст и инструменты, и уже показанное сообщение не последнее. Ответы прошлых ходов при этом остаются.
  /// Внутри хода ответ — последнее сообщение ассистента, и только если после него действие не продолжается
  /// ([_isFinalAnswer]): есть текст и нет вызовов, кроме `finish`. Более ранний текст того же хода,
  /// за которым идут инструменты, — шаг, а не ответ.
  static Set<String> _answerIds(
    List<ChatMessage> messages, {
    required bool running,
  }) {
    final starts = <int>[
      for (var i = 0; i < messages.length; i++)
        if (messages[i].role == MessageRole.user) i,
    ];
    final ids = <String>{};
    for (var k = 0; k < starts.length; k++) {
      if (running && k == starts.length - 1) break;
      final end = k + 1 < starts.length ? starts[k + 1] : messages.length;
      ChatMessage? answer;
      for (var i = starts[k] + 1; i < end; i++) {
        final message = messages[i];
        if (message.role == MessageRole.assistant) answer = message;
      }
      if (answer != null && _isFinalAnswer(answer)) ids.add(answer.id);
    }
    return ids;
  }

  /// Время каждого задания: от сообщения пользователя до последнего шага его хода (ответа ассистента или
  /// результата инструмента). Задание — сообщение пользователя и всё до следующего такого сообщения.
  /// Ключ — id финального ответа задания. Время показываем только у законченного задания: последнее задание
  /// без времени, пока идёт ход.
  static Map<String, Duration> _taskDurations(
    List<ChatMessage> messages, {
    required bool running,
  }) {
    final result = <String, Duration>{};
    final starts = [
      for (var i = 0; i < messages.length; i++)
        if (messages[i].role == MessageRole.user) i,
    ];
    for (var k = 0; k < starts.length; k++) {
      final closed = k + 1 < starts.length;
      if (!closed && running) break;
      final end = closed ? starts[k + 1] : messages.length;
      ChatMessage? last;
      ChatMessage? answer;
      for (var i = starts[k] + 1; i < end; i++) {
        final message = messages[i];
        if (message.role == MessageRole.assistant) answer = message;
        if (message.role == MessageRole.assistant ||
            message.role == MessageRole.tool) {
          last = message;
        }
      }
      if (last == null || answer == null || !_isFinalAnswer(answer)) continue;
      final elapsed = last.createdAt.difference(messages[starts[k]].createdAt);
      if (!elapsed.isNegative) result[answer.id] = elapsed;
    }
    return result;
  }

  /// Финальный ответ задания: текст и без вызовов инструментов, кроме `finish`.
  /// Ответ с другими инструментами — промежуточный шаг (в том числе до сообщения, отправленного во время хода).
  static bool _isFinalAnswer(ChatMessage message) {
    if (message.text.trim().isEmpty) return false;
    for (final call in message.toolCalls) {
      if (call.name != ToolNames.finish) return false;
    }
    return true;
  }

  /// Индекс видимого сообщения, с которого начинаются несводные сообщения, или -1, если метки нет.
  static int _compactionBoundary(Chat? chat, List<ChatMessage> visible) {
    final until = chat?.compactedUntilSeq ?? 0;
    if (until <= 0) return -1;
    final index = visible.indexWhere((m) => m.seq > until);
    return index > 0 ? index : -1;
  }
}

/// Журнал шагов, который обновляет только живой вывод. Текст ответа не
/// перестраивает сами шаги: он приходит в отдельном `_LiveTail`.
class _LiveLedger extends StatelessWidget {
  const _LiveLedger({
    required this.stream,
    required this.steps,
    required this.terminalFor,
    required this.expandThoughts,
    required this.expandTools,
    required this.expandWhileActive,
    required this.workspace,
    required this.windows,
  });

  final ValueListenable<ChatStreamState>? stream;
  final List<LedgerStep> steps;
  final RunTerminalBinding? Function(String runId)? terminalFor;
  final bool expandThoughts;
  final bool expandTools;
  final bool expandWhileActive;
  final String? workspace;
  final bool windows;

  @override
  Widget build(BuildContext context) {
    final stream = this.stream;
    if (stream == null) {
      return _LedgerBody(
        steps: steps,
        live: const {},
        terminalFor: terminalFor,
        expandThoughts: expandThoughts,
        expandTools: expandTools,
        expandWhileActive: expandWhileActive,
        workspace: workspace,
        windows: windows,
      );
    }
    return ValueListenableBuilder<ChatStreamState>(
      valueListenable: stream,
      builder: (context, value, _) => _LedgerBody(
        steps: steps,
        live: value.live,
        terminalFor: terminalFor,
        expandThoughts: expandThoughts,
        expandTools: expandTools,
        expandWhileActive: expandWhileActive,
        workspace: workspace,
        windows: windows,
      ),
    );
  }
}

/// Один журнал шагов с подставленным живым выводом.
class _LedgerBody extends StatelessWidget {
  const _LedgerBody({
    required this.steps,
    required this.live,
    required this.terminalFor,
    required this.expandThoughts,
    required this.expandTools,
    required this.expandWhileActive,
    required this.workspace,
    required this.windows,
  });

  final List<LedgerStep> steps;
  final Map<String, String> live;
  final RunTerminalBinding? Function(String runId)? terminalFor;
  final bool expandThoughts;
  final bool expandTools;
  final bool expandWhileActive;
  final String? workspace;
  final bool windows;

  @override
  Widget build(BuildContext context) => ChatStepLedger(
    steps: steps,
    live: live,
    terminalFor: terminalFor,
    expandThoughts: expandThoughts,
    expandTools: expandTools,
    expandWhileActive: expandWhileActive,
    workspace: workspace,
    windows: windows,
  );
}

/// Хвост ленты: рассуждение и текст, которые ещё не стали сообщением.
///
/// Слушает `ChatStreamState` только здесь, поэтому токен не перестраивает
/// сообщения, шаги и остальные строки истории.
class _LiveTail extends StatelessWidget {
  const _LiveTail({
    required this.stream,
    required this.display,
    required this.terminalFor,
    required this.workspace,
    required this.windows,
  });

  final ValueListenable<ChatStreamState>? stream;
  final StepsDisplay display;
  final RunTerminalBinding? Function(String runId)? terminalFor;
  final String? workspace;
  final bool windows;

  @override
  Widget build(BuildContext context) {
    final stream = this.stream;
    if (stream == null) return const SizedBox.shrink();
    return ValueListenableBuilder<ChatStreamState>(
      valueListenable: stream,
      builder: (context, value, _) {
        if (value.reasoning.isEmpty && value.text.isEmpty) {
          return const SizedBox.shrink();
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (value.reasoning.isNotEmpty)
              ChatColumn.item(
                context,
                ChatStepLedger(
                  steps: [
                    ThoughtStep(
                      id: 'thought:live',
                      text: value.reasoning,
                      live: value.text.isEmpty,
                    ),
                  ],
                  live: value.live,
                  terminalFor: terminalFor,
                  expandThoughts:
                      display.thoughts == ThoughtsVisibility.expanded,
                  expandTools: display.tools == ToolsVisibility.expanded,
                  expandWhileActive: display.expandWhileActive,
                  workspace: workspace,
                  windows: windows,
                ),
              ),
            if (value.text.isNotEmpty)
              ChatColumn.item(context, AppMarkdown(data: value.text)),
          ],
        );
      },
    );
  }
}

/// Тело ленты, отделённое от состояния прокрутки: перестраивается только при
/// новом сообщении, шаге или изменении стрима, но не при каждом изменении
/// `ChatTimeline`.
class _ChatTimelineBody extends StatelessWidget {
  const _ChatTimelineBody({
    required this.state,
    required this.stream,
    required this.buildTimeline,
  });

  final ChatState state;
  final ValueListenable<ChatStreamState>? stream;
  final Widget Function(
    List<ChatMessage> visible,
    double viewportHeight,
    ValueListenable<ChatStreamState>? stream,
  )
  buildTimeline;

  @override
  Widget build(BuildContext context) {
    final visible = [
      for (final message in state.messages)
        if (message.role != MessageRole.tool) message,
    ];
    // Пустой чат показывает ChatBody (приветствие и композер), здесь лента пуста.
    final empty = visible.isEmpty && !state.isRunning;
    return AnimatedSwitcher(
      duration: AppDurations.normal,
      child: empty
          ? const SizedBox.shrink(key: ValueKey('empty'))
          : LayoutBuilder(
              key: const ValueKey('timeline'),
              builder: (context, constraints) =>
                  buildTimeline(visible, constraints.maxHeight, stream),
            ),
    );
  }
}

/// Подсказка «есть новые сообщения», пока лента стоит выше.
///
/// Плашка не двигает прокрутку и не заменяет разделитель «Новые сообщения»:
/// это сигнал, что внизу появилось новое, и кнопка «К последним» рядом.
class _NewArrivalsNotice extends StatelessWidget {
  const _NewArrivalsNotice();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: scheme.secondaryContainer,
        borderRadius: AppRadius.smAll,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
        child: Text(
          AppLocalizations.of(context).chatNewMessagesNotice,
          style: theme.textTheme.labelSmall?.copyWith(
            color: scheme.onSecondaryContainer,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

/// Разделитель «Новые сообщения» над первым непрочитанным.
///
/// Линия и подпись используют цвет `primary`, как и бейдж unread в списке:
/// это одна и та же граница внимания, а не статус хода.
class _UnreadDivider extends StatelessWidget {
  const _UnreadDivider();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    // Линии нейтральные, акцент только в подписи: граница должна читаться,
    // но не спорить с цветом пузырей и статусов.
    final line = theme.colorScheme.outlineVariant;
    return Semantics(
      header: true,
      child: Row(
        children: [
          Expanded(child: Divider(color: line, thickness: 1)),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
            child: Text(
              l10n.chatNewMessages,
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(child: Divider(color: line, thickness: 1)),
        ],
      ),
    );
  }
}

/// Слот сообщения пользователя. Высоту анимирует только смена пузыря и композера правки.
///
/// Раскрытие и сворачивание текста живут внутри пузыря и родителя не перестраивают. [AnimatedSize]
/// здесь не подходит: он всегда догоняет ребёнка отдельной анимацией, поэтому при сворачивании пузырь
/// уже короткий, а слот ещё держит прежнюю высоту — под сообщением остаётся пустая полоса.
class _UserBubbleSlot extends StatefulWidget {
  const _UserBubbleSlot({required this.editing, required this.child});

  /// Сейчас вместо пузыря показан композер правки.
  final bool editing;
  final Widget child;

  @override
  State<_UserBubbleSlot> createState() => _UserBubbleSlotState();
}

class _UserBubbleSlotState extends State<_UserBubbleSlot>
    with SingleTickerProviderStateMixin {
  /// Плавная смена высоты включена на время перехода в правку и обратно.
  var _animate = false;

  @override
  void didUpdateWidget(covariant _UserBubbleSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.editing != widget.editing) _animate = true;
  }

  void _animationEnded() {
    if (!_animate || !mounted) return;
    setState(() => _animate = false);
  }

  @override
  Widget build(BuildContext context) => _SnapSize(
    animate: _animate,
    duration: AppDurations.normal,
    curve: Curves.easeOutCubic,
    vsync: this,
    onEnd: _animationEnded,
    child: widget.child,
  );
}

/// Размер ребёнка. Пока [animate] ложно, слот равен ребёнку в том же кадре.
/// Когда [animate] истинно, слот догоняет новую высоту от размера прошлого кадра.
class _SnapSize extends SingleChildRenderObjectWidget {
  const _SnapSize({
    required this.animate,
    required this.duration,
    required this.curve,
    required this.vsync,
    required this.onEnd,
    required super.child,
  });

  final bool animate;
  final Duration duration;
  final Curve curve;
  final TickerProvider vsync;
  final VoidCallback onEnd;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderSnapSize(
    animate: animate,
    duration: duration,
    curve: curve,
    vsync: vsync,
    onEnd: onEnd,
    textDirection: Directionality.maybeOf(context),
  );

  @override
  void updateRenderObject(BuildContext context, _RenderSnapSize renderObject) {
    renderObject
      ..animate = animate
      ..duration = duration
      ..curve = curve
      ..vsync = vsync
      ..onEnd = onEnd
      ..textDirection = Directionality.maybeOf(context);
  }
}

class _RenderSnapSize extends RenderAligningShiftedBox {
  _RenderSnapSize({
    required TickerProvider vsync,
    required this._animate,
    required Duration duration,
    required Curve curve,
    required this._onEnd,
    required super.textDirection,
  }) : _vsync = vsync,
       super(alignment: Alignment.topCenter) {
    _controller = AnimationController(vsync: vsync, duration: duration)
      ..addListener(_handleTick)
      ..addStatusListener(_handleStatus);
    _animation = CurvedAnimation(parent: _controller, curve: curve);
  }

  late final AnimationController _controller;
  late final CurvedAnimation _animation;
  final SizeTween _tween = SizeTween();

  /// Размер, к которому сейчас идём. Null, пока ребёнок ни разу не разложен.
  Size? _end;
  double _lastTick = 0;
  bool _animate;
  TickerProvider _vsync;
  VoidCallback _onEnd;
  final LayerHandle<ClipRectLayer> _clip = LayerHandle<ClipRectLayer>();

  bool get animate => _animate;

  set animate(bool value) {
    if (value == _animate) return;
    _animate = value;
    markNeedsLayout();
  }

  Duration get duration => _controller.duration!;

  set duration(Duration value) {
    if (value == _controller.duration) return;
    _controller.duration = value;
  }

  Curve get curve => _animation.curve;

  set curve(Curve value) {
    if (value == _animation.curve) return;
    _animation.curve = value;
  }

  TickerProvider get vsync => _vsync;

  set vsync(TickerProvider value) {
    if (value == _vsync) return;
    _vsync = value;
    _controller.resync(value);
  }

  VoidCallback get onEnd => _onEnd;

  set onEnd(VoidCallback value) {
    if (identical(value, _onEnd)) return;
    _onEnd = value;
  }

  void _handleTick() {
    if (_controller.value != _lastTick) markNeedsLayout();
  }

  void _handleStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _onEnd();
  }

  /// Копия размера, которую можно хранить: чужой [Size] из layout менять нельзя.
  Size _adopt(Size value) {
    var adopted = value;
    assert(() {
      adopted = debugAdoptSize(value);
      return true;
    }());
    return adopted;
  }

  void _go(Size target) {
    _tween.begin = hasSize ? _adopt(size) : _adopt(target);
    _tween.end = _end = _adopt(target);
    _lastTick = 0;
    _controller.forward(from: 0);
  }

  @override
  void detach() {
    _controller.stop();
    super.detach();
  }

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final target = child.size;
    if (!_animate) {
      // Не трогаем value контроллера: присваивание из layout снова пометит объект грязным.
      if (_controller.isAnimating) _controller.stop();
      _end = _adopt(target);
      size = constraints.constrain(target);
    } else if (_end != target) {
      _go(target);
      size = constraints.constrain(_tween.evaluate(_animation)!);
    } else {
      // Слот уходил из дерева на середине перехода: тикер остановлен в detach, здесь его продолжаем.
      if (!_controller.isAnimating && _controller.value < 1) {
        _lastTick = _controller.value;
        _controller.forward();
      }
      final animated = _tween.evaluate(_animation) ?? target;
      size = constraints.constrain(animated);
    }
    alignChild();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    final overflows =
        size.width < child.size.width || size.height < child.size.height;
    if (!overflows) {
      _clip.layer = null;
      super.paint(context, offset);
      return;
    }
    _clip.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      super.paint,
      oldLayer: _clip.layer,
    );
  }

  @override
  void dispose() {
    _clip.layer = null;
    _controller
      ..removeListener(_handleTick)
      ..removeStatusListener(_handleStatus)
      ..dispose();
    super.dispose();
  }
}

/// Элемент ленты с ключом по id: состояние виджетов сохраняется при перестроении.
class _KeyedTimelineItem extends StatelessWidget {
  const _KeyedTimelineItem({
    required this.id,
    required this.fresh,
    required this.child,
    this.anchorKey,
    this.highlighted = false,
  });

  final String id;

  /// Элемент появился только что: его плавно показываем.
  final bool fresh;
  final Widget child;

  /// Ключ для перехода к сообщению из поиска.
  final GlobalKey? anchorKey;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    Widget content = _Appear(animate: fresh, child: child);
    if (highlighted) {
      content = DecoratedBox(
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.primaryContainer
              .withValues(alpha: 0.28),
          borderRadius: AppRadius.mdAll,
        ),
        child: content,
      );
    }
    final keyed = KeyedSubtree(key: ValueKey(id), child: content);
    return anchorKey == null
        ? keyed
        : KeyedSubtree(key: anchorKey, child: keyed);
  }
}

/// Плавное появление элемента ленты: прозрачность и сдвиг на один отступ снизу вверх.
/// Сдвиг не меняет раскладку, поэтому соседние элементы не дёргаются.
class _Appear extends StatefulWidget {
  const _Appear({required this.animate, required this.child});

  final bool animate;
  final Widget child;

  @override
  State<_Appear> createState() => _AppearState();
}

class _AppearState extends State<_Appear> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppDurations.normal,
  );
  late final Animation<double> _curve = CurvedAnimation(
    parent: _controller,
    curve: Curves.easeOutCubic,
  );

  @override
  void initState() {
    super.initState();
    if (widget.animate) {
      _controller.forward();
    } else {
      _controller.value = 1;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _curve,
    child: widget.child,
    builder: (context, child) => Opacity(
      opacity: _curve.value,
      child: Transform.translate(
        offset: Offset(0, (1 - _curve.value) * AppSpacing.sm),
        child: child,
      ),
    ),
  );
}

/// Рабочая папка проекта для подписи файла. Дом сюда не попадает: без выбранной папки путь полный.
String? _projectWorkspace(ChatState state) {
  final project = state.project?.workspace.trim();
  if (project != null && project.isNotEmpty) return project;
  final folder = state.chat?.workspace?.trim();
  if (folder != null && folder.isNotEmpty) return folder;
  return null;
}

/// Windows-хост сравнивает пути без регистра. Чужой хост не найден — сравнение как у POSIX.
bool _hostWindows(ChatState state) {
  final hostId = state.chat?.hostId;
  if (hostId == null) return false;
  for (final host in state.hosts) {
    if (host.id == hostId) return host.os == HostOs.windows;
  }
  return false;
}
