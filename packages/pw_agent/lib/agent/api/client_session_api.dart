import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';

/// Видимость приложения на клиенте в момент heartbeat.
///
/// `foreground` — окно на экране, `background` — приложение свёрнуто или
/// вкладка скрыта, `locked` — устройство заблокировано. Сервер отличает
/// «приложение открыто» от «пользователь здесь»: без видимости и времени
/// последнего взаимодействия фоновое окно навсегда подавляло бы push.
enum ClientVisibility {
  foreground,
  background,
  locked;

  /// Разбирает значение из протокола; неизвестное значение считается
  /// отсутствующим, чтобы старый сервер не ломал список экранов.
  static ClientVisibility? parse(Object? value) => switch (value) {
    'foreground' => ClientVisibility.foreground,
    'background' => ClientVisibility.background,
    'locked' => ClientVisibility.locked,
    _ => null,
  };
}

/// Режим представления клиента.
///
/// `interactive` — обычное окно, которое может писать и считается вниманием
/// пользователя. `monitor` — доска состояния на планшете или телевизоре: она
/// только читает и никогда не подавляет уведомления.
enum ClientSessionMode {
  interactive,
  monitor;

  /// Разбирает значение протокола. Неизвестное значение считается обычным
  /// экраном: старый сервер не присылает поле, а опечатка не должна внезапно
  /// лишать экран ввода.
  static ClientSessionMode parse(Object? value) => value == 'monitor'
      ? ClientSessionMode.monitor
      : ClientSessionMode.interactive;
}

/// Представление клиентского подключения для списка устройств.
///
/// Это не пользователь и не токен: одна сессия — одно окно/устройство,
/// подключённое к одному экземпляру агента.
final class ClientSessionView {
  const ClientSessionView({
    required this.id,
    required this.deviceId,
    required this.clientApp,
    required this.clientVersion,
    required this.clientBuild,
    required this.clientPlatform,
    required this.createdAt,
    required this.lastSeenAt,
    required this.expiresAt,
    required this.focused,
    required this.online,
    required this.current,
    this.clientId = '',
    this.deviceName = '',
    this.activeChatId,
    this.visibility,
    this.lastInteractionAt,
    this.activeChatAtEnd = true,
    this.active = false,
    this.attention = true,
    this.control = false,
    this.openChatIds = const [],
    this.activeArea,
    this.activeProjectId,
    this.followSession,
    this.lastVisibleSeq,
    this.capabilities,
    this.capabilitiesRevision = 0,
    this.mode = ClientSessionMode.interactive,
  });

  final String id;
  final String deviceId;

  /// Стабильный id установки. Пустая строка — старый сервер или клиент без
  /// сохранённого id; тогда устройство определяется по [deviceId].
  final String clientId;

  /// Имя устройства из реестра сервера.
  ///
  /// Пустая строка — старый сервер: интерфейс собирает подпись из приложения и
  /// платформы, как раньше. Пользовательское имя важнее отпечатка и не
  /// меняется при обновлении приложения.
  final String deviceName;

  final String clientApp;
  final String clientVersion;
  final String clientBuild;
  final String clientPlatform;
  final String? activeChatId;
  final DateTime createdAt;
  final DateTime lastSeenAt;
  final DateTime expiresAt;
  final bool focused;
  final bool online;
  final bool current;

  /// Видимость приложения из heartbeat. `null` — старый клиент или сервер,
  /// который ещё не присылает это поле.
  final ClientVisibility? visibility;

  /// Когда пользователь последний раз взаимодействовал с этим экраном.
  ///
  /// `null` — старый клиент или сервер без поля. Сервер считает экран
  /// активным только пока взаимодействие было недавним, поэтому «открытое и
  /// забытое» окно больше не подавляет уведомление.
  final DateTime? lastInteractionAt;

  /// Открытый чат находится у нижней границы ленты.
  ///
  /// Разделитель непрочитанного и прокрутка вверх означают, что пользователь
  /// ещё не видит новые сообщения. Уведомление в этот момент уместно даже при
  /// открытом чате.
  final bool activeChatAtEnd;

  /// Экран действительно активен: приложение на экране, а последнее
  /// взаимодействие было недавним. Это признак внимания, а не авторизации.
  /// Считается для каждого окна отдельно: фоновое окно того же устройства не
  /// выглядит как «пользователь здесь». Устройство активно, если активен хотя
  /// бы один его экран.
  final bool active;

  /// Это устройство должно показывать системные уведомления.
  ///
  /// Сервер выбирает одно устройство по активности, а при отсутствии активных
  /// — по свежести присутствия. Остальные экраны молчат, чтобы push не
  /// приходил на все устройства сразу. Для старого сервера значение `true` у
  /// всех сессий сохраняет прежнее поведение.
  final bool attention;

