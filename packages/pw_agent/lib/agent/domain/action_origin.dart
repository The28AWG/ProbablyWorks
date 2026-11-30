/// Кто, откуда и когда совершил действие с общим ресурсом.
///
/// [ActionOrigin] — не разрешение и не проверка прав. Это подпись действия:
/// сервер уже решил, можно ли его выполнить, а origin объясняет остальным
/// экранам, почему объект изменился. Устройство по-прежнему остаётся
/// маршрутизацией, а не авторизацией.
///
/// Поля намеренно необязательные: старый демон присылает события без origin,
/// а встроенный агент работает в одном процессе, где отдельного устройства
/// нет. Пустой origin означает «источник неизвестен», а не ошибку.
library;

/// Автор действия.
///
/// Пользователь — действие с экрана или из уведомления. Агент — шаг модели,
/// который сам меняет очередь или состояние. Система — истечение срока,
/// перезапуск и другие решения без человека.
enum ActionActor { user, agent, system }

/// Подпись действия для событий и журналов.
///
/// [sessionFingerprint] — короткий отпечаток представления, а не сырой id
/// сессии: по нему нельзя продолжить чужую сессию. [deviceKey] совпадает с
/// ключом устройства в снимке присутствия ([clientId] или запасной отпечаток
/// заголовков), поэтому интерфейс может сравнить его с текущим экраном.
final class ActionOrigin {
  const ActionOrigin({
    required this.actor,
    this.sessionFingerprint = '',
    this.deviceKey = '',
    this.clientId = '',
    this.deviceName = '',
    this.at,
  });

  /// Действие системы без конкретного устройства.
  static const system = ActionOrigin(actor: ActionActor.system);

  /// Действие самого агента без конкретного устройства.
  static const agent = ActionOrigin(actor: ActionActor.agent);

  /// Кто совершил действие.
  final ActionActor actor;

  /// Короткий отпечаток сессии источника. Пустая строка — источника нет.
  final String sessionFingerprint;

  /// Ключ устройства источника: `clientId` или запасной `deviceId`.
  final String deviceKey;

  /// Стабильный id установки, если клиент его присылал.
  final String clientId;

  /// Имя устройства для подписи. Пустая строка — старый клиент или сервер.
  final String deviceName;

  /// Момент действия. `null` — старый сервер не прислал время.
  final DateTime? at;

  /// Действие пользователя.
  bool get isUser => actor == ActionActor.user;

  /// Пустая подпись: неизвестно ни устройство, ни сессия.
  bool get isAnonymous =>
      sessionFingerprint.isEmpty &&
      deviceKey.isEmpty &&
      clientId.isEmpty &&
      deviceName.isEmpty;

  /// JSON для SSE и HTTP.
  ///
  /// Пустые поля не пишутся: событие не должно раздуваться десятком пустых
  /// ключей, а старый клиент просто не увидит origin.
  Map<String, Object?> toJson() => {
    'actor': actor.name,
    if (sessionFingerprint.isNotEmpty) 'sessionFingerprint': sessionFingerprint,
    if (deviceKey.isNotEmpty) 'deviceKey': deviceKey,
    if (clientId.isNotEmpty) 'clientId': clientId,
    if (deviceName.isNotEmpty) 'deviceName': deviceName,
    if (at != null) 'at': at!.toUtc().toIso8601String(),
  };

  /// Разбирает origin из события, терпимо к старому серверу.
  ///
  /// Неизвестный или отсутствующий `actor` считается пользовательским: это
  /// прежнее поведение, когда все действия приходили от человека. Явные
  /// `agent` и `system` сохраняются, чтобы интерфейс их не подписывал
  /// устройством.
  static ActionOrigin? fromJson(Object? value) {
    if (value is! Map) return null;
    final json = Map<String, dynamic>.from(value);
    final actor = switch (json['actor']) {
      'agent' => ActionActor.agent,
      'system' => ActionActor.system,
      _ => ActionActor.user,
    };
    final at = json['at'];
    return ActionOrigin(
      actor: actor,
      sessionFingerprint: _string(json['sessionFingerprint']),
      deviceKey: _string(json['deviceKey']),
      clientId: _string(json['clientId']),
      deviceName: _string(json['deviceName']),
      at: at is String ? DateTime.tryParse(at) : null,
    );
  }

  static String _string(Object? value) => value is String ? value : '';

  @override
  bool operator ==(Object other) =>
      other is ActionOrigin &&
      other.actor == actor &&
      other.sessionFingerprint == sessionFingerprint &&
      other.deviceKey == deviceKey &&
      other.clientId == clientId &&
      other.deviceName == deviceName &&
      other.at == at;

  @override
  int get hashCode => Object.hash(
    actor,
    sessionFingerprint,
    deviceKey,
    clientId,
    deviceName,
    at,
  );

  @override
  String toString() =>
      'ActionOrigin(${actor.name}, device: $deviceKey, '
      'session: $sessionFingerprint, at: $at)';
}
