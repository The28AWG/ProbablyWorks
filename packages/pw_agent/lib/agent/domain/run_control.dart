/// Ресурс запуска, которым может владеть один экран.
///
/// Сейчас это терминал PTY: несколько окон могут смотреть один запуск, но
/// ввод принимает только владелец. Список оставлен enum-ом, чтобы очередь или
/// другой общий ресурс можно было добавить без изменения формы снимка.
enum RunControlKind {
  /// Интерактивный терминал запуска.
  terminal;

  /// Разбирает вид ресурса из JSON. Неизвестное значение — `null`: сервер
  /// должен явно отклонить запрос, а не подставить вид молча.
  static RunControlKind? parse(Object? raw) {
    for (final kind in values) {
      if (kind.name == raw) return kind;
    }
    return null;
  }
}

/// Устройство, которое сейчас управляет ресурсом.
///
/// Сырой `sessionId` наружу не отдаётся: для снимка достаточно короткого
/// fingerprint, как и в списке экранов. Подпись нужна пользователю («Управление
/// на рабочем Mac»), а не для доступа.
final class RunControlOwner {
  const RunControlOwner({
    required this.sessionFingerprint,
    required this.deviceKey,
    required this.clientId,
    required this.deviceName,
    required this.acquiredAt,
  });

  /// Короткий fingerprint представления, которое держит lease.
  final String sessionFingerprint;

  /// Ключ устройства для группировки окон.
  final String deviceKey;

  /// Стабильный id установки, если клиент его присылал.
  final String clientId;

  /// Человеческое имя устройства.
  final String deviceName;

  /// Когда управление перешло этому экрану.
  final DateTime acquiredAt;

  Map<String, Object?> toJson() => {
    'sessionFingerprint': sessionFingerprint,
    'deviceKey': deviceKey,
    'clientId': clientId,
    'deviceName': deviceName,
    'acquiredAt': acquiredAt.toUtc().toIso8601String(),
  };

  /// Разбирает владельца из снимка. Повреждённая запись — `null`: лучше
  /// показать ресурс свободным, чем угадывать, кто им управляет.
  static RunControlOwner? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final fingerprint = raw['sessionFingerprint'];
    final acquiredAt = DateTime.tryParse('${raw['acquiredAt'] ?? ''}');
    if (fingerprint is! String || fingerprint.isEmpty || acquiredAt == null) {
      return null;
    }
    return RunControlOwner(
      sessionFingerprint: fingerprint,
      deviceKey: '${raw['deviceKey'] ?? ''}',
      clientId: '${raw['clientId'] ?? ''}',
      deviceName: '${raw['deviceName'] ?? ''}',
      acquiredAt: acquiredAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RunControlOwner &&
      other.sessionFingerprint == sessionFingerprint &&
      other.deviceKey == deviceKey &&
      other.clientId == clientId &&
      other.deviceName == deviceName &&
      other.acquiredAt == acquiredAt;

  @override
  int get hashCode => Object.hash(
    sessionFingerprint,
    deviceKey,
    clientId,
    deviceName,
    acquiredAt,
  );
}

/// Экран, который попросил передать ему управление.
///
/// Запрос не отбирает lease: владелец явно отпускает ресурс, после чего
/// сервер может передать его первому ожидающему.
final class RunControlRequester {
  const RunControlRequester({
    required this.sessionFingerprint,
    required this.deviceKey,
    required this.deviceName,
    required this.requestedAt,
  });

  final String sessionFingerprint;
  final String deviceKey;
  final String deviceName;
  final DateTime requestedAt;

  Map<String, Object?> toJson() => {
    'sessionFingerprint': sessionFingerprint,
    'deviceKey': deviceKey,
    'deviceName': deviceName,
    'requestedAt': requestedAt.toUtc().toIso8601String(),
  };