  /// Пользователь вручную выбрал это устройство основным.
  ///
  /// В отличие от [attention], это не вычисленный адресат, а явное намерение
  /// «продолжать здесь». Пока устройство живо, сервер направляет на него
  /// уведомления и не переключает внимание по idle-таймауту. Признак не даёт
  /// прав на действия: это маршрутизация внимания, а не авторизация.
  final bool control;

  /// Манифест возможностей из рукопожатия или последнего обновления.
  /// `null` — старый клиент или сервер без поля. Это описание интерфейса, а не
  /// доверие устройства.
  final DeviceCapabilities? capabilities;

  /// Монотонная ревизия манифеста. Ноль — старый сервер или клиент без
  /// ревизий. По смене номера открытая карточка понимает, что манифест
  /// изменился, и перечитывает снимок, не закрывая чат.
  final int capabilitiesRevision;

  /// Чаты, открытые в рабочей области этого экрана.
  ///
  /// Список присылает клиент: он знает не только активный чат, но и остальные
  /// открытые вкладки. Пустой список — рабочей области нет или сервер старый;
  /// тогда известен только [activeChatId].
  final List<String> openChatIds;

  /// Активный раздел рабочей области: `chats`, `inbox`, `projects`, `hosts`
  /// или `settings`. `null` — старый клиент или сервер.
  final ClientWorkspaceArea? activeArea;

  /// Проект, открытый в активном разделе. `null` — проект не выбран.
  final String? activeProjectId;

  /// Экран, за которым следит этот экран в режиме follow.
  ///
  /// Короткий fingerprint, как и [id]. `null` — обычный экран. Пока поле
  /// задано, экран только смотрит: композер скрыт, а сервер отклоняет
  /// изменения чата кодом `follow_mode_read_only`.
  final String? followSession;

  /// Верхнее видимое сообщение этого экрана.
  ///
  /// Источник публикует позицию, чтобы следящий экран показывал ту же часть
  /// ленты. `null` — экран у конца. Это не курсор прочтения: unread не
  /// меняется.
  final int? lastVisibleSeq;

  /// Режим представления: обычный экран или доска состояния.
  ///
  /// У монитора [active] и [attention] всегда `false`: он не считается
  /// присутствием пользователя и не получает push. Поле появилось позже,
  /// поэтому старый сервер не присылает его, а значение по умолчанию —
  /// [ClientSessionMode.interactive].
  final ClientSessionMode mode;

  /// Это доска состояния, а не полноценный экран.
  bool get isMonitor => mode == ClientSessionMode.monitor;

  /// Ключ группировки вкладок и окон в одно устройство.
  ///
  /// [clientId] не меняется при обновлении приложения и различает машины с
  /// одинаковой версией. [deviceId] остаётся запасным вариантом для старых
  /// клиентов: он по-прежнему отпечаток `X-Client-*`.
  String get deviceKey => clientId.isNotEmpty ? clientId : deviceId;

  /// Короткая подпись устройства для UI.
  String get label {
    final app = clientApp.isEmpty ? clientPlatform : clientApp;
    return clientVersion.isEmpty ? app : '$app $clientVersion';
  }
}

/// Открыт ли [chatId] на экране, который действительно видит пользователь.
///
/// Недостаточно `focused`: приложение может быть в фокусе, но пользователь уже
/// ушёл от компьютера. Поэтому сессия должна быть активной (недавнее
/// взаимодействие) и показывать конец ленты. Иначе уведомление о новом
/// сообщении уместно: пользователь смотрит старую часть чата или вообще
/// переключился на другое окно.
///
/// [includeCurrent] выключают, когда фокус текущего окна проверяется отдельно:
/// presence этого окна может отставать, а устаревший `focused` не должен
/// скрывать уведомление на самом устройстве.
bool isChatVisibleInPresence(
  Iterable<ClientSessionView> sessions,
  String chatId, {
  bool includeCurrent = true,
}) => sessions.any(
  (session) =>
      (includeCurrent || !session.current) &&
      session.online &&
      session.active &&
      session.activeChatId == chatId &&
      session.activeChatAtEnd,
);

/// Должно ли текущее устройство показывать системное уведомление.
///
/// Сервер помечает [ClientSessionView.attention] у одного устройства, чтобы
/// одно событие не всплывало на всех экранах. Если адресации нет (старый
/// сервер), текущий экран не найден или все отметки сняты, возвращается
/// `true`: пропустить запрос подтверждения хуже, чем показать лишнее
/// уведомление.
bool isNotificationTargetInPresence(Iterable<ClientSessionView> sessions) {
  final online = [
    for (final session in sessions)
      if (session.online) session,
  ];
  if (online.isEmpty) return true;
  if (!online.any((session) => session.attention)) return true;
  final current = [
    for (final session in online)
      if (session.current) session,
  ];
  // Своего экрана нет в снимке (например, сессия успела истечь): не берёмся
  // решать за сервер и показываем уведомление.
  if (current.isEmpty) return true;
  return current.any((session) => session.attention);
}

