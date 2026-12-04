import 'dart:convert';

/// Манифест возможностей устройства из рукопожатия.
///
/// Клиент сообщает, какие поверхности и действия он действительно умеет
/// показывать. Сервер использует манифест в адресном push, в SSE-событиях и в
/// снимках чата и входящих, а клиент скрывает недоступные действия. Пустой
/// манифест не выдаёт прав: это только описание интерфейса, а не доверие
/// устройства.
///
/// В протоколе `null` означает старого клиента, который манифест не присылал.
/// Для него сохраняется прежнее поведение: сервер отдаёт полный diff и кнопки,
/// как будто устройство умеет всё. Отсутствующее поле внутри явно присланного
/// объекта означает `false`: клиент перечислил свои возможности и эту не
/// назвал.
final class DeviceCapabilities {
  const DeviceCapabilities({
    this.diffView = false,
    this.terminal = false,
    this.camera = false,
    this.voice = false,
    this.approvalActions = false,
    this.readState = false,
    this.handoff = false,
    this.workspace = false,
    this.follow = false,
    this.maxPayload = 0,
  });

  /// Возможности обычного desktop-клиента: полный diff, терминал и решения.
  ///
  /// `readState` и `camera` пока не реализованы в интерфейсе, поэтому даже
  /// полный манифест их не обещает. `voice` включается клиентом динамически,
  /// когда есть разрешение и микрофон. Handoff чата поддерживается всеми
  /// нашими поверхностями: баннер подтверждения и переход в чат работают и на
  /// телефоне.
  static const desktop = DeviceCapabilities(
    diffView: true,
    terminal: true,
    approvalActions: true,
    handoff: true,
    workspace: true,
    follow: true,
  );

  /// Предел data-сообщения FCM/APNs/Web Push.
  static const _pushTransportLimit = 4 * 1024;

  /// Компактный манифест телефона: решения есть, а diff и терминал — нет.
  ///
  /// Ограничение payload не даёт push с длинным описанием разбудить телефон
  /// ради текста, который он всё равно не покажет. Заявляем предел
  /// data-сообщения FCM/APNs, а не размер памяти: relay пересылает JSON в
  /// платформенный push.
  static const mobile = DeviceCapabilities(
    approvalActions: true,
    handoff: true,
    workspace: true,
    follow: true,
    maxPayload: _pushTransportLimit,
  );

  /// Манифест браузера: diff есть, локального терминала нет.
  ///
  /// Web Push ограничивает одно сообщение тем же пределом транспорта.
  static const web = DeviceCapabilities(
    diffView: true,
    approvalActions: true,
    handoff: true,
    workspace: true,
    follow: true,
    maxPayload: _pushTransportLimit,
  );

  /// Прежнее поведение для старого клиента или тестового окружения.
  ///
  /// Используется только как значение по умолчанию в UI. В протоколе тот же
  /// смысл несёт `null`, чтобы сервер отличал «не прислал» от явного списка.
  static const legacy = DeviceCapabilities(
    diffView: true,
    terminal: true,
    camera: true,
    voice: true,
    approvalActions: true,
    readState: true,
    handoff: true,
    workspace: true,
    follow: true,
  );

  /// Устройство умеет показывать unified diff в карточке подтверждения.
  final bool diffView;

  /// Устройство умеет открывать интерактивный терминал/PTY.
  final bool terminal;

  /// Устройство умеет добавлять снимок с камеры.
  final bool camera;

  /// Устройство умеет принимать голосовой ввод.
  ///
  /// Клиент объявляет это только при выданном разрешении и найденном
  /// микрофоне; значение меняется на ходу через `PUT /client/capabilities`.
  final bool voice;

  /// Устройство умеет показывать и выполнять действия подтверждения.
  final bool approvalActions;

  /// Устройство умеет восстанавливать общую позицию чтения.
  final bool readState;

  /// Устройство умеет принимать handoff чата.
  final bool handoff;

  /// Устройство умеет восстанавливать не только чат, но и рабочую область:
  /// набор открытых чатов, активный раздел и проект.
  ///
  /// Отдельное поле, а не расширение [handoff]: старый клиент покажет баннер
  /// только для одного чата и не откроет остальные. Сервер не отправляет ему
  /// workspace-запрос, а отвечает отдельной ошибкой.
  final bool workspace;

