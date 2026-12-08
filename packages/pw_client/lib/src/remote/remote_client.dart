part of '../remote_agent_api.dart';

/// Клиенты, устройства, присутствие, companion и гостевая ссылка.
///
/// Примесь не импортирует другие домены и ходит только в ядро транспорта.
mixin RemoteClientMethods on RemoteAgentCore {
  /// Текущий манифест возможностей для рукопожатия и наблюдателей.
  DeviceCapabilities? get capabilities => _capabilities;

  /// Обновляет присутствие и сразу отправляет его вместе со списком экранов.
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
  }) {
    if (visibility != null) {
      _visibility = visibility;
      // Видимость и фокус описывают одно состояние. Держим `focused` в
      // согласии, чтобы старый сервер без `visibility` вёл себя как раньше.
      _focused = visibility == ClientVisibility.foreground;
    } else if (focused != null) {
      _focused = focused;
      // Сервер предпочитает `visibility`, поэтому обновление только `focused`
      // потерялось бы, если видимость уже отправлялась. Синхронизируем поле,
      // не затирая неизвестное клиенту `locked`.
      if (_visibility != null && _visibility != ClientVisibility.locked) {
        _visibility = focused
            ? ClientVisibility.foreground
            : ClientVisibility.background;
      }
    }
    if (activeChatAtEnd != null) _activeChatAtEnd = activeChatAtEnd;
    if (clearActiveChat) {
      _activeChatId = null;
    } else if (activeChatId != null) {
      _activeChatId = activeChatId;
    }
    if (openChatIds != null) {
      _workspacePresence = true;
      _openChatIds = [
        for (final id in {...openChatIds})
          if (id.isNotEmpty) id,
      ];
    }
    if (activeArea != null) {
      _workspacePresence = true;
      _activeArea = activeArea;
    }
    if (clearActiveProject) {
      _workspacePresence = true;
      _activeProjectId = null;
    } else if (activeProjectId != null) {
      _workspacePresence = true;
      _activeProjectId = activeProjectId;
    }
    if (!_disposed) unawaited(_publishPresence());
  }

  Future<void> stopFollowing() async {
    await _send('DELETE', '/client/follow');
    await _refreshClientSessionsQuietly();
  }

  /// Отправляет актуальное присутствие и сразу перечитывает список экранов.
  ///
  /// После долгой фоновой вкладки heartbeat мог не дойти, и сессия успела
  /// истечь. Успешный heartbeat после возврата фокуса восстанавливает её, а
  /// повторное чтение снимает устаревший список, в котором текущего экрана нет.
  Future<void> _publishPresence() async {
    await _sendHeartbeat();
    if (!_disposed) await _refreshClientSessionsQuietly();
  }

  /// Завершается, когда сервер получил актуальный набор открытых чатов.
  ///
  /// Обычно ждать не нужно: снимок чата читается после подписки. Метод нужен
  /// сценариям и тестам, где важно не потерять самое первое тяжёлое событие,
  /// пришедшее сразу после открытия потока.
  Future<void> syncChatSubscriptions() => _syncChatSubscriptions();

  Stream<List<ClientDeviceView>> get clientDevices =>
      _clientDeviceChanges.stream;

  bool get supportsClientDevices => _supportsClientDevices;

  bool get supportsDevicePush => _supportsDevicePush;

  bool get supportsCapabilitiesUpdate => _supportsCapabilitiesUpdate;

  Future<void> updateCapabilities(DeviceCapabilities capabilities) {
    _pendingCapabilities = capabilities;
    _capabilitiesDirty = true;
    final inFlight = _capabilitiesInFlight;
    if (inFlight != null) return inFlight;
    final done = Completer<void>();
    _capabilitiesInFlight = done.future;
    unawaited(_drainCapabilities(done));
    return done.future;
  }

  /// Отправляет накопленные изменения манифеста по одному запросу.
  ///
  /// Разрешение на камеру и событие жизненного цикла могут прийти подряд:
  /// отправлять каждое отдельно незачем. Пока запрос летит, следующее
  /// состояние только помечается грязным, и цикл отправит последнее.
  Future<void> _drainCapabilities(Completer<void> done) async {
    try {
      while (_capabilitiesDirty && !_disposed) {
        _capabilitiesDirty = false;
        final next = _pendingCapabilities;
        if (next == null) continue;
        await _sendCapabilities(next);
      }
    } finally {
      _capabilitiesInFlight = null;
      if (!done.isCompleted) done.complete();
    }
  }

  /// Публикует один манифест и принимает серверное состояние.
  ///
  /// Локальное значение ставится сразу: интерфейс не должен ждать сети, чтобы
  /// перестать показывать отозванное действие. Ответ авторитетен: при
  /// конфликте ревизий сервер возвращает свой манифест, и клиент догоняет его,
  /// а не остаётся со своим. Принятый номер сохраняется в [ClientSessionStore]:
  /// после перезагрузки клиент продолжает нумерацию, а не шлёт ноль.
  Future<void> _sendCapabilities(DeviceCapabilities capabilities) async {
    _capabilities = capabilities;
    try {
      await _ensureSession();
      if (_disposed || _sessionId == null) return;
      _rememberCapabilitiesRevision(_capabilitiesRevision + 1);
      final revision = _capabilitiesRevision;
      final json = await _send(
        'PUT',
        '/client/capabilities',
        body: {
          'capabilitiesRevision': revision,
          'capabilities': capabilities.toJson(),
        },
      );
      _supportsCapabilitiesUpdate = true;
      if (json is Map) {
        final accepted = json['capabilitiesRevision'];
        if (accepted is num && accepted.isFinite) {
          _rememberCapabilitiesRevision(accepted.toInt());
        }
        final manifest = DeviceCapabilities.fromJson(json['capabilities']);
        if (manifest != null) _capabilities = manifest;
      }
    } on AgentApiException catch (error) {
      // Старый демон не знает маршрута: повторять бессмысленно. Сеть и
      // временные ошибки сервера оставляют возможность включённой, чтобы
      // следующее изменение попробовало снова.
      if (error.status == 404 || error.status == 405) {
        _supportsCapabilitiesUpdate = false;
        return;
      }
    } on Object {
      // Следующее изменение или рукопожатие синхронизирует манифест.
    }
  }

  bool get supportsHandoff => _supportsHandoff;

  /// Умеет ли подключённый сервер режим слежения вторым экраном.
  ///
  /// Не входит в [ClientHandoffApi]: источник проверяет не сервер, а манифест
  /// целевого экрана. Поле оставлено публичным для диагностики и будущих
  /// поверхностей, которые не открывают диалог экранов.
  bool get supportsFollow => _supportsFollow;

  bool get supportsHostHandoff => _supportsHostHandoff;

  bool get supportsCompanionUpload => _supportsCompanionUpload;

  /// Открывает окно «Добавить с телефона» для черновика [chatId].
  ///
  /// Сервер возвращает короткоживущий секрет и короткий код. Ссылка строится
  /// на клиенте: так она указывает на тот адрес, по которому это устройство
  /// уже подключено, и не зависит от `Host` в запросе. Если демон задал
  /// публичный адрес (`baseUrl`), он важнее: за SSH-туннелем локальный
  /// `127.0.0.1` телефону недоступен.
  Future<CompanionUploadGrant> createCompanionGrant(
    String chatId, {
    List<String>? chatIds,
    bool deposit = false,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/client/companion/grants',
        body: {
          'chatId': chatId,
          if (deposit) 'deposit': true,
          'chatIds': ?chatIds,
        },
      );
      _supportsCompanionUpload = true;
      final map = _asMap(json);
      final secret = _string(map, 'secret');
      final code = _string(map, 'code');
      final path = _string(map, 'path');
      final base = _string(map, 'baseUrl');
      final expiresInMs = _int(map, 'expiresInMs');
      final root = base.isEmpty ? baseUri : Uri.parse(base);
      // Сохраняем префикс reverse proxy: `baseUrl` может быть
      // `https://host/pw`, и страница живёт по `/pw/companion`.
      final prefix = root.path.replaceAll(RegExp(r'/+$'), '');
      final page = path.isEmpty ? '/companion' : path;
      final link = root.replace(
        path: '$prefix$page',
        query: null,
        fragment: 's=$secret&c=$code',
      );
      return CompanionUploadGrant(
        id: _string(map, 'grantId'),
        url: link.toString(),
        code: code,
        // Остаток срока вычисляет сервер: часы устройства могут расходиться
        // с демоном, а QR должен жить ровно столько, сколько окно на сервере.
        expiresAt: expiresInMs > 0
            ? DateTime.now().toUtc().add(Duration(milliseconds: expiresInMs))
            : _time(map, 'expiresAt'),
        maxBytes: _int(map, 'maxBytes'),
        maxAttachments: _int(map, 'maxAttachments'),
        allowText: map['allowText'] == true,
        allowAttachments: map['allowAttachments'] == true,
        mode: map['mode'] == CompanionUploadMode.deposit.name
            ? CompanionUploadMode.deposit
            : CompanionUploadMode.draft,
        chats: _companionChats(map['chats']),
      );
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsCompanionUpload = false;
      rethrow;
    }
  }

  Future<void> revokeCompanionGrant(String grantId) async {
    await _send(
      'DELETE',
      '/client/companion/grants/${Uri.encodeComponent(grantId)}',
    );
  }

  bool get supportsGuestHandoff => _supportsGuestHandoff;

  /// Открывает гостевую ссылку на [chatId].
  ///
  /// Ссылка строится на клиенте, как и у загрузки с телефона: так она указывает
  /// на адрес, по которому это устройство уже подключено. Публичный адрес
  /// демона (`baseUrl`) важнее: за SSH-туннелем `127.0.0.1` чужому экрану
  /// недоступен.
  Future<GuestHandoffGrant> createGuestHandoff(
    String chatId,
    GuestHandoffScope scope,
  ) async {
    try {
      final json = await _send(
        'POST',
        '/client/handoff/guest',
        body: {'chatId': chatId, 'scope': scope.name},
      );
      _supportsGuestHandoff = true;
      final map = _asMap(json);
      final secret = _string(map, 'secret');
      final path = _string(map, 'path');
      final base = _string(map, 'baseUrl');
      final expiresInMs = _int(map, 'expiresInMs');
      final root = base.isEmpty ? baseUri : Uri.parse(base);
      // Сохраняем префикс reverse proxy: `baseUrl` может быть
      // `https://host/pw`, и страница живёт по `/pw/handoff`.
      final prefix = root.path.replaceAll(RegExp(r'/+$'), '');
      final page = path.isEmpty ? '/handoff' : path;
      final link = root.replace(
        path: '$prefix$page',
        query: null,
        fragment: 's=$secret',
      );
      return GuestHandoffGrant(
        id: _string(map, 'grantId'),
        url: link.toString(),
        chatId: _string(map, 'chatId'),
        chatTitle: _string(map, 'chatTitle'),
        scope: GuestHandoffScope.parse(map['scope']) ?? scope,
        // Остаток срока считает сервер: часы устройства могут расходиться,
        // а ссылка должна жить ровно столько, сколько запись на сервере.
        expiresAt: expiresInMs > 0
            ? DateTime.now().toUtc().add(Duration(milliseconds: expiresInMs))
            : _time(map, 'expiresAt'),
      );
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsGuestHandoff = false;
      rethrow;
    }
  }

  Future<void> confirmGuestHandoff(String grantId, String code) async {
    await _send(
      'POST',
      '/client/handoff/guest/${Uri.encodeComponent(grantId)}/confirm',
      body: {'code': code},
    );
  }

  Future<void> revokeGuestHandoff(String grantId) async {
    await _send(
      'DELETE',
      '/client/handoff/guest/${Uri.encodeComponent(grantId)}',
    );
  }

  Stream<GuestHandoffUpdate> get guestHandoffUpdates =>
      _guestHandoffChanges.stream;

  Stream<ClientHandoffEvent> get handoffEvents => _handoffChanges.stream;

  /// Читает снимок handoff.
  ///
  /// Старый демон отвечает 404/501: признак поддержки снимается, действие в
  /// интерфейсе скрывается, а остальная синхронизация продолжает работать.
  Future<ClientHandoffSnapshot> refreshHandoffs() async {
    try {
      final json = await _get('/client/handoffs');
      _supportsHandoff = json['supportsHandoff'] == true;
      _supportsWorkspace = json['supportsWorkspace'] == true;
      final snapshot = _handoffSnapshotFrom(json);
      // Снимок заменяет локальное состояние целиком: события могли не дойти,
      // пока SSE был закрыт, и частичное слияние оставило бы фантомный запрос.
      _handoffSnapshot = snapshot;
      return snapshot;
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) {
        _supportsHandoff = false;
        _supportsWorkspace = false;
      }
      rethrow;
    }
  }

  /// Просит целевой экран продолжить чат.
  ///
  /// Ответ приходит до подтверждения: это ещё не передача, а запрос. Событие
  /// `handoffAccepted`/`handoffDeclined` придёт по SSE.
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) async {
    try {
      final json = await _send(
        'POST',
        '/client/handoff',
        body: {
          'chatId': chatId,
          'targetSession': targetSessionId,
          'mode': mode.wireName,
          'anchorSeq': ?anchorSeq,
          if (workspace) 'workspace': true,
        },
      );
      _supportsHandoff = true;
      return _handoffRequestFrom(_asMap(json));
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) {
        _supportsHandoff = false;
        _supportsWorkspace = false;
      }
      rethrow;
    }
  }

  Future<void> acceptHandoff(String handoffId) async {
    await _send(
      'POST',
      '/client/handoff/${Uri.encodeComponent(handoffId)}/accept',
    );
    await _refreshHandoffsQuietly();
  }

  Future<void> declineHandoff(String handoffId) async {
    await _send(
      'POST',
      '/client/handoff/${Uri.encodeComponent(handoffId)}/decline',
    );
    await _refreshHandoffsQuietly();
  }

  Future<void> cancelHandoff(String handoffId) async {
    // Снимок после отмены читает вызывающий: ему нужно знать, свободен ли чат
    // на самом деле, а второй запрос здесь был бы лишним.
    await _send('DELETE', '/client/handoff/${Uri.encodeComponent(handoffId)}');
  }

  Future<void> _refreshHandoffsQuietly() async {
    try {
      await refreshHandoffs();
    } on Object {
      // Следующее событие или переподключение повторит попытку.
    }
  }

  static bool _isMissingHandoffRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  bool get supportsDeviceRequests => _supportsDeviceRequests;

  Stream<DeviceRequestEvent> get deviceRequestEvents =>
      _deviceRequestChanges.stream;

  /// Читает снимок запросов этого устройства.
  ///
  /// Устаревший ответ не возвращается вызывающему: события и HTTP-ответы идут
  /// вперемешку, и уже закрытый запрос не должен снова появиться карточкой.
  Future<DeviceRequestSnapshot> refreshDeviceRequests() async {
    try {
      final json = await _get('/client/device-requests');
      _supportsDeviceRequests =
          json['supportsDeviceRequests'] == true || _supportsDeviceRequests;
      final revision = _int(json, 'revision');
      final pending = <DeviceRequestView>[];
      final raw = json['pending'];
      if (raw is List) {
        for (final item in raw) {
          final request = DeviceRequestView.fromJson(item, revision: revision);
          if (request == null) continue;
          pending.add(request);
        }
      }
      final snapshot = DeviceRequestSnapshot(
        pending: pending,
        revision: revision,
      );
      if (snapshot.revision >= _deviceRequestSnapshot.revision) {
        _deviceRequestSnapshot = snapshot;
      }
      return _deviceRequestSnapshot;
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  Future<void> acceptDeviceRequest(
    String requestId, {
    Map<String, Object?> result = const {},
  }) async {
    try {
      await _send(
        'POST',
        '/client/device-requests/${Uri.encodeComponent(requestId)}/accept',
        body: {'result': result},
      );
      _supportsDeviceRequests = true;
      await _refreshDeviceRequestsQuietly();
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  Future<void> declineDeviceRequest(String requestId, {String? reason}) async {
    try {
      await _send(
        'POST',
        '/client/device-requests/${Uri.encodeComponent(requestId)}/decline',
        body: {'reason': ?reason},
      );
      _supportsDeviceRequests = true;
      await _refreshDeviceRequestsQuietly();
    } on AgentApiException catch (error) {
      if (_isMissingHandoffRoute(error)) _supportsDeviceRequests = false;
      rethrow;
    }
  }

  Future<void> _refreshDeviceRequestsQuietly() async {
    try {
      await refreshDeviceRequests();
    } on Object {
      // Следующее событие или переподключение повторит попытку.
    }
  }

  Future<List<ClientDeviceView>> refreshClientDevices() async {
    try {
      final json = await _get('/client/devices');
      // Маршрут ответил: даже пустой список означает новый сервер.
      _supportsClientDevices = true;
      _applyClientDevices(json);
      return _clientDevices;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
  }

  /// Переименовывает устройство и обновляет снимок реестра.
  ///
  /// Список перечитывается, а не правится по ответу: вместе с именем сервер
  /// мог обновить последнюю активность и состав живых сессий. Сессии тоже
  /// перечитываются: подпись живого устройства берётся из снимка присутствия,
  /// и без нового снимка диалог показал бы старое имя, если событие SSE
  /// задержалось.
  Future<void> renameClientDevice(String id, String name) async {
    try {
      await _send(
        'PATCH',
        '/client/devices/${Uri.encodeComponent(id)}',
        body: {'name': name},
      );
      _supportsClientDevices = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  Future<void> setClientDeviceApprovalPolicy(
    String id,
    DeviceApprovalPolicy policy, {
    required int expectedRevision,
    bool bootstrap = false,
  }) async {
    try {
      await _send(
        'PUT',
        '/client/devices/${Uri.encodeComponent(id)}/approval-policy',
        body: {
          'approvalPolicy': policy.wireName,
          'expectedRevision': expectedRevision,
          if (bootstrap) 'bootstrap': true,
          // Токен уходит только вместе с bootstrap и только у локального
          // профиля. Сервер требует его вместо одного лишь loopback.
          if (bootstrap && localBootstrapToken.isNotEmpty)
            'localToken': localBootstrapToken,
        },
      );
      _supportsClientDevices = true;
      _supportsApprovalPolicy = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) {
        _supportsClientDevices = false;
        _supportsApprovalPolicy = false;
      }
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  Future<void> disconnectClientDevice(String id) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(id)}/sessions',
      );
      _supportsClientDevices = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsClientDevices = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  bool get supportsDeviceTrust => _supportsDeviceTrust;

  DeviceTrustState get trustState => _trustState;

  Stream<DeviceTrustState> get trustChanges => _trustChanges.stream;

  Stream<DevicePairingEvent> get pairingEvents => _pairingEvents.stream;

  Future<DeviceTrustState> refreshDeviceTrust() async {
    await refreshClientDevices();
    return _trustState;
  }

  Future<DevicePairingOffer> startDevicePairing() async {
    try {
      final json = await _send('POST', '/client/pairing/start');
      _supportsDeviceTrust = true;
      final map = _asMap(json);
      final id = map['id'];
      final code = map['code'];
      final expiresAt = _date(map['expiresAt']);
      if (id is! String ||
          id.isEmpty ||
          code is! String ||
          code.isEmpty ||
          expiresAt == null) {
        throw const AgentApiException(
          500,
          'bad_response',
          'pairing response is incomplete',
        );
      }
      return DevicePairingOffer(id: id, code: code, expiresAt: expiresAt);
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
  }

  Future<void> cancelDevicePairing(String id) async {
    await _send('DELETE', '/client/pairing/${Uri.encodeComponent(id)}');
  }

  Future<void> revokeDeviceTrust(String deviceId) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(deviceId)}/trust',
      );
      _supportsDeviceTrust = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
    await _refreshClientSessionsQuietly();
    await _refreshClientDevicesQuietly();
  }

  Future<DeviceTrustUpdate> setTrustRequired(bool required) async {
    try {
      final json = await _send(
        'PUT',
        '/client/devices/trust',
        body: {'required': required, 'expectedRevision': _trustState.revision},
      );
      _supportsDeviceTrust = true;
      final map = _asMap(json);
      final state = DeviceTrustState(
        required: map['required'] == true,
        revision: map['revision'] is num
            ? (map['revision'] as num).toInt()
            : _trustState.revision + 1,
        degraded: map['trustDegraded'] == true,
        recoveryKeySet: map['recoveryKeySet'] == true,
        devicePaired: map['devicePaired'] == true || _trustState.devicePaired,
        canPairCurrentDevice: map['canPairCurrentDevice'] == true,
      );
      _applyTrustState(state);
      return DeviceTrustUpdate(
        state: state,
        recoveryKey: map['recoveryKey'] is String
            ? map['recoveryKey'] as String
            : null,
      );
    } on AgentApiException catch (error) {
      if (error.code == 'trust_revision_conflict') {
        // Снимок устарел: перечитываем, чтобы следующая попытка отправляла
        // актуальную ревизию, а не тот же отказ.
        await _refreshClientDevicesQuietly();
      }
      if (_isMissingDevicesRoute(error)) _supportsDeviceTrust = false;
      rethrow;
    }
  }

  Future<void> recoverDeviceTrust(String recoveryKey) async {
    final Object? json;
    try {
      json = await _sendRaw(
        'POST',
        '/client/trust/recover',
        body: {'recoveryKey': recoveryKey},
        session: null,
      );
    } on AgentApiException {
      _setStatus(AgentStatus.offline);
      rethrow;
    }
    final map = _asMap(json);
    _applyTrustState(
      DeviceTrustState(
        required: false,
        revision: map['revision'] is num
            ? (map['revision'] as num).toInt()
            : _trustState.revision,
        degraded: false,
        recoveryKeySet: false,
        canPairCurrentDevice: true,
      ),
    );
    // Сессии не было: открываем её заново уже без требования. Ключ уже
    // сгорел на сервере, поэтому отказ нового рукопожатия не делает
    // восстановление неуспешным: профиль догонит следующий повтор.
    try {
      await _restartSession();
    } on Object {
      // Ошибка уже отметила профиль офлайн; отдельного сообщения не нужно.
    }
  }

  Future<void> claimDevicePairing(String code) async {
    final Object? json;
    try {
      json = await _sendRaw(
        'POST',
        '/client/pairing/claim',
        body: {'code': code},
        session: null,
      );
    } on AgentApiException {
      // Без сессии профиль не «на связи», даже если сервер ответил отказом.
      _setStatus(AgentStatus.offline);
      rethrow;
    }
    final map = _asMap(json);
    final token = map['deviceToken'];
    if (token is! String || token.isEmpty) {
      throw const AgentApiException(
        500,
        'bad_response',
        'deviceToken is missing in pairing response',
      );
    }
    await _deviceCredentials.write(_deviceCredentialKey, token);
    _supportsDeviceTrust = true;
    await _restartSession();
  }

  Future<void> pairCurrentDevice() async {
    final json = await _send('POST', '/client/devices/self/pair');
    final map = _asMap(json);
    final token = map['deviceToken'];
    if (token is! String || token.isEmpty) {
      throw const AgentApiException(
        500,
        'bad_response',
        'deviceToken is missing in self-pairing response',
      );
    }
    await _deviceCredentials.write(_deviceCredentialKey, token);
    _supportsDeviceTrust = true;
    _applyTrustState(
      DeviceTrustState(
        required: _trustState.required,
        revision: _trustState.revision,
        degraded: _trustState.degraded,
        recoveryKeySet: _trustState.recoveryKeySet,
        devicePaired: true,
      ),
    );
    await _restartSession();
  }

  Future<DevicePushRegistration?> devicePush(String deviceId) async {
    try {
      final json = await _get(
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
      );
      _supportsDevicePush = true;
      return _devicePushFromEnvelope(json);
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
  }

  Future<void> registerDevicePushToken(
    String deviceId,
    String token, {
    String platform = '',
    int? utcOffsetMinutes,
  }) async {
    try {
      await _send(
        'PUT',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
        body: {
          'token': token,
          'platform': platform,
          // Смещение зоны едет вместе с токеном: сервер не знает, где стоит
          // устройство, и иначе считал бы тихие часы в чужом времени.
          'utcOffsetMinutes': ?utcOffsetMinutes,
        },
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  Future<void> saveDevicePushPreferences(
    String deviceId, {
    required DevicePushPolicy policy,
    required DeviceQuietHours quietHours,
    int? expectedRevision,
  }) async {
    try {
      await _send(
        'PATCH',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
        body: {
          'policy': policy.wireName,
          'quietHours': {
            'enabled': quietHours.enabled,
            'startMinutes': quietHours.startMinutes,
            'endMinutes': quietHours.endMinutes,
            'utcOffsetMinutes': quietHours.utcOffsetMinutes,
          },
          'expectedRevision': ?expectedRevision,
        },
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  Future<void> revokeDevicePushToken(String deviceId) async {
    try {
      await _send(
        'DELETE',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push',
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
    await _refreshClientDevicesQuietly();
  }

  Future<void> testDevicePush(String deviceId) async {
    try {
      await _send(
        'POST',
        '/client/devices/${Uri.encodeComponent(deviceId)}/push/test',
      );
      _supportsDevicePush = true;
    } on AgentApiException catch (error) {
      if (_isMissingDevicesRoute(error)) _supportsDevicePush = false;
      rethrow;
    }
  }

  /// Достаёт настройки из конверта `{deviceId, push}`.
  DevicePushRegistration? _devicePushFromEnvelope(Map<String, dynamic> json) =>
      _devicePushRegistration(
        json['push'],
        deviceId: '${json['deviceId'] ?? ''}',
      );

  /// Разбирает объект push-настроек из снимка устройства или конверта.
  static DevicePushRegistration? _devicePushRegistration(
    Object? raw, {
    required String deviceId,
  }) {
    if (raw is! Map) return null;
    final quiet = raw['quietHours'];
    return DevicePushRegistration(
      deviceId: '${raw['deviceId'] ?? deviceId}',
      policy: DevicePushPolicy.parse(raw['policy']),
      quietHours: quiet is Map
          ? DeviceQuietHours(
              enabled: quiet['enabled'] == true,
              startMinutes: quiet['startMinutes'] is num
                  ? (quiet['startMinutes'] as num).toInt()
                  : 22 * 60,
              endMinutes: quiet['endMinutes'] is num
                  ? (quiet['endMinutes'] as num).toInt()
                  : 8 * 60,
              utcOffsetMinutes: quiet['utcOffsetMinutes'] is num
                  ? (quiet['utcOffsetMinutes'] as num).toInt()
                  : 0,
            )
          : const DeviceQuietHours(),
      hasToken: raw['hasToken'] == true,
      revision: raw['revision'] is num ? (raw['revision'] as num).toInt() : 0,
      platform: '${raw['platform'] ?? ''}',
      tokenUpdatedAt: _date(raw['tokenUpdatedAt']),
      revokedAt: _date(raw['revokedAt']),
    );
  }

  /// Ошибка означает, что подключённый сервер не знает маршруты устройств.
  ///
  /// `404 device_not_found` сюда не входит: это ответ нового сервера на
  /// переименование неизвестного устройства, и он не должен скрывать
  /// действие реестра.
  static bool _isMissingDevicesRoute(AgentApiException error) =>
      error.code == 'not_supported' ||
      (error.status == 404 && error.code == 'not_found');

  Future<void> _refreshClientDevicesQuietly() async {
    try {
      await refreshClientDevices();
    } on Object {
      // Следующее событие присутствия или открытие списка повторит попытку.
    }
  }

  Future<HostHandoffPreview> previewHostHandoff(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
  }) async {
    final query = Uri(
      queryParameters: {
        'targetHostId': targetHostId,
        'targetWorkspace': ?targetWorkspace,
      },
    ).query;
    final json = await _get('/chats/$chatId/host-handoff?$query');
    return _hostHandoffPreview(json);
  }

  Future<HostHandoffResult> handoffHost(
    String chatId, {
    required String targetHostId,
    String? targetWorkspace,
    int? expectedRevision,
  }) async {
    final json = await _send(
      'POST',
      '/chats/$chatId/host-handoff',
      body: {
        'targetHostId': targetHostId,
        'targetWorkspace': ?targetWorkspace,
        'expectedRevision': ?expectedRevision,
      },
    );
    final map = Map<String, dynamic>.from(json as Map);
    final chatJson = Map<String, dynamic>.from(map['chat'] as Map);
    final chat = _chat(chatJson);
    _trackChatState(chat.id, chatJson);
    return HostHandoffResult(
      chat: chat,
      workspaceCopied: map['workspaceCopied'] == true,
      workspace: map['workspace'] is String ? map['workspace'] as String : null,
      bytes: (map['bytes'] as num?)?.toInt() ?? 0,
    );
  }

  HostHandoffPreview _hostHandoffPreview(Map<String, dynamic> json) =>
      HostHandoffPreview(
        chatId: '${json['chatId'] ?? ''}',
        sourceHostId: '${json['sourceHostId'] ?? ''}',
        targetHostId: '${json['targetHostId'] ?? ''}',
        sourceWorkspace: json['sourceWorkspace'] is String
            ? json['sourceWorkspace'] as String
            : null,
        targetWorkspace: json['targetWorkspace'] is String
            ? json['targetWorkspace'] as String
            : null,
        sourceExists: json['sourceExists'] == true,
        targetExists: json['targetExists'] == true,
        targetEmpty: json['targetEmpty'] is bool
            ? json['targetEmpty'] as bool
            : null,
        workspaceTransfer: json['workspaceTransfer'] == true,
        maxBytes: (json['maxBytes'] as num?)?.toInt() ?? 0,
        issue:
            HostHandoffIssue.parse(json['issue']) ??
            (json['issue'] == null ? null : HostHandoffIssue.unknown),
      );

  Future<PushSettings> pushSettings() async {
    final json = await _get('/push');
    return PushSettings(
      enabled: json['enabled'] == true,
      relayUrl: '${json['relayUrl'] ?? ''}',
      hasToken: json['hasToken'] == true,
      revision: json['revision'] is num ? (json['revision'] as num).toInt() : 0,
    );
  }

  Future<void> savePush(
    PushSettings settings, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    await _send(
      'PUT',
      '/push',
      body: {
        'enabled': settings.enabled,
        'relayUrl': settings.relayUrl,
        'token': ?token,
        'clearToken': clearToken,
        'expectedRevision': ?expectedRevision,
      },
    );
  }

  Future<void> testPush() async {
    await _send('POST', '/push/test');
  }

  Future<void> setTrustAgentsMd(String projectId, bool trusted) async {
    final project = await _projectById(projectId);
    await saveProject(
      project.copyWith(trustAgentsMd: trusted),
      expectedRevision: project.revision,
    );
  }

  Future<void> setSkillTrusted(
    String projectId,
    String name, {
    required bool trusted,
  }) async {
    await _send(
      'PUT',
      '/projects/$projectId/skills/$name',
      body: {'trusted': trusted},
    );
  }

  Future<void> trustWorkspace(String projectId) async {
    await _send('POST', '/projects/$projectId/trust');
  }
}