/// Присутствие клиентов и список подключений. Реализуется удалённым API;
/// встроенный агент возвращает пустой список.
abstract interface class ClientSessionApi {
  Stream<List<ClientSessionView>> get clientSessions;

  Future<List<ClientSessionView>> refreshClientSessions();

  /// Умеет ли сервер обновлять манифест без нового рукопожатия.
  ///
  /// false — старый демон или встроенный агент: наблюдатель возможностей
  /// остаётся статичным, а повторный запрос бессмыслен.
  bool get supportsCapabilitiesUpdate;

  /// Публикует изменившийся манифест возможностей.
  ///
  /// Клиент увеличивает ревизию при каждом изменении, хранит её между
  /// перезагрузками и продолжает нумерацию с сохранённого или серверного
  /// значения. Сервер применяет запрос к сессии этого окна, если ревизия
  /// больше принятой ею, поэтому запоздавшая вкладка не откатывает возможности
  /// соседней. Встроенный агент ничего не делает: соседних устройств у него
  /// нет.
  Future<void> updateCapabilities(DeviceCapabilities capabilities);

  /// Убирает другое подключение по fingerprint из списка экранов.
  ///
  /// Это уборка зависшего представления, а не отзыв доступа: экран, который
  /// ещё открыт, сможет пройти рукопожатие заново. Встроенный агент соседей
  /// не имеет, поэтому ничего не делает.
  Future<void> closeClientSession(String id);

  /// Обновляет присутствие.
  ///
  /// Удалённый клиент отправляет изменение сразу и перечитывает список
  /// экранов; встроенный агент ничего не делает, потому что соседей у него нет.
  ///
  /// [visibility] и [activeChatAtEnd] появились позже `focused`: старый
  /// сервер их игнорирует, а новый отличает «окно открыто» от «пользователь
  /// здесь». [activeChatAtEnd] имеет смысл только вместе с [activeChatId].
  ///
  /// [openChatIds], [activeArea] и [activeProjectId] описывают рабочую область
  /// целиком: по ним другой экран видит набор открытых чатов и может
  /// восстановить его при handoff. Передача полей не означает, что все чаты
  /// открыты здесь одновременно; это контекст работы.
  void setPresence({
    bool? focused,
    String? activeChatId,
    bool clearActiveChat = false,
    ClientVisibility? visibility,
    bool? activeChatAtEnd,
    List<String>? openChatIds,
    ClientWorkspaceArea? activeArea,
    String? activeProjectId,
    bool clearActiveProject = false,
  });

  /// Отмечает взаимодействие пользователя для idle-детекта.
  ///
  /// Клиент запоминает время последнего ввода, нажатия или прокрутки и
  /// отправляет его со следующим heartbeat. Частые вызовы не создают запрос на
  /// каждое движение: публикация сглаживается.
  void noteInteraction([DateTime? at]);

  /// Публикует верхнее видимое сообщение для следящих экранов.
  ///
  /// `null` — пользователь у нижней границы: следящий экран тоже должен
  /// оставаться у конца. Метод не перечитывает список экранов и не меняет
  /// unread: это трансляция внимания, а не курсор прочтения. Встроенный агент
  /// и старый сервер ничего не делают.
  void setVisibleSeq(int? seq);

  /// Выключает режим слежения на этом экране.
  ///
  /// Идемпотентно. Ввод снова доступен, если чат не передан другому экрану.
  /// Встроенный агент ничего не делает: у него нет соседних экранов.
  Future<void> stopFollowing();

  /// Умеет ли подключённый сервер ручной выбор основного устройства.
  ///
  /// false — старый демон или встроенный агент: действие «Взять управление»
  /// скрыто, а вычисленный `attention` продолжает работать как раньше.
  bool get supportsControl;

  /// Делает устройство [deviceKey] основным для уведомлений и продолжения.
  ///
  /// Устройство должно иметь живой экран. Сервер не даёт прав на действия:
  /// это только маршрутизация внимания. Ошибка означает, что устройство уже
  /// отключилось или сервер не поддерживает ручной выбор.
  Future<void> takeControl(String deviceKey);

  /// Снимает ручной выбор, если основным было [deviceKey].
  ///
  /// Идемпотентно: отпускание с другого устройства не трогает чужой выбор.
  Future<void> releaseControl(String deviceKey);
}

/// Раздел рабочей области, который пользователь видит на экране.
///
/// Совпадает с порядком вкладок оболочки, но живёт в домене, а не в UI:
/// присутствие и handoff переносят активный раздел между клиентами. Старый
/// сервер поля не присылает, поэтому разбор неизвестного значения даёт `null`
/// и вызывающая сторона считает разделом чаты.
enum ClientWorkspaceArea {
  chats,
  inbox,
  agent,
  projects,
  hosts,
  settings;

  /// Разбирает значение протокола. Неизвестное значение — `null`.
  static ClientWorkspaceArea? parse(Object? value) {
    for (final area in values) {
      if (area.name == value) return area;
    }
    return null;
  }
}