  static RunControlRequester? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final fingerprint = raw['sessionFingerprint'];
    final requestedAt = DateTime.tryParse('${raw['requestedAt'] ?? ''}');
    if (fingerprint is! String || fingerprint.isEmpty || requestedAt == null) {
      return null;
    }
    return RunControlRequester(
      sessionFingerprint: fingerprint,
      deviceKey: '${raw['deviceKey'] ?? ''}',
      deviceName: '${raw['deviceName'] ?? ''}',
      requestedAt: requestedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is RunControlRequester &&
      other.sessionFingerprint == sessionFingerprint &&
      other.deviceKey == deviceKey &&
      other.deviceName == deviceName &&
      other.requestedAt == requestedAt;

  @override
  int get hashCode =>
      Object.hash(sessionFingerprint, deviceKey, deviceName, requestedAt);
}

/// Текущее состояние управления ресурсом запуска.
///
/// Снимок приходит в `GET /chats/{id}/runs`, в событии `runClaimChanged` и в
/// ответах claim/release. Поля `ownedByCurrent` и `requestedByCurrent`
/// вычисляются для конкретного соединения: одно событие получают все окна.
final class RunControlState {
  const RunControlState({
    required this.runId,
    required this.chatId,
    required this.kind,
    required this.generation,
    this.owner,
    this.requests = const [],
    this.ownedByCurrent = false,
    this.requestedByCurrent = false,
    this.terminal = true,
  });

  final String runId;
  final String chatId;
  final RunControlKind kind;

  /// Монотонная версия lease. Клиент присылает её в `expectedGeneration`,
  /// чтобы устаревшее окно не забрало управление у нового владельца.
  final int generation;

  /// Владелец или `null`, если ресурс свободен.
  final RunControlOwner? owner;

  /// Экраны, ожидающие передачи управления.
  final List<RunControlRequester> requests;

  /// Этот экран сейчас владеет ресурсом.
  final bool ownedByCurrent;

  /// Этот экран уже попросил управление.
  final bool requestedByCurrent;

  /// У запуска есть живой PTY. `false` — команда идёт без терминала (stdin,
  /// виртуальный Host), и показывать управление нечем.
  final bool terminal;

  bool get isFree => owner == null;

  /// Есть ли запрос на передачу от другого экрана.
  bool get hasRequests => requests.isNotEmpty;

  /// Имя владельца для подписи. Пустая строка — сервер не знает устройство.
  String get ownerName => owner?.deviceName ?? '';

  RunControlState copyWith({
    String? runId,
    String? chatId,
    RunControlKind? kind,
    int? generation,
    RunControlOwner? owner,
    bool clearOwner = false,
    List<RunControlRequester>? requests,
    bool? ownedByCurrent,
    bool? requestedByCurrent,
    bool? terminal,
  }) => RunControlState(
    runId: runId ?? this.runId,
    chatId: chatId ?? this.chatId,
    kind: kind ?? this.kind,
    generation: generation ?? this.generation,
    owner: clearOwner ? null : (owner ?? this.owner),
    requests: requests ?? this.requests,
    ownedByCurrent: ownedByCurrent ?? this.ownedByCurrent,
    requestedByCurrent: requestedByCurrent ?? this.requestedByCurrent,
    terminal: terminal ?? this.terminal,
  );

  Map<String, Object?> toJson({
    bool? ownedByCurrent,
    bool? requestedByCurrent,
  }) => {
    'runId': runId,
    'chatId': chatId,
    'kind': kind.name,
    'generation': generation,
    'owner': owner?.toJson(),
    'requests': [for (final request in requests) request.toJson()],
    'ownedByCurrent': ownedByCurrent ?? this.ownedByCurrent,
    'requestedByCurrent': requestedByCurrent ?? this.requestedByCurrent,
    'terminal': terminal,
  };

  /// Разбирает снимок lease. Неизвестный вид ресурса делает снимок `null`:
  /// клиент не должен показывать управление, которого не понимает.
  static RunControlState? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final runId = raw['runId'];
    final chatId = raw['chatId'];
    final kind = RunControlKind.parse(raw['kind']);
    final generation = raw['generation'];
    if (runId is! String ||
        runId.isEmpty ||
        chatId is! String ||
        chatId.isEmpty ||
        kind == null ||
        generation is! num ||
        !generation.isFinite) {
      return null;
    }
    final requests = <RunControlRequester>[];
    final rawRequests = raw['requests'];
    if (rawRequests is List) {
      for (final item in rawRequests) {
        final request = RunControlRequester.fromJson(item);
        if (request != null) requests.add(request);
      }
    }
    return RunControlState(
      runId: runId,
      chatId: chatId,
      kind: kind,
      generation: generation.toInt(),
      owner: RunControlOwner.fromJson(raw['owner']),
      requests: requests,
      ownedByCurrent: raw['ownedByCurrent'] == true,
      requestedByCurrent: raw['requestedByCurrent'] == true,
      terminal: raw['terminal'] != false,
    );
  }
}