  /// Устройство умеет режим слежения за другим экраном.
  ///
  /// Это не handoff и не право на запись: целевой экран открывает тот же чат
  /// только для чтения и следует за активным чатом и позицией источника.
  /// Отдельное поле, потому что старый клиент с `handoff` умеет открыть чат,
  /// но не умеет оставаться наблюдателем.
  final bool follow;

  /// Предел одного payload в байтах. Ноль — предел не заявлен.
  ///
  /// Сервер применяет его к адресному push, сокращая необязательные поля.
  /// Сокращение best-effort: обязательные поля и адресация остаются, поэтому
  /// payload может оказаться больше предела, если не помещаются даже они.
  /// К SSE-событиям предел не применяется: там действует только [diffView].
  final int maxPayload;

  /// Разбирает манифест из JSON рукопожатия или снимка присутствия.
  ///
  /// Возвращает `null`, если поля нет или оно не объект: так старый клиент и
  /// старый сервер сохраняют прежнее поведение. Явно присланный объект читается
  /// строго: неизвестное значение bool считается `false`, а `maxPayload`
  /// ограничивается разумным диапазоном, чтобы чужое число не сломало разбор.
  static DeviceCapabilities? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final max = raw['maxPayload'];
    return DeviceCapabilities(
      diffView: raw['diffView'] == true,
      terminal: raw['terminal'] == true,
      camera: raw['camera'] == true,
      voice: raw['voice'] == true,
      approvalActions: raw['approvalActions'] == true,
      readState: raw['readState'] == true,
      handoff: raw['handoff'] == true,
      workspace: raw['workspace'] == true,
      follow: raw['follow'] == true,
      maxPayload: max is num && max.isFinite
          ? max.toInt().clamp(0, _maxPayloadLimit)
          : 0,
    );
  }

  /// Разбирает манифест из сохранённой строки реестра устройств.
  ///
  /// Пустая строка или повреждённый JSON означают «возможности неизвестны»:
  /// это не должно ломать снимок устройств и не должно выдавать лишние права.
  static DeviceCapabilities? fromEncoded(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      return fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  /// Предел `maxPayload`, дальше которого значение считается опечаткой.
  static const _maxPayloadLimit = 1 << 20;

  /// Объединяет манифесты нескольких живых сессий одного устройства.
  ///
  /// Булевы возможности складываются по «или»: если хотя бы один экран умеет
  /// показать diff или подтвердить действие, адресный push не должен терять
  /// эту возможность из-за соседнего окна с урезанным набором. Предел payload
  /// берётся минимальным из положительных значений: push обязан поместиться в
  /// самый строгий транспорт, а ноль означает «предел не заявлен».
  ///
  /// Возвращает `null`, если ни одна сессия манифест не присылала. Это не то
  /// же самое, что пустой манифест: `null` сохраняет прежнее поведение старого
  /// клиента, а пустой объект явно запрещает все поверхности.
  static DeviceCapabilities? combine(Iterable<DeviceCapabilities?> manifests) {
    var seen = false;
    var diffView = false;
    var terminal = false;
    var camera = false;
    var voice = false;
    var approvalActions = false;
    var readState = false;
    var handoff = false;
    var workspace = false;
    var follow = false;
    var maxPayload = 0;
    for (final manifest in manifests) {
      if (manifest == null) continue;
      seen = true;
      diffView = diffView || manifest.diffView;
      terminal = terminal || manifest.terminal;
      camera = camera || manifest.camera;
      voice = voice || manifest.voice;
      approvalActions = approvalActions || manifest.approvalActions;
      readState = readState || manifest.readState;
      handoff = handoff || manifest.handoff;
      workspace = workspace || manifest.workspace;
      follow = follow || manifest.follow;
      if (manifest.maxPayload > 0) {
        maxPayload = maxPayload == 0
            ? manifest.maxPayload
            : manifest.maxPayload < maxPayload
            ? manifest.maxPayload
            : maxPayload;
      }
    }
    if (!seen) return null;
    return DeviceCapabilities(
      diffView: diffView,
      terminal: terminal,
      camera: camera,
      voice: voice,
      approvalActions: approvalActions,
      readState: readState,
      handoff: handoff,
      workspace: workspace,
      follow: follow,
      maxPayload: maxPayload,
    );
  }

  /// JSON-представление для рукопожатия и снимков.
  Map<String, Object?> toJson() => {
    'diffView': diffView,
    'terminal': terminal,
    'camera': camera,
    'voice': voice,
    'approvalActions': approvalActions,
    'readState': readState,
    'handoff': handoff,
    'workspace': workspace,
    'follow': follow,
    'maxPayload': maxPayload,
  };

  /// Строка для колонки реестра устройств.
  String encode() => jsonEncode(toJson());

  /// Копия манифеста с изменёнными полями.
  ///
  /// Нужна динамическому манифесту: микрофон и камера меняются во время
  /// работы, а остальные возможности устройства остаются прежними.
  DeviceCapabilities copyWith({
    bool? diffView,
    bool? terminal,
    bool? camera,
    bool? voice,
    bool? approvalActions,
    bool? readState,
    bool? handoff,
    bool? workspace,
    bool? follow,
    int? maxPayload,
  }) => DeviceCapabilities(
    diffView: diffView ?? this.diffView,
    terminal: terminal ?? this.terminal,
    camera: camera ?? this.camera,
    voice: voice ?? this.voice,
    approvalActions: approvalActions ?? this.approvalActions,
    readState: readState ?? this.readState,
    handoff: handoff ?? this.handoff,
    workspace: workspace ?? this.workspace,
    follow: follow ?? this.follow,
    maxPayload: maxPayload ?? this.maxPayload,
  );

  @override
  bool operator ==(Object other) =>
      other is DeviceCapabilities &&
      other.diffView == diffView &&
      other.terminal == terminal &&
      other.camera == camera &&
      other.voice == voice &&
      other.approvalActions == approvalActions &&
      other.readState == readState &&
      other.handoff == handoff &&
      other.workspace == workspace &&
      other.follow == follow &&
      other.maxPayload == maxPayload;

  @override
  int get hashCode => Object.hash(
    diffView,
    terminal,
    camera,
    voice,
    approvalActions,
    readState,
    handoff,
    workspace,
    follow,
    maxPayload,
  );

  @override
  String toString() =>
      'DeviceCapabilities(diffView: $diffView, terminal: $terminal, '
      'camera: $camera, voice: $voice, approvalActions: $approvalActions, '
      'readState: $readState, handoff: $handoff, workspace: $workspace, '
      'follow: $follow, maxPayload: $maxPayload)';
}