/// Чат в переносимой рабочей области.
///
/// [title] — подпись на момент переноса. Целевой экран мог ещё не загрузить
/// список, а показывать «3 чата» без названий неудобно; title не является
/// ключом, им остаётся [id].
final class ClientWorkspaceChat {
  const ClientWorkspaceChat({required this.id, required this.title});

  final String id;
  final String title;

  Map<String, Object?> toJson() => {'id': id, 'title': title};

  static ClientWorkspaceChat? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    if (id is! String || id.isEmpty) return null;
    final title = raw['title'];
    return ClientWorkspaceChat(id: id, title: title is String ? title : '');
  }
}

/// Снимок рабочей области для переноса на другой экран.
///
/// Это не геометрия окна и не пиксельная прокрутка: набор открытых чатов,
/// активный чат, раздел и проект. Достаточно, чтобы пользователь продолжил
/// работу, но не нужно открывать десять вкладок без спроса.
final class ClientWorkspace {
  const ClientWorkspace({
    this.chats = const [],
    this.activeChatId,
    this.activeArea,
    this.activeProjectId,
  });

  /// Открытые чаты в порядке вкладок. Активный чат входит в список.
  final List<ClientWorkspaceChat> chats;

  /// Чат, который был на экране в источнике.
  final String? activeChatId;

  /// Активный раздел. `null` — старый сервер или источник не прислал.
  final ClientWorkspaceArea? activeArea;

  /// Проект, открытый в источнике.
  final String? activeProjectId;

  /// Сколько чатов переносится.
  int get chatCount => chats.length;

  /// Есть ли что восстанавливать кроме одного чата.
  bool get hasMultipleChats => chats.length > 1;

  /// Пустая область: источник не прислал ничего полезного.
  bool get isEmpty =>
      chats.isEmpty && activeChatId == null && activeProjectId == null;

  Map<String, Object?> toJson() => {
    'chats': [for (final chat in chats) chat.toJson()],
    'activeChatId': ?activeChatId,
    'activeArea': ?activeArea?.name,
    'activeProjectId': ?activeProjectId,
  };

  /// Разбирает снимок из handoff. Неверный объект — `null`.
  static ClientWorkspace? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final chats = <ClientWorkspaceChat>[];
    final rawChats = raw['chats'];
    if (rawChats is List) {
      for (final item in rawChats) {
        final chat = ClientWorkspaceChat.fromJson(item);
        if (chat == null) continue;
        if (chats.any((existing) => existing.id == chat.id)) continue;
        chats.add(chat);
      }
    }
    final activeChatId = raw['activeChatId'];
    final activeProjectId = raw['activeProjectId'];
    final workspace = ClientWorkspace(
      chats: chats,
      activeChatId: activeChatId is String && activeChatId.isNotEmpty
          ? activeChatId
          : null,
      activeArea: ClientWorkspaceArea.parse(raw['activeArea']),
      activeProjectId: activeProjectId is String && activeProjectId.isNotEmpty
          ? activeProjectId
          : null,
    );
    return workspace.isEmpty ? null : workspace;
  }
}

/// Режим handoff чата на другой экран.
///
/// `move` передаёт управление: после подтверждения писать в чат может только
/// целевое представление, а источник показывает, что работа продолжена, и
/// остаётся наблюдателем. `mirror` просто открывает тот же чат на другом
/// экране, не отбирая управление.
enum ClientHandoffMode {
  move,
  mirror;

  /// Разбирает значение протокола. Неизвестное значение считается `move`:
  /// старый клиент не должен случайно получить более слабый режим.
  static ClientHandoffMode parse(Object? value) =>
      value == 'mirror' ? ClientHandoffMode.mirror : ClientHandoffMode.move;

  String get wireName => name;
}

/// Запрос «продолжить чат на этом экране», который ждёт подтверждения.
final class ClientHandoffRequestView {
  const ClientHandoffRequestView({
    required this.id,
    required this.chatId,
    required this.chatTitle,
    required this.fromSessionId,
    required this.fromDeviceName,
    required this.toSessionId,
    required this.mode,
    required this.createdAt,
    required this.expiresAt,
    this.anchorSeq,
    this.workspace,
    this.revision = 0,
  });

  final String id;
  final String chatId;

  /// Заголовок на момент запроса. Может быть пустым у старого сервера.
  final String chatTitle;

  /// Fingerprint исходного экрана: по нему интерфейс находит устройство.
  final String fromSessionId;

  /// Понятное имя исходного устройства для баннера.
  final String fromDeviceName;

  /// Fingerprint целевого экрана.
  final String toSessionId;

  final ClientHandoffMode mode;

  /// Позиция ленты в источнике: `seq` верхнего видимого сообщения.
  ///
  /// Целевой экран открывает чат на этом месте, чтобы продолжить чтение, а
  /// не начинать с конца. Null — источник был у нижней границы.
  final int? anchorSeq;

  /// Рабочая область источника, если запрос просил перенести не только чат.
  ///
  /// `null` — обычная передача одного чата. Набор открытых чатов нужен
  /// целевому экрану, чтобы после подтверждения показать «рабочую область»,
  /// а не оставить пользователя без остальных вкладок.
  final ClientWorkspace? workspace;

  final DateTime createdAt;
  final DateTime expiresAt;

  /// Ревизия снимка handoff. По ней клиент отбрасывает устаревшие ответы.
  final int revision;
}

/// Принятая передача управления чатом.
///
/// Пока запись существует, писать в чат может только [ownerSessionId]. Все
/// остальные представления показывают чат как наблюдение; сервер отдельно
/// отклоняет их изменения кодом `chat_handed_off`.
final class ClientHandoffOwnerView {
  const ClientHandoffOwnerView({
    required this.handoffId,
    required this.chatId,
    required this.ownerSessionId,
    required this.ownerDeviceName,
    required this.mode,
    required this.generation,
    required this.acceptedAt,
    required this.ownedByCurrent,
    this.canRelease = false,
    this.revision = 0,
  });

  final String handoffId;
  final String chatId;

  /// Fingerprint экрана, которому принадлежит управление.
  final String ownerSessionId;

  /// Понятное имя владельца для подписи.
  final String ownerDeviceName;

  /// Режим передачи. Сейчас владение появляется только у `move`.
  final ClientHandoffMode mode;

  /// Монотонное поколение владения: новый перенос увеличивает его.
  final int generation;

  final DateTime acceptedAt;

  /// Владелец — текущее представление, а не соседний экран.
  final bool ownedByCurrent;

  /// Текущее представление — участник передачи и может её снять.
  ///
  /// `false` у третьего экрана: он видит чат только для чтения, но отпускать
  /// чужую передачу сервер ему не разрешит.
  final bool canRelease;

  final int revision;
}

/// Снимок handoff для одного представления.
final class ClientHandoffSnapshot {
  const ClientHandoffSnapshot({
    this.pending = const [],
    this.outgoing = const [],
    this.active = const [],
    this.revision = 0,
  });

  /// Входящие запросы, которые ждут решения этого экрана.
  final List<ClientHandoffRequestView> pending;

  /// Запросы, отправленные этим экраном и ещё не подтверждённые.
  final List<ClientHandoffRequestView> outgoing;

  /// Принятые передачи управления. Сюда попадают все чаты, а не только
  /// текущий: экрану нужно знать, почему ввод в чате недоступен.
  final List<ClientHandoffOwnerView> active;

  final int revision;

  /// Владелец [chatId] или `null`, если чат никому не передан.
  ClientHandoffOwnerView? ownerOf(String chatId) {
    for (final owner in active) {
      if (owner.chatId == chatId) return owner;
    }
    return null;
  }
}

/// Событие handoff из SSE.
///
/// Запрос приходит только целевому экрану, а принятие и завершение передачи
/// — всем: так каждое окно знает, почему чат стал доступен только для чтения.
sealed class ClientHandoffEvent {
  const ClientHandoffEvent({required this.revision});

  final int revision;
}

/// Целевому экрану предлагают продолжить чат. Требует подтверждения.
final class ClientHandoffRequested extends ClientHandoffEvent {
  const ClientHandoffRequested(this.request, {required super.revision});

  final ClientHandoffRequestView request;
}

/// Передача принята. [byCurrentSession] — целевой экран именно этот.
final class ClientHandoffAccepted extends ClientHandoffEvent {
  const ClientHandoffAccepted({
    required this.handoffId,
    required this.chatId,
    required this.toSessionId,
    required this.toDeviceName,
    required this.mode,
    required this.generation,
    required this.byCurrentSession,
    this.canRelease = false,
    this.workspace,
    required super.revision,
  });

  final String handoffId;
  final String chatId;
  final String toSessionId;
  final String toDeviceName;
  final ClientHandoffMode mode;
  final int generation;
  final bool byCurrentSession;

  /// Текущее представление — участник передачи и может её снять.
  final bool canRelease;

  /// Перенесённая рабочая область, если передавали не один чат.
  ///
  /// Событие не перечисляет всех владельцев: снимок `GET /client/handoffs`
  /// содержит их по одному на чат. По [workspace] клиент показывает, что
  /// передана вся область, и обновляет карточки остальных чатов.
  final ClientWorkspace? workspace;
}

/// Целевой экран отклонил запрос.
final class ClientHandoffDeclined extends ClientHandoffEvent {
  const ClientHandoffDeclined({
    required this.handoffId,
    required this.chatId,
    required super.revision,
  });

  final String handoffId;
  final String chatId;
}

/// Запрос снят: истёк, отменён, участник отключился или чат удалён.
final class ClientHandoffCancelled extends ClientHandoffEvent {
  const ClientHandoffCancelled({
    required this.handoffId,
    required this.chatId,
    required this.reason,
    required super.revision,
  });