/// Совместимость со старым клиентом и сервером.
///
/// Если манифеста нет, возможности считаются полными: именно так работали
/// клиенты до появления поля. Явно присланный манифест ограничивает поведение.
extension DeviceCapabilitiesFallback on DeviceCapabilities? {
  /// Показывать ли diff в карточках и событиях.
  bool get supportsDiffView => this?.diffView ?? true;

  /// Принимать ли действия подтверждения с этого устройства.
  bool get supportsApprovalActions => this?.approvalActions ?? true;

  /// Открывать ли интерактивный терминал.
  bool get supportsTerminal => this?.terminal ?? true;

  /// Принимать ли handoff чата на этом устройстве.
  ///
  /// В отличие от остальных возможностей, отсутствие манифеста здесь не
  /// означает «умеет»: старый клиент не умеет показать баннер подтверждения и
  /// молча не откроет чат. Поэтому неизвестное значение считается `false`, а
  /// сервер отклоняет такой запрос отдельным кодом, а не оставляет его
  /// висеть без ответа.
  bool get supportsHandoff => this?.handoff ?? false;

  /// Принимать ли handoff рабочей области.
  ///
  /// false у старого клиента: он умеет открыть только один чат и не покажет
  /// остальные. Неизвестный манифест здесь тоже означает «не умеет».
  bool get supportsWorkspace => this?.workspace ?? false;

  /// Умеет ли устройство режим слежения за другим экраном.
  ///
  /// false у старого клиента: он откроет чат по mirror-handoff, но не будет
  /// следовать за источником и не покажет баннер наблюдения. Поэтому источник
  /// предлагает ему только «Показать здесь», а не постоянное слежение.
  bool get supportsFollow => this?.follow ?? false;

  /// Предел payload в байтах; ноль — без заявленного предела.
  int get payloadLimit => this?.maxPayload ?? 0;
}