  final String handoffId;
  final String chatId;

  /// `expired`, `cancelled`, `session_gone` или `chat_deleted`.
  final String reason;
}

/// Владение чатом снято: чат снова можно менять с любого экрана.
final class ClientHandoffEnded extends ClientHandoffEvent {
  const ClientHandoffEnded({
    required this.handoffId,
    required this.chatId,
    required this.generation,
    required this.reason,
    required super.revision,
  });

  final String handoffId;
  final String chatId;
  final int generation;

  /// `cancelled`, `session_gone` или `chat_deleted`.
  final String reason;
}

/// Почему не удалось отправить запрос handoff.
///
/// Домен не знает язык интерфейса: диалог сам выбирает текст по причине.
enum HandoffRequestProblem {
  /// Сервер или целевой экран не умеет handoff.
  unsupported,

  /// По чату уже идёт другая передача или чат уже передан.
  busy,

  /// В черновике или правках есть нерешённый конфликт.
  draftConflict,

  /// Сервер или сеть недоступны.
  unavailable,
}

/// Передача чата на другой экран и наблюдение за ней.
///
/// Отдельный интерфейс от [ClientSessionApi]: старый демон умеет присутствие,
/// но не знает транзакции handoff. Наличие интерфейса не означает, что сервер
/// поддерживает маршруты — это решает [supportsHandoff].
abstract interface class ClientHandoffApi {
  /// Умеет ли подключённый сервер передачу чата.
  ///
  /// false — старый демон без `/client/handoff` или встроенный агент: диалог
  /// экранов скрывает действие, а чат продолжает работать как раньше.
  bool get supportsHandoff;

  /// Умеет ли сервер переносить рабочую область, а не только один чат.
  ///
  /// false — сервер старше поля `supportsWorkspace`: диалог экранов скрывает
  /// перенос всей области, а обычный handoff одного чата продолжает работать.
  bool get supportsWorkspace;

  /// События handoff: входящие запросы, принятие, отказ и завершение.
  Stream<ClientHandoffEvent> get handoffEvents;

  /// Читает снимок: входящие и исходящие запросы и принятые передачи.
  ///
  /// Нужен после переподключения: событие могло прийти, пока SSE был
  /// закрыт, а баннер подтверждения не должен потеряться.
  Future<ClientHandoffSnapshot> refreshHandoffs();

  /// Просит [targetSessionId] продолжить [chatId].
  ///
  /// Бросает [AgentApiException] с кодом `handoff_not_supported`,
  /// `handoff_in_progress`, `chat_handed_off` или `handoff_same_session`.
  ///
  /// [anchorSeq] — позиция ленты в источнике: `seq` верхнего видимого
  /// сообщения. Целевой экран откроет чат там, где пользователь остановился,
  /// а не в конце. Если источник был у нижней границы, якоря нет и целевой
  /// экран решает сам.
  ///
  /// [workspace] — перенести не только чат, но и набор открытых чатов,
  /// активный раздел и проект. Целевой экран обязан объявить
  /// `workspace: true`; иначе сервер отвечает `workspace_not_supported`.
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  });

  /// Подтверждает входящий запрос. Вызывать должен целевой экран.
  Future<void> acceptHandoff(String handoffId);

  /// Отклоняет входящий запрос.
  Future<void> declineHandoff(String handoffId);

  /// Снимает запрос или уже принятую передачу.
  ///
  /// Бросает [AgentApiException] с кодом `handoff_unavailable`, если запись
  /// уже снята, истекла или не принадлежит вызывающему: сервер не отвечает,
  /// была ли она вообще.
  Future<void> cancelHandoff(String handoffId);
}

/// Устройство из реестра агента.
///
/// В отличие от [ClientSessionView], запись остаётся после закрытия всех окон
/// и перезапуска сервера: у неё есть имя и последняя активность. Это не токен
/// и не граница безопасности, а объект для списка устройств и маршрутизации
/// уведомлений.
final class ClientDeviceView {
  const ClientDeviceView({
    required this.id,
    required this.name,
    required this.platform,
    required this.app,
    required this.version,
    required this.firstSeenAt,
    required this.lastSeenAt,
    this.online = false,
    this.sessionCount = 0,
    this.current = false,
    this.trusted = false,
    this.trustedAt,
    this.control = false,
    this.push,
    this.capabilities,
    this.capabilitiesRevision = 0,
    this.approvalPolicy = DeviceApprovalPolicy.none,
    this.approvalPolicyRevision = 0,
  });

  /// `clientId` установки или запасной `deviceId` старого клиента.
  final String id;

  /// Имя, которое видит пользователь. Пустая строка — старый сервер.
  final String name;

  final String platform;
  final String app;
  final String version;
  final DateTime firstSeenAt;
  final DateTime lastSeenAt;

  /// Есть ли у устройства хотя бы одна живая сессия.
  final bool online;

  /// Сколько окон/вкладок устройства подключено сейчас.
  final int sessionCount;

  /// Это устройство текущего экрана.
  final bool current;

  /// Устройство прошло сопряжение и имеет собственный секрет.
  final bool trusted;

  /// Когда устройство последний раз сопрягали. `null` — не сопряжено.
  final DateTime? trustedAt;

  /// Пользователь вручную выбрал устройство основным.
  ///
  /// У офлайн-записи всегда false: сервер сбрасывает выбор, когда исчезает
  /// последний живой экран. Это внимание, а не разрешение на действия.
  final bool control;

  /// Адресные push-настройки устройства. `null` — старый сервер или запись
  /// ещё не заводилась; тогда раздел настроек показывает значения по
  /// умолчанию, но не обещает, что токен уже есть.
  final DevicePushRegistration? push;

  /// Последний известный манифест возможностей устройства.
  ///
  /// `null` — старый клиент, запись до появления манифеста или старый сервер.
  final DeviceCapabilities? capabilities;

  /// Ревизия последнего сохранённого или эффективного манифеста.
  final int capabilitiesRevision;

  /// Серверная политика подтверждений этого устройства.
  ///
  /// Это не манифест интерфейса: устройство с [DeviceApprovalPolicy.none]
  /// видит статус и может отказать, но не подтверждает действия. Старый сервер
  /// поля не присылает, поэтому значение по умолчанию — `none`; интерфейс
  /// скрывает изменение политики, пока сервер не объявит его поддержку.
  final DeviceApprovalPolicy approvalPolicy;

  /// Ревизия политики подтверждений для защиты от устаревших изменений.
  final int approvalPolicyRevision;

  /// Подпись устройства: имя пользователя или приложение и платформа.
  ///
  /// [fallback] приходит из локализации: доменный пакет не знает язык
  /// интерфейса.
  String label({String fallback = ''}) {
    if (name.isNotEmpty) return name;
    final parts = [if (app.isNotEmpty) app, if (platform.isNotEmpty) platform];
    if (parts.isNotEmpty) return parts.join(' · ');
    return fallback;
  }
}

/// Реестр устройств для списка экранов.
///
/// Отделён от [ClientSessionApi]: сессии и реестр меняются по разным причинам,
/// а встроенный агент соседей не имеет. Наличие интерфейса говорит только о
/// том, что клиент умеет реестр; умеет ли его сервер, решает
/// [supportsClientDevices], чтобы старый демон не показывал заведомо
/// неуспешные действия.
abstract interface class ClientDevicesApi {
  /// Умеет ли подключённый агент постоянный реестр устройств.
  ///
  /// false — старый сервер без маршрутов `/client/devices` или встроенный
  /// агент: действия «переименовать» и «отключить все экраны» скрыты, а
  /// присутствие работает как раньше.
  bool get supportsClientDevices;

  /// Умеет ли сервер отдельную политику подтверждений устройства.
  ///
  /// false — старый демон: карточки показывают прежнюю подсказку про
  /// доверенное устройство, а изменение политики скрыто.
  bool get supportsApprovalPolicy;

  /// Может ли этот профиль выдать полное право локальным bootstrap.
  ///
  /// true только у профиля локального демона: приложение читает токен из
  /// `daemon.json` на машине агента. Удалённый экран не получает токен, даже
  /// если подключён по loopback через туннель или прокси.
  bool get canBootstrapApprovals;

  /// Изменения реестра. Новый снимок приходит вместе с присутствием.
  Stream<List<ClientDeviceView>> get clientDevices;

  /// Перечитывает реестр. Нужен при открытии списка и после переподключения.
  Future<List<ClientDeviceView>> refreshClientDevices();

  /// Переименовывает устройство. Пустое имя — ошибка.
  Future<void> renameClientDevice(String id, String name);

  /// Меняет политику подтверждений устройства.
  ///
  /// [expectedRevision] — ревизия, которую видел интерфейс. Устаревшая
  /// ревизия получает `409 approval_policy_revision_conflict`, чтобы два окна
  /// не перезаписывали решение друг друга молча. [bootstrap] разрешён только
  /// локальному экрану и только для текущего устройства: так первый компьютер
  /// получает полное право без удалённого самопарения.
  Future<void> setClientDeviceApprovalPolicy(
    String id,
    DeviceApprovalPolicy policy, {
    required int expectedRevision,
    bool bootstrap = false,
  });

  /// Отключает все экраны устройства, кроме текущего представления.
  Future<void> disconnectClientDevice(String id);
}

/// Общая настройка доверия устройств.
final class DeviceTrustState {
  const DeviceTrustState({
    this.required = false,
    this.revision = 0,
    this.degraded = false,
    this.recoveryKeySet = false,
    this.devicePaired = false,
    this.canPairCurrentDevice = false,
  });

  /// Требовать ли сопряжённое устройство для подключения.
  final bool required;

  /// Монотонная ревизия настройки.
  final int revision;

  /// Настройка включена, но доверенных устройств нет.
  ///
  /// Новые подключения закрыты; сервер отвечает на рукопожатие кодом
  /// `device_trust_degraded`, и открыть доступ можно только одноразовым
  /// ключом восстановления.
  final bool degraded;

  /// Задан ли ключ восстановления.
  final bool recoveryKeySet;

  /// Текущее представление сопряжено: оно предъявило действующий ключ.
  ///
  /// Не путать с доверием записи устройства в реестре: после потери ключа
  /// (переустановка, сброс хранилища секретов) запись остаётся доверенной, а
  /// представление — нет, и интерфейс предлагает сопрячься заново.
  final bool devicePaired;

  /// Текущее устройство может поставить ключ без кода.
  ///
  /// Пока требование выключено: первый ключ на новом агенте или замена
  /// потерянного. При включённом требовании `false`.
  final bool canPairCurrentDevice;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is DeviceTrustState &&
          other.required == required &&
          other.revision == revision &&
          other.degraded == degraded &&
          other.recoveryKeySet == recoveryKeySet &&
          other.devicePaired == devicePaired &&
          other.canPairCurrentDevice == canPairCurrentDevice;

  @override
  int get hashCode => Object.hash(
    required,
    revision,
    degraded,
    recoveryKeySet,
    devicePaired,
    canPairCurrentDevice,
  );
}

/// Результат изменения требования доверия.
///
/// [recoveryKey] не null только в момент выпуска: сервер отдаёт его один раз,
/// а в базе хранит хеш.
final class DeviceTrustUpdate {
  const DeviceTrustUpdate({required this.state, this.recoveryKey});

  final DeviceTrustState state;
  final String? recoveryKey;
}

/// Событие успешного сопряжения устройства.
///
/// Приходит на все окна, но диалог сопряжения сопоставляет его по
/// [pairingId] и показывает успех, не дожидаясь закрытия.
final class DevicePairingEvent {
  const DevicePairingEvent({
    required this.pairingId,
    required this.deviceId,
    required this.deviceName,
    required this.trustedAt,
  });

  final String pairingId;
  final String deviceId;
  final String deviceName;
  final DateTime trustedAt;
}

/// Выданный одноразовый код сопряжения.
final class DevicePairingOffer {
  const DevicePairingOffer({
    required this.id,
    required this.code,
    required this.expiresAt,
  });

  /// Идентификатор окна для отмены.
  final String id;

  /// Код в человекочитаемом виде. Показывается один раз.
  final String code;

  /// Когда код перестанет действовать.
  final DateTime expiresAt;
}

/// Сопряжение и доверие устройств.
///
/// Отдельный интерфейс от [ClientDevicesApi]: старый демон умеет список
/// устройств, но не знает ключей и доверия. Наличие интерфейса не означает,
/// что сервер умеет сопряжение — это решает [supportsDeviceTrust].
abstract interface class DeviceTrustApi {
  /// Умеет ли подключённый сервер сопряжение устройств.
  bool get supportsDeviceTrust;

  /// Последняя известная настройка доверия.
  DeviceTrustState get trustState;

  /// Изменения настройки доверия приходят вместе со снимком устройств.
  Stream<DeviceTrustState> get trustChanges;

  /// Успешные сопряжения. Диалог кода ждёт событие со своим [pairingId].
  Stream<DevicePairingEvent> get pairingEvents;

  /// Перечитывает снимок устройств и возвращает актуальную настройку.
  Future<DeviceTrustState> refreshDeviceTrust();

  /// Сопрягает текущее устройство без кода.
  ///
  /// Доступно, пока требование сопряжения выключено: на первом запуске и для
  /// восстановления после потери ключа. После включения требования новый
  /// ключ ставится только одноразовым кодом с уже сопряжённого устройства.
  Future<void> pairCurrentDevice();

  /// Открывает окно сопряжения и возвращает одноразовый код.
  Future<DevicePairingOffer> startDevicePairing();

  /// Отменяет окно сопряжения. Идемпотентно.
  Future<void> cancelDevicePairing(String id);

  /// Отзывает доверие устройства и закрывает его окна.
  Future<void> revokeDeviceTrust(String deviceId);

  /// Включает или выключает требование доверенного устройства.
  ///
  /// При включении сервер может вернуть одноразовый ключ восстановления.
  Future<DeviceTrustUpdate> setTrustRequired(bool required);

  /// Снимает требование сопряжения одноразовым ключом восстановления.
  ///
  /// Работает без сессии: используется, когда ни одно устройство не может
  /// пройти рукопожатие. После успеха ключ стирается.
  Future<void> recoverDeviceTrust(String recoveryKey);

  /// Вводит код сопряжения на этом устройстве.
  ///
  /// Сохраняет полученный секрет и повторяет рукопожатие. Бросает исключение,
  /// если код неверен, истёк или сервер не поддерживает сопряжение.
  Future<void> claimDevicePairing(String code);
}
