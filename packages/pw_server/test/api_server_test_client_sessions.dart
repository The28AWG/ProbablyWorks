part of 'api_server_test.dart';

// Часть api_server_test.dart: отдельного `main` нет, стенд общий.

/// Тесты группы «client sessions».
void _registerClientSessionTests() {
  group('client sessions', () {
    const clientHeaders = {
      'x-client-id': 'client-install-1',
      'x-client-app': 'ProbablyWorks',
      'x-client-package': 'probably_works',
      'x-client-version': '1.0.0',
      'x-client-build': '1',
      'x-client-platform': 'linux',
    };

    late ApiServer sessionServer;
    late String sessionBase;
    late DateTime sessionNow;
    late String sessionId;
    late String resumeSecret;
    late String instanceId;
    late String deviceId;
    late _FakeClientDeviceStore deviceStore;
    late _FakeDevicePushStore devicePushStore;
    late _FakeDevicePushApi devicePushApi;

    setUp(() async {
      sessionNow = DateTime.utc(2026, 11, 24, 12);
      deviceStore = _FakeClientDeviceStore();
      devicePushStore = _FakeDevicePushStore();
      devicePushApi = _FakeDevicePushApi(devicePushStore);
      sessionServer = ApiServer(
        _backend,
        _token,
        port: 0,
        clientSessions: ClientSessionRegistry(
          ttl: const Duration(seconds: 60),
          sweepInterval: const Duration(hours: 1),
          now: () => sessionNow,
        ),
        clientDevices: deviceStore,
        devicePush: devicePushStore,
        devicePushApi: devicePushApi,
        localBootstrapToken: _localBootstrapToken,
      );
      final port = await sessionServer.start();
      sessionBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      sessionId = json['sessionId'] as String;
      resumeSecret = json['resumeSecret'] as String;
      instanceId = json['instanceId'] as String;
      deviceId = json['deviceId'] as String;
    });

    tearDown(() => sessionServer.stop());

    test('health exposes the running instance id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/health',
      );

      expect(status, HttpStatus.ok);
      expect(jsonDecode(body), containsPair('instanceId', instanceId));
    });

    test(
      'a destructive request is rejected for a trusted safe-policy device',
      () async {
        const headers = {
          'x-client-id': 'policy-install',
          'x-client-app': 'ProbablyWorks',
          'x-client-package': 'probably_works',
          'x-client-version': '1.0.0',
          'x-client-build': '1',
          'x-client-platform': 'linux',
        };
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: headers,
          body: {
            'protocol': 1,
            'capabilities': {'approvalActions': true, 'diffView': true},
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final handshake = jsonDecode(handshakeBody) as Map;
        final policySession = handshake['sessionId'] as String;
        // В реестре и адресации используется clientId, а не deviceId сессии.
        final policyDevice = 'policy-install';

        // Сопряжение по коду даёт trusted + политику safe: устройство видит
        // карточки, но не должно подтверждать опасный шаг.
        await _pairSelf(
          client,
          sessionBase,
          token: _token,
          session: policySession,
          deviceHeaders: headers,
        );
        expect(deviceStore.devices[policyDevice]?.trusted, isTrue);
        expect(
          deviceStore.devices[policyDevice]?.approvalPolicy,
          DeviceApprovalPolicy.safe,
        );

        final (status, body) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/device-requests',
          token: _token,
          session: policySession,
          body: {'action': 'confirm', 'deviceId': policyDevice},
        );

        expect(status, HttpStatus.forbidden);
        expect(body, contains('device_destructive_forbidden'));
        expect(
          sessionServer.deviceRequests.pendingForDevice(policyDevice),
          isEmpty,
        );
      },
    );

    test('actions carry the device origin from the request session', () async {
      // Безопасная запись требует политики не ниже safe: самопарение даёт её.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      _backend.emit(
        const ApprovalRequest(
          id: 'a-origin',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'ls',
          reason: 'ask',
        ),
      );
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);

      final (decisionStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-origin/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(decisionStatus, HttpStatus.noContent);
      final decisionOrigin = _backend.decisionOrigins.single!;
      expect(decisionOrigin.actor, ActionActor.user);
      expect(decisionOrigin.deviceKey, 'client-install-1');
      expect(decisionOrigin.clientId, 'client-install-1');
      expect(decisionOrigin.sessionFingerprint, isNotEmpty);
      expect(decisionOrigin.deviceName, isNotEmpty);
      expect(decisionOrigin.at, isNotNull);

      // Закрытие карточки подписано тем же устройством, а событие получило id.
      _backend.emit(
        ApprovalResolved(
          chatId: 'c1',
          requestId: 'a-origin',
          action: ApprovalAction.allowOnce,
          origin: decisionOrigin,
        ),
      );
      final resolved = await _waitSseEvent(lines, 'approvalResolved');
      expect(resolved['action'], 'allowOnce');
      expect(resolved['eventId'], isA<String>());
      final resolvedOrigin = resolved['origin'] as Map;
      expect(resolvedOrigin['actor'], 'user');
      expect(resolvedOrigin['deviceKey'], 'client-install-1');
      expect(resolvedOrigin['deviceName'], decisionOrigin.deviceName);

      final (sendStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'queued from the same screen'},
      );
      expect(sendStatus, HttpStatus.accepted);
      final sendOrigin = _backend.sentOrigins.single!;
      expect(sendOrigin.deviceKey, 'client-install-1');

      _backend.emit(
        AgentQueueChanged('c1', [
          QueuedPrompt.user('queued', id: 'q-origin', origin: sendOrigin),
        ], revision: 1),
      );
      final queue = await _waitSseEvent(lines, 'queueChanged');
      final item = (queue['items'] as List).single as Map;
      expect((item['origin'] as Map)['deviceName'], sendOrigin.deviceName);

      final (stopStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/chats/c1/turn',
        token: _token,
        session: sessionId,
      );
      expect(stopStatus, HttpStatus.noContent);
      final stopOrigin = _backend.stopOrigins.single!;
      expect(stopOrigin.deviceKey, 'client-install-1');

      _backend.emit(
        AgentTurnFinished('c1', TurnEnd.stopped, origin: stopOrigin),
      );
      final finished = await _waitSseEvent(lines, 'turnFinished');
      expect((finished['origin'] as Map)['deviceName'], sendOrigin.deviceName);
      await lines.cancel();
    });

    test('handshake announces side chat support', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );

      expect(status, HttpStatus.ok);
      // _FakeBackend реализует SideChatsApi, поэтому маршруты веток доступны.
      expect((jsonDecode(body) as Map)['supportsSideChats'], isTrue);
    });

    test('requires a session after handshake', () async {
      final (without, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
      );
      expect(without, HttpStatus.badRequest);

      final (withSession, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(withSession, HttpStatus.ok);
    });

    test('two handshakes are two sessions with the same device id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;

      expect(json['sessionId'], isNot(sessionId));
      expect(json['deviceId'], deviceId);
      expect(json['clientId'], 'client-install-1');
      expect(json['instanceId'], instanceId);

      final (listStatus, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(listBody) as Map)['sessions'] as List;
      expect(sessions, hasLength(2));
      expect(
        sessions.map((entry) => (entry as Map)['deviceId']),
        everyElement(deviceId),
      );
      expect(
        sessions.map((entry) => (entry as Map)['clientId']),
        everyElement('client-install-1'),
      );
    });

    test('handshake keeps the manifests of different devices', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            approvalActions: true,
            maxPayload: 4096,
          ).toJson(),
        },
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['capabilities'], {
        'diffView': false,
        'terminal': false,
        'camera': false,
        'voice': false,
        'approvalActions': true,
        'readState': false,
        'handoff': false,
        'workspace': false,
        'follow': false,
        'maxPayload': 4096,
      });
      expect(
        deviceStore.devices['phone-install']?.capabilities?.maxPayload,
        4096,
      );
      expect(
        deviceStore.devices['phone-install']?.capabilities?.diffView,
        isFalse,
      );

      final (listStatus, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(listBody) as Map)['sessions'] as List;
      final phone = sessions.cast<Map>().firstWhere(
        (item) => item['clientId'] == 'phone-install',
      );
      expect((phone['capabilities'] as Map)['maxPayload'], 4096);
      expect((phone['capabilities'] as Map)['diffView'], isFalse);
    });

    test(
      'capabilities update refreshes snapshots and ignores stale revisions',
      () async {
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'live-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 2,
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final handshake = jsonDecode(handshakeBody) as Map;
        final liveSession = handshake['sessionId'] as String;
        expect(handshake['capabilitiesRevision'], 2);
        expect(handshake['supportsCapabilitiesUpdate'], isTrue);

        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: liveSession,
          body: {
            'capabilitiesRevision': 3,
            'capabilities': const DeviceCapabilities(diffView: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final updated = jsonDecode(updateBody) as Map;
        expect(updated['accepted'], isTrue);
        expect(updated['capabilitiesRevision'], 3);
        expect((updated['capabilities'] as Map)['diffView'], isTrue);

        // Запоздавшее обновление не возвращает старый манифест.
        final (staleStatus, staleBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: liveSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
          },
        );
        expect(staleStatus, HttpStatus.ok);
        final stale = jsonDecode(staleBody) as Map;
        expect(stale['accepted'], isFalse);
        expect(stale['capabilitiesRevision'], 3);
        expect((stale['capabilities'] as Map)['diffView'], isTrue);

        // Второе окно того же устройства объединяется по «или»: push не
        // теряет diff из-за сессии с более узким манифестом.
        final (secondStatus, secondBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'live-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(maxPayload: 2048).toJson(),
            'capabilitiesRevision': 3,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        final secondSession =
            (jsonDecode(secondBody) as Map)['sessionId'] as String;
        // Второе окно не откатывает устройство своей старой ревизией: реестр
        // уже принял третью, и запоздавшее обновление игнорируется.
        final (rollbackStatus, rollbackBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: secondSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(rollbackStatus, HttpStatus.ok);
        final rollback = jsonDecode(rollbackBody) as Map;
        expect(rollback['accepted'], isFalse);
        expect(rollback['capabilitiesRevision'], 3);
        expect((rollback['capabilities'] as Map)['maxPayload'], 2048);
        expect((rollback['capabilities'] as Map)['terminal'], isFalse);

        final (listStatus, listBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );
        expect(listStatus, HttpStatus.ok);
        final list = jsonDecode(listBody) as Map;
        final sessions = list['sessions'] as List;
        final live = sessions.cast<Map>().firstWhere(
          (item) => item['clientId'] == 'live-install',
        );
        expect(live['capabilitiesRevision'], 3);
        expect((live['capabilities'] as Map)['diffView'], isTrue);
        final device = (list['devices'] as List).cast<Map>().firstWhere(
          (item) => item['id'] == 'live-install',
        );
        expect(device['capabilitiesRevision'], 3);
        expect((device['capabilities'] as Map)['diffView'], isTrue);
        expect((device['capabilities'] as Map)['maxPayload'], 2048);
        expect(deviceStore.devices['live-install']?.capabilitiesRevision, 3);
      },
    );

    test(
      'a stale handshake keeps the window manifest and the device revision',
      () async {
        const newest = DeviceCapabilities(diffView: true, maxPayload: 4096);
        final (firstStatus, firstBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'stale-install'},
          body: {
            'protocol': 1,
            'capabilities': newest.toJson(),
            'capabilitiesRevision': 5,
          },
        );
        expect(firstStatus, HttpStatus.ok);

        // Второе окно перезапустилось: его локальный счётчик начался с нуля,
        // но манифест описывает поверхности именно этого окна.
        final (secondStatus, secondBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'stale-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 0,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        final second = jsonDecode(secondBody) as Map;
        final secondSession = second['sessionId'] as String;
        // Сессия получает свой манифест, а ревизия продолжает сохранённую.
        expect(second['capabilitiesRevision'], 5);
        expect((second['capabilities'] as Map)['approvalActions'], isTrue);
        // Реестр устройств не откатывается на старый набор.
        expect(deviceStore.devices['stale-install']?.capabilitiesRevision, 5);
        expect(
          deviceStore.devices['stale-install']?.capabilities?.diffView,
          isTrue,
        );
        expect(
          deviceStore.devices['stale-install']?.capabilities?.approvalActions,
          isFalse,
        );

        // Следующее изменение этого окна уже выше сохранённого и сохраняется.
        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: secondSession,
          body: {
            'capabilitiesRevision': 6,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final update = jsonDecode(updateBody) as Map;
        expect(update['accepted'], isTrue);
        expect(update['capabilitiesRevision'], 6);
        expect(deviceStore.devices['stale-install']?.capabilitiesRevision, 6);
        expect(
          deviceStore.devices['stale-install']?.capabilities?.terminal,
          isTrue,
        );
      },
    );

    test(
      'a window behind the device revision keeps its own manifest',
      () async {
        // Окно B подключается первым и остаётся на ревизии 1.
        final (firstStatus, firstBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'two-windows'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
            'capabilitiesRevision': 1,
          },
        );
        expect(firstStatus, HttpStatus.ok);
        final firstSession =
            (jsonDecode(firstBody) as Map)['sessionId'] as String;

        // Окно A поднимает ревизию устройства до 2 своим манифестом.
        final (secondStatus, _) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'two-windows'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(
              diffView: true,
              maxPayload: 4096,
            ).toJson(),
            'capabilitiesRevision': 2,
          },
        );
        expect(secondStatus, HttpStatus.ok);
        expect(deviceStore.devices['two-windows']?.capabilitiesRevision, 2);

        // B отправляет своё изменение с ревизией 2. Номер не выше сохранённого,
        // но он выше ревизии самой сессии, поэтому манифест окна принимается.
        final (updateStatus, updateBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: firstSession,
          body: {
            'capabilitiesRevision': 2,
            'capabilities': const DeviceCapabilities(terminal: true).toJson(),
          },
        );
        expect(updateStatus, HttpStatus.ok);
        final update = jsonDecode(updateBody) as Map;
        expect(update['accepted'], isTrue);
        expect(update['capabilitiesRevision'], 2);
        expect((update['capabilities'] as Map)['terminal'], isTrue);
        // Сохранённый манифест устройства остаётся от A: та же ревизия.
        expect(
          deviceStore.devices['two-windows']?.capabilities?.diffView,
          isTrue,
        );
        expect(
          deviceStore.devices['two-windows']?.capabilities?.terminal,
          isFalse,
        );

        // Следующее изменение B уже выше сохранённого и обновляет реестр.
        final (nextStatus, nextBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/capabilities',
          token: _token,
          session: firstSession,
          body: {
            'capabilitiesRevision': 3,
            'capabilities': const DeviceCapabilities(
              terminal: true,
              maxPayload: 2048,
            ).toJson(),
          },
        );
        expect(nextStatus, HttpStatus.ok);
        expect((jsonDecode(nextBody) as Map)['accepted'], isTrue);
        expect(deviceStore.devices['two-windows']?.capabilitiesRevision, 3);
        expect(
          deviceStore.devices['two-windows']?.capabilities?.terminal,
          isTrue,
        );
      },
    );

    test('capabilities update reaches the SSE presence snapshot', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'sse-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
          'capabilitiesRevision': 1,
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final liveSession =
          (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', liveSession);
      final response = await request.close();
      final lines = StreamIterator(
        response.transform(utf8.decoder).transform(const LineSplitter()),
      );
      expect(await lines.moveNext(), isTrue);

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/capabilities',
        token: _token,
        session: liveSession,
        body: {
          'capabilitiesRevision': 2,
          'capabilities': const DeviceCapabilities(diffView: true).toJson(),
        },
      );
      expect(status, HttpStatus.ok);

      final changed = await _waitSseEvent(lines, 'clientSessionsChanged');
      final sessions = (changed['sessions'] as List).cast<Map>();
      final live = sessions.firstWhere(
        (item) => item['clientId'] == 'sse-install',
      );
      expect(live['capabilitiesRevision'], 2);
      expect((live['capabilities'] as Map)['diffView'], isTrue);
      final devices = (changed['devices'] as List).cast<Map>();
      final device = devices.firstWhere((item) => item['id'] == 'sse-install');
      expect(device['capabilitiesRevision'], 2);
      expect((device['capabilities'] as Map)['diffView'], isTrue);
      await lines.cancel();
    });

    test('a manifest without approval actions cannot approve', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'kiosk-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities().toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a1/decision',
        token: _token,
        session: limited,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.forbidden);
      final error = (jsonDecode(body) as Map)['error'] as Map;
      expect(error['code'], 'capability_not_supported');
      expect(_backend.decisions, isEmpty);
    });

    test('destructive approval needs an explicit approval policy', () async {
      const destructive = ApprovalRequest(
        id: 'a-destructive',
        chatId: 'c1',
        toolName: 'run_command',
        summary: 'rm -rf build',
        reason: 'ask',
        risk: ApprovalRisk.destructive,
      );
      _backend.emit(destructive);

      final (deniedStatus, deniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(deniedStatus, HttpStatus.forbidden);
      final error = (jsonDecode(deniedBody) as Map)['error'] as Map;
      expect(error['code'], 'approval_policy_forbidden');
      expect(_backend.decisions, isEmpty);

      // Самопарение даёт только безопасный минимум: ключ устройства не
      // является правом на опасные действия.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
      final (stillDenied, stillDeniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(stillDenied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(stillDeniedBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );

      // Явный локальный bootstrap этого устройства открывает destructive.
      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );
      expect(grantStatus, HttpStatus.ok);
      final (approvedStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );
      expect(approvedStatus, HttpStatus.noContent);
      expect(_backend.decisions, [ApprovalAction.allowOnce]);
    });

    test('approval policy is visible in the device snapshot', () async {
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final snapshot = jsonDecode(body) as Map;
      expect(snapshot['supportsApprovalPolicy'], isTrue);
      final device = (snapshot['devices'] as List).single as Map;
      expect(device['approvalPolicy'], 'safe');
      expect(device['approvalPolicyRevision'], 1);

      // Устаревшая ревизия не перезаписывает политику и возвращает текущую.
      final (conflictStatus, conflictBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.none,
        expectedRevision: 0,
      );
      expect(conflictStatus, HttpStatus.conflict);
      expect(
        ((jsonDecode(conflictBody) as Map)['error'] as Map)['code'],
        'approval_policy_revision_conflict',
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
    });

    test('a destructive device can grant and revoke another device', () async {
      // Первое устройство получает полное право локальным bootstrap.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
        'x-client-app': 'ProbablyWorks',
      };
      final (_, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1},
      );
      final phoneSession =
          (jsonDecode(phoneBody) as Map)['sessionId'] as String;
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: phoneSession,
        deviceHeaders: phoneHeaders,
      );
      expect(
        deviceStore.devices['phone-install']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );

      // Безопасное устройство не может само выдать destructive даже себе.
      final (selfGrantStatus, selfGrantBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: phoneSession,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      expect(selfGrantStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(selfGrantBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );

      // Полное устройство выдаёт право телефону явным действием.
      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      expect(grantStatus, HttpStatus.ok);

      _backend.emit(
        const ApprovalRequest(
          id: 'a-phone-destructive',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
      final (approved, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-phone-destructive/decision',
        token: _token,
        session: phoneSession,
        body: {'action': 'allowOnce'},
      );
      expect(approved, HttpStatus.noContent);

      // Понижение политики возвращает запрет без отзыва ключа.
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'phone-install',
        policy: DeviceApprovalPolicy.safe,
        expectedRevision:
            deviceStore.devices['phone-install']!.approvalPolicyRevision,
      );
      _backend.emit(
        const ApprovalRequest(
          id: 'a-phone-after-downgrade',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );
      final (denied, deniedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-phone-after-downgrade/decision',
        token: _token,
        session: phoneSession,
        body: {'action': 'allowOnce'},
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );
    });

    test('revoking trust clears the approval policy', () async {
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );
      final (revokeStatus, revokeBody) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/trust',
        token: _token,
        session: sessionId,
      );
      expect(revokeStatus, HttpStatus.ok);
      final revoked = jsonDecode(revokeBody) as Map;
      expect(revoked['approvalPolicy'], 'none');
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.none,
      );

      // Повторное сопряжение начинает с безопасного минимума, а не с
      // прежнего полного права.
      expect(revoked['approvalPolicyRevision'], greaterThan(1));
      final (_, freshBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      final freshSession =
          (jsonDecode(freshBody) as Map)['sessionId'] as String;
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: freshSession,
        deviceHeaders: clientHeaders,
      );
      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );
    });

    test('bootstrap needs the local token, not just loopback', () async {
      // Тест ходит по loopback, но туннель и reverse proxy дают тот же адрес.
      // Поэтому без токена из `daemon.json` повышение запрещено.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final revision =
          deviceStore.devices['client-install-1']!.approvalPolicyRevision;

      final (noTokenStatus, noTokenBody) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
        localToken: null,
      );
      expect(noTokenStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(noTokenBody) as Map)['error'] as Map)['code'],
        'bootstrap_local_required',
      );

      final (wrongTokenStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
        localToken: 'not-the-local-token',
      );
      expect(wrongTokenStatus, HttpStatus.forbidden);

      expect(
        deviceStore.devices['client-install-1']?.approvalPolicy,
        DeviceApprovalPolicy.safe,
      );

      final (grantStatus, _) = await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision: revision,
        bootstrap: true,
      );
      expect(grantStatus, HttpStatus.ok);
    });

    test('denying a destructive approval does not need a policy', () async {
      _backend.emit(
        const ApprovalRequest(
          id: 'a-destructive-deny',
          chatId: 'c1',
          toolName: 'delete_file',
          summary: 'build/',
          reason: 'ask',
          risk: ApprovalRisk.destructive,
        ),
      );

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-destructive-deny/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'deny'},
      );

      expect(status, HttpStatus.noContent);
      expect(_backend.decisions, [ApprovalAction.deny]);
    });

    test('a safe approval works on a device with the safe policy', () async {
      // Самопарение даёт `safe`: обычная запись подтверждается, хотя
      // destructive на этом устройстве ещё запрещён.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      _backend.emit(
        const ApprovalRequest(
          id: 'a-write',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          risk: ApprovalRisk.write,
        ),
      );

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-write/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.noContent);
      expect(_backend.decisions, [ApprovalAction.allowOnce]);
    });

    test('a device with the none policy cannot approve even a write', () async {
      _backend.emit(
        const ApprovalRequest(
          id: 'a-write-none',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          risk: ApprovalRisk.write,
        ),
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-write-none/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'allowOnce'},
      );

      expect(status, HttpStatus.forbidden);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'approval_policy_forbidden',
      );
      expect(_backend.decisions, isEmpty);
    });

    test('snapshots explain that a destructive card needs trust', () async {
      _backend.attentionValue = AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Test chat',
            reasons: const {ChatAttentionReason.approval},
            approvals: const [
              ApprovalRequest(
                id: 'a-destructive-snapshot',
                chatId: 'c1',
                toolName: 'delete_file',
                summary: 'build/',
                reason: 'ask',
                risk: ApprovalRisk.destructive,
              ),
            ],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 0,
            lastReadSeq: 0,
            lastMessageSeq: 0,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 24, 12),
          ),
        ],
      );

      Future<Map> approval() async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/attention',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.ok);
        return ((((jsonDecode(body) as Map)['items'] as List).single
                        as Map)['approvals']
                    as List)
                .single
            as Map;
      }

      expect((await approval())['requiresTrustedDevice'], isTrue);
      expect((await approval())['requiresApprovalPolicy'], isTrue);
      expect((await approval())['risk'], 'destructive');
      expect((await approval())['approvalPolicy'], 'none');

      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );

      // Ключ устройства открыл только безопасные действия.
      final afterPairing = await approval();
      expect(afterPairing['requiresTrustedDevice'], isTrue);
      expect(afterPairing['requiresApprovalPolicy'], isTrue);
      expect(afterPairing['approvalPolicy'], 'safe');

      await _setApprovalPolicy(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceId: 'client-install-1',
        policy: DeviceApprovalPolicy.destructive,
        expectedRevision:
            deviceStore.devices['client-install-1']!.approvalPolicyRevision,
        bootstrap: true,
      );

      expect((await approval())['requiresTrustedDevice'], isFalse);
      expect((await approval())['requiresApprovalPolicy'], isFalse);
      expect((await approval())['approvalPolicy'], 'destructive');
    });

    test('the attention event carries the same approval policy', () async {
      // `chatStatusChanged` — основной живой путь «Входящих». Политика должна
      // приходить и там, иначе сопряжённое устройство с `safe` увидит approve
      // на опасной карточке и получит 403.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);

      _backend.emitAttention(
        AttentionSnapshot(
          revision: 2,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-sse-policy',
                  chatId: 'c1',
                  toolName: 'run_command',
                  summary: 'rm -rf build',
                  reason: 'ask',
                  risk: ApprovalRisk.destructive,
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        ),
      );

      String? event;
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current;
          continue;
        }
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (event != 'event: chatStatusChanged') continue;
        final items = data['items'] as List;
        approval =
            ((items.single as Map)['approvals'] as List).single
                as Map<String, dynamic>;
        break;
      }
      await lines.cancel();

      expect(approval, isNotNull);
      expect(approval!['approvalPolicy'], 'safe');
      expect(approval['requiresApprovalPolicy'], isTrue);
      expect(approval['requiresTrustedDevice'], isTrue);
    });

    test('a manifest without diff view keeps diff out of SSE', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-sse-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events?chatId=c1'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', limited);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      _backend.emit(
        const ApprovalRequest(
          id: 'a-diff',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'ask',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      );
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (data['id'] == 'a-diff') {
          approval = data;
          break;
        }
      }
      await lines.cancel();
      expect(approval, isNotNull);
      expect(approval!.containsKey('diff'), isFalse);
      expect(approval['summary'], 'file.txt');
    });

    test(
      'a manifest without diff view strips diff from REST snapshots',
      () async {
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: {...clientHeaders, 'x-client-id': 'phone-rest-install'},
          body: {
            'protocol': 1,
            'capabilities': const DeviceCapabilities(approvalActions: true)
                .toJson(),
          },
        );
        expect(handshakeStatus, HttpStatus.ok);
        final limited =
            (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

        final attention = AttentionSnapshot(
          revision: 1,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-diff',
                  chatId: 'c1',
                  toolName: 'write_file',
                  summary: 'inbox.txt',
                  reason: 'ask',
                  diff: '@@ -1 +1 @@\n-old\n+new',
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        );
        _backend.attentionValue = attention;

        // Старый клиент без манифеста по-прежнему получает diff целиком.
        final (legacyChatStatus, legacyChatBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats/c1',
          token: _token,
          session: sessionId,
        );
        expect(legacyChatStatus, HttpStatus.ok);
        final legacyChatApproval =
            (((jsonDecode(legacyChatBody) as Map)['approvals'] as List).single
                as Map);
        expect(legacyChatApproval.containsKey('diff'), isTrue);

        // Явный манифест без diffView убирает diff и из снимка чата, и из
        // входящих: оба маршрута сериализуют те же карточки, что и SSE.
        final (chatStatus, chatBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats/c1',
          token: _token,
          session: limited,
        );
        expect(chatStatus, HttpStatus.ok);
        final chatApproval =
            (((jsonDecode(chatBody) as Map)['approvals'] as List).single
                as Map);
        expect(chatApproval.containsKey('diff'), isFalse);

        final (attentionStatus, attentionBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/attention',
          token: _token,
          session: limited,
        );
        expect(attentionStatus, HttpStatus.ok);
        final attentionApproval =
            ((((jsonDecode(attentionBody) as Map)['items'] as List).single
                            as Map)['approvals']
                        as List)
                    .single
                as Map;
        expect(attentionApproval.containsKey('diff'), isFalse);
        expect(attentionApproval['summary'], 'inbox.txt');
      },
    );

    test('a manifest without diff view strips diff from inbox SSE', () async {
      final (handshakeStatus, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-inbox-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(handshakeStatus, HttpStatus.ok);
      final limited = (jsonDecode(handshakeBody) as Map)['sessionId'] as String;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', limited);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);

      _backend.emitAttention(
        AttentionSnapshot(
          revision: 2,
          items: [
            ChatAttention(
              chatId: 'c1',
              hostId: 'local',
              title: 'Test chat',
              reasons: const {ChatAttentionReason.approval},
              approvals: const [
                ApprovalRequest(
                  id: 'a-inbox-sse-diff',
                  chatId: 'c1',
                  toolName: 'write_file',
                  summary: 'sse.txt',
                  reason: 'ask',
                  diff: '@@ -1 +1 @@\n-old\n+new',
                ),
              ],
              questions: const [],
              editFileChanges: const [],
              unreadCount: 0,
              lastReadSeq: 0,
              lastMessageSeq: 0,
              running: false,
              updatedAt: DateTime.utc(2026, 11, 24, 12),
            ),
          ],
        ),
      );

      String? event;
      Map<String, dynamic>? approval;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current;
          continue;
        }
        if (!lines.current.startsWith('data:')) continue;
        final data = jsonDecode(
          lines.current.replaceFirst('data:', '').trim(),
        ) as Map<String, dynamic>;
        if (event != 'event: chatStatusChanged') continue;
        final items = data['items'] as List;
        approval =
            ((items.single as Map)['approvals'] as List).single
                as Map<String, dynamic>;
        break;
      }
      await lines.cancel();
      expect(approval, isNotNull);
      expect(approval!.containsKey('diff'), isFalse);
      expect(approval['summary'], 'sse.txt');
    });

    test(
      'an attention snapshot marks the own draft for this session',
      () async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
          ..set('x-client-session', sessionId);
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        expect(await lines.moveNext(), isTrue);

        _backend.emitAttention(
          AttentionSnapshot(
            revision: 5,
            items: [
              ChatAttention(
                chatId: 'c1',
                hostId: 'local',
                title: 'Test chat',
                reasons: const {ChatAttentionReason.question},
                approvals: const [],
                questions: [
                  UserQuestion(
                    id: 'q-own',
                    chatId: 'c1',
                    text: 'continue?',
                    answerDraft: InteractionDraft(
                      text: 'started here',
                      revision: 1,
                      authorDeviceName: 'Desktop',
                      authorSessionId: sessionId,
                    ),
                  ),
                ],
                editFileChanges: const [],
                unreadCount: 0,
                lastReadSeq: 0,
                lastMessageSeq: 0,
                running: false,
                updatedAt: DateTime.utc(2026, 11, 24, 12),
              ),
            ],
          ),
        );

        String? event;
        Map<String, dynamic>? draft;
        while (await lines.moveNext()) {
          if (lines.current.startsWith('event:')) {
            event = lines.current;
            continue;
          }
          if (!lines.current.startsWith('data:')) continue;
          final data =
              jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map;
          if (event != 'event: chatStatusChanged') continue;
          final question =
              (((data['items'] as List).single as Map)['questions'] as List)
                      .single
                  as Map;
          draft = Map<String, dynamic>.from(question['answerDraft'] as Map);
          break;
        }
        await lines.cancel();
        expect(draft, isNotNull);
        expect(draft!['own'], isTrue);
        // Внутренний ключ представления наружу не отдаётся.
        expect(draft, isNot(contains('authorSessionId')));
      },
    );

    test('device snapshot uses the freshest session manifest', () async {
      final (firstStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'dual-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(approvalActions: true)
              .toJson(),
        },
      );
      expect(firstStatus, HttpStatus.ok);

      sessionNow = sessionNow.add(const Duration(seconds: 30));
      final (secondStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'dual-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            approvalActions: true,
            diffView: true,
          ).toJson(),
        },
      );
      expect(secondStatus, HttpStatus.ok);

      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final device = ((jsonDecode(body) as Map)['devices'] as List)
          .cast<Map>()
          .firstWhere((item) => item['id'] == 'dual-install');
      expect((device['capabilities'] as Map)['diffView'], isTrue);
    });

    test('previous session id is reused only with its secret', () async {
      final (withoutSecretStatus, withoutSecretBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'previousSessionId': sessionId},
      );
      expect(withoutSecretStatus, HttpStatus.ok);
      expect(
        (jsonDecode(withoutSecretBody) as Map)['sessionId'],
        isNot(sessionId),
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );

      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], sessionId);
    });

    test('another client id cannot resume a session', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'client-install-2'},
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );

      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], isNot(sessionId));
      expect((jsonDecode(body) as Map)['clientId'], 'client-install-2');
    });

    test(
      'the session list exposes fingerprints, not raw ids or secrets',
      () async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );

        expect(status, HttpStatus.ok);
        final json = jsonDecode(body) as Map;
        final sessions = json['sessions'] as List;
        final entry = sessions.cast<Map>().firstWhere(
          (item) => item['current'] == true,
        );
        expect(entry['id'], isNot(sessionId));
        expect(entry['id'], ApiAccessLog.fingerprint(sessionId));
        expect(entry, isNot(contains('resumeSecret')));
        expect(json['currentSessionId'], ApiAccessLog.fingerprint(sessionId));
      },
    );

    test('heartbeat keeps the session and reports presence', () async {
      sessionNow = sessionNow.add(const Duration(seconds: 30));
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1'},
      );
      expect(status, HttpStatus.ok);

      final (listStatus, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      expect(listStatus, HttpStatus.ok);
      final sessions = (jsonDecode(body) as Map)['sessions'] as List;
      final current = sessions.cast<Map>().firstWhere(
        (entry) => entry['current'] == true,
      );
      expect(current['focused'], isTrue);
      expect(current['activeChatId'], 'c1');
      expect(current['current'], isTrue);
      expect(current['online'], isTrue);
    });

    test('heartbeat exposes the open chats and active section', () async {
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'openChatIds': ['c1', 'c2', 'c3'],
          'activeArea': 'projects',
          'activeProjectId': 'p1',
          'presenceRevision': 1,
        },
      );
      expect(status, HttpStatus.ok);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['openChatIds'], ['c1', 'c2', 'c3']);
      expect(current['activeArea'], 'projects');
      expect(current['activeProjectId'], 'p1');
    });

    test('heartbeat reports activity and the end of the chat', () async {
      sessionNow = sessionNow.add(const Duration(seconds: 5));
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'visibility': 'foreground',
          'idleMs': 0,
          'activeChatAtEnd': false,
        },
      );
      expect(status, HttpStatus.ok);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['visibility'], 'foreground');
      expect(current['lastInteractionAt'], isNotNull);
      expect(current['activeChatAtEnd'], isFalse);
      // Единственная сессия активна и получает уведомления, но чат
      // прокручен вверх: push по нему всё равно нужен.
      expect(current['active'], isTrue);
      expect(current['attention'], isTrue);
    });

    test('an out-of-order presence request does not roll back', () async {
      final (ackStatus, ackBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c2', 'presenceRevision': 2},
      );
      expect(ackStatus, HttpStatus.ok);
      expect((jsonDecode(ackBody) as Map)['presenceRevision'], 2);

      // Периодический heartbeat со старым снимком приходит позже свежего
      // запроса: сервер обязан сохранить более новое присутствие и вернуть
      // принятую ревизию, чтобы отставший клиент догнал её.
      final (staleStatus, staleBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': false, 'activeChatId': null, 'presenceRevision': 1},
      );
      expect(staleStatus, HttpStatus.ok);
      expect((jsonDecode(staleBody) as Map)['presenceRevision'], 2);

      final (_, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(body) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      expect(current['focused'], isTrue);
      expect(current['activeChatId'], 'c2');
      expect(current['presenceRevision'], 2);
    });

    test('handshake advertises SSE replay support', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['supportsSseReplay'], isTrue);
    });

    test('replays missed events from Last-Event-ID over SSE', () async {
      Future<(HttpClientResponse, StreamIterator<String>)> openEvents({
        String? lastEventId,
      }) async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
        request.headers.set('x-client-session', sessionId);
        if (lastEventId != null) {
          request.headers.set('Last-Event-ID', lastEventId);
        }
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        return (response, lines);
      }

      final (firstResponse, firstLines) = await openEvents();
      expect(await firstLines.moveNext(), isTrue);
      expect(firstLines.current, ': connected');
      _backend.emit(const AgentTurnStarted('c1'));
      final started = await _waitSseEvent(firstLines, 'turnStarted');
      final startedSeq = started['seq'] as int;
      final startedId = started['eventId'] as String;
      expect(startedId, '$instanceId:$startedSeq');

      // Обрыв: события ниже записываются в журнал без подключённого окна.
      await firstLines.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      _backend
        ..emit(const AgentTurnFinished('c1', TurnEnd.completed))
        ..emit(
          AgentMessageAdded(
            'c1',
            ChatMessage(
              id: 'm-replay',
              chatId: 'c1',
              seq: 2,
              role: MessageRole.assistant,
              createdAt: DateTime.utc(2026, 11, 24, 12, 1),
              text: 'while you were away',
            ),
          ),
        );

      final (secondResponse, secondLines) = await openEvents(
        lastEventId: startedId,
      );
      expect(secondResponse.headers.value('x-sse-replay'), 'replayed');
      expect(await secondLines.moveNext(), isTrue);
      expect(secondLines.current, ': connected');

      final finished = await _waitSseEvent(secondLines, 'turnFinished');
      final message = await _waitSseEvent(secondLines, 'messageAdded');
      expect(finished['seq'], greaterThan(startedSeq));
      expect(finished['eventId'], '$instanceId:${finished['seq']}');
      expect(message['seq'], greaterThan(finished['seq'] as int));
      expect((message['message'] as Map)['text'], 'while you were away');
      await secondLines.cancel();
      // firstResponse закрыт вместе с итератором; сервер уже отпустил поток.
      expect(firstResponse.statusCode, HttpStatus.ok);
    });

    test('journals events without an open SSE connection', () async {
      // Событие происходит, пока ни одно окно не подключено. Журнал сервера
      // всё равно обязан его запомнить, иначе короткий обрыв нечего догонять.
      _backend.emit(const AgentTurnStarted('c1'));

      final request = await client.getUrl(
        Uri.parse(
          '$sessionBase/api/v1/events?afterSeq=0&instanceId=$instanceId',
        ),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      final response = await request.close();
      expect(response.headers.value('x-sse-replay'), 'replayed');
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');
      final started = await _waitSseEvent(lines, 'turnStarted');
      expect(started['chatId'], 'c1');
      await lines.cancel();
    });

    test('sends reset for a Last-Event-ID from another instance', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
      request.headers.set('x-client-session', sessionId);
      request.headers.set('Last-Event-ID', 'another-instance:5');
      final response = await request.close();
      expect(response.headers.value('x-sse-replay'), 'reset');
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');
      final reset = await _waitSseEvent(lines, 'reset');
      expect(reset['reason'], 'instance_changed');
      await lines.cancel();
    });

    test('a non-finite presence revision is treated as missing', () async {
      // jsonEncode не воспроизводит бесконечность, а разбор тела получает её
      // из 1e400: без проверки toInt() бросает и запрос отвечает 500.
      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        rawBody: '{"focused": true, "presenceRevision": 1e400}',
      );
      expect(status, HttpStatus.ok);

      final (_, list) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final current = ((jsonDecode(list) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((entry) => entry['current'] == true);
      // Ревизия как у старого клиента: присутствие применяется, номер не растёт.
      expect(current['focused'], isTrue);
      expect(current['presenceRevision'], 0);
    });

    test('handshake returns the presence revision for reload', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1', 'presenceRevision': 9},
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {
          'protocol': 1,
          'previousSessionId': sessionId,
          'previousSessionSecret': resumeSecret,
        },
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      expect(json['sessionId'], sessionId);
      expect(json['presenceRevision'], 9);
    });

    test(
      'expired session gets 410 and a new handshake gets a new id',
      () async {
        sessionNow = sessionNow.add(const Duration(seconds: 61));

        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/chats',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.gone);
        expect((jsonDecode(body) as Map)['error']['code'], 'session_expired');

        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: clientHeaders,
          body: {'protocol': 1, 'previousSessionId': sessionId},
        );
        expect(handshakeStatus, HttpStatus.ok);
        final json = jsonDecode(handshakeBody) as Map;
        expect(json['sessionId'], isNot(sessionId));
        expect(json['instanceId'], instanceId);
      },
    );

    test(
      'subscriptions keep heavy events of other chats off the wire',
      () async {
        final request = await client.getUrl(
          Uri.parse('$sessionBase/api/v1/events'),
        );
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
          ..set('x-client-session', sessionId);
        final response = await request.close();
        final lines = StreamIterator(
          response
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 3)),
        );
        expect(await lines.moveNext(), isTrue);
        expect(lines.current, ': connected');

        final (status, _) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/subscriptions',
          token: _token,
          session: sessionId,
          body: {
            'chatIds': ['c1'],
          },
        );
        expect(status, HttpStatus.noContent);

        _backend
          ..emit(const AgentTextDelta('c2', 'hidden'))
          ..emit(
            AgentQueueChanged('c2', [
              const QueuedPrompt.user('hidden'),
            ], revision: 1),
          )
          ..emit(const AgentTextDelta('c1', 'shown'))
          // Лёгкий маркер: всё, что было до него, уже пришло в поток.
          ..emit(const AgentTurnFinished('c2', TurnEnd.completed));

        final seen = <(String, Map<String, dynamic>)>[];
        String? event;
        while (await lines.moveNext()) {
          if (lines.current.startsWith('event:')) {
            event = lines.current.replaceFirst('event:', '').trim();
          } else if (lines.current.startsWith('data:') && event != null) {
            final data = Map<String, dynamic>.from(
              jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
            );
            seen.add((event, data));
            if (event == 'turnFinished' && data['chatId'] == 'c2') break;
          }
        }
        await lines.cancel();

        expect(
          [
            for (final (name, data) in seen)
              if (name == 'textDelta') data['chatId'],
          ],
          ['c1'],
        );
        expect(seen.where((entry) => entry.$1 == 'queueChanged'), isEmpty);
      },
    );

    test('a message in an unopened chat becomes a light list change', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/subscriptions',
        token: _token,
        session: sessionId,
        body: {'chatIds': <String>[]},
      );
      expect(status, HttpStatus.noContent);

      _backend.emit(
        AgentMessageAdded(
          'c2',
          ChatMessage(
            id: 'm2',
            chatId: 'c2',
            seq: 1,
            role: MessageRole.assistant,
            createdAt: DateTime.utc(2026, 11, 24, 12),
            text: 'not for this window',
          ),
        ),
      );

      String? event;
      Map<String, dynamic>? data;
      var sawMessage = false;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'messageAdded') sawMessage = true;
          if (event == 'stateAreaChanged') break;
        }
      }
      await lines.cancel();

      expect(event, 'stateAreaChanged');
      expect(data!['area'], 'chats');
      expect(sawMessage, isFalse);
    });

    test('clientSessionsChanged carries the presence snapshot', () async {
      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (status, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {'focused': true, 'activeChatId': 'c1', 'presenceRevision': 1},
      );
      expect(status, HttpStatus.ok);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'clientSessionsChanged') break;
        }
      }
      await lines.cancel();

      expect(event, 'clientSessionsChanged');
      expect(data, isNotNull);
      expect(data!['presenceRevision'], isA<int>());
      final sessions = (data['sessions'] as List).cast<Map>();
      expect(sessions, hasLength(1));
      expect(sessions.single['current'], isTrue);
      expect(sessions.single['focused'], isTrue);
      expect(sessions.single['activeChatId'], 'c1');
    });

    test('handoff moves control and blocks the source', () async {
      // Целевой экран должен уметь показать баннер подтверждения. Старый
      // клиент без `handoff` в манифесте сервер не выберет: иначе запрос
      // ушёл бы в никуда.
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            approvalActions: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetJson = jsonDecode(targetBody) as Map;
      final targetSession = targetJson['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);
      // Карточки подтверждения меняют общий чат: целевому экрану нужна хотя
      // бы политика `safe`, иначе сервер отклонит решение по праву, а не по
      // владению. Сопряжение здесь проверяет именно передачу, не политику.
      await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: targetSession,
        deviceHeaders: {
          ...clientHeaders,
          'x-client-id': 'phone-install',
          'x-client-platform': 'android',
        },
      );

      // SSE на целевом экране: запрос адресный, остальные окна его не видят.
      final sse = await client.getUrl(Uri.parse('$sessionBase/api/v1/events'));
      sse.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', targetSession);
      final sseResponse = await sse.close();
      final lines = StreamIterator(
        sseResponse
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final requestJson = jsonDecode(requestBody) as Map;
      final handoffId = requestJson['handoffId'] as String;
      expect(requestJson['chatId'], 'c1');
      expect(requestJson['mode'], 'move');
      expect(requestJson['fromDeviceName'], isNotEmpty);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'handoffRequested') break;
        }
      }
      expect(event, 'handoffRequested');
      expect(data?['handoffId'], handoffId);
      expect(data?['chatId'], 'c1');
      expect(data?['toSessionId'], targetFingerprint);

      final (acceptStatus, acceptBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptStatus, HttpStatus.ok);
      final accepted = jsonDecode(acceptBody) as Map;
      expect(accepted['generation'], 1);
      expect(accepted['toSessionId'], targetFingerprint);

      // Подтверждение приходит и целевому экрану: по `byCurrentSession` он
      // отличает своё действие от чужого и не делает чат только для чтения.
      event = null;
      data = null;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'handoffAccepted') break;
        }
      }
      await lines.cancel();
      expect(event, 'handoffAccepted');
      expect(data?['mode'], 'move');
      expect(data?['generation'], 1);
      expect(data?['byCurrentSession'], isTrue);
      // Целевой экран — участник передачи: снять её он может.
      expect(data?['canRelease'], isTrue);

      // Источник больше не владелец: изменения отклоняются, чтение работает.
      final (blockedStatus, blockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the old screen'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      expect(
        (jsonDecode(blockedBody) as Map)['error']['code'],
        'chat_handed_off',
      );

      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the new screen'},
      );
      expect(allowedStatus, HttpStatus.accepted);

      final (sourceSnapshot, sourceBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: sessionId,
      );
      expect(sourceSnapshot, HttpStatus.ok);
      final sourceActive = ((jsonDecode(sourceBody) as Map)['active'] as List)
          .cast<Map>();
      expect(sourceActive.single['chatId'], 'c1');
      expect(sourceActive.single['ownedByCurrent'], isFalse);
      // Источник создал запрос, поэтому может вернуть управление себе.
      expect(sourceActive.single['canRelease'], isTrue);

      final (targetSnapshot, targetSnapshotBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: targetSession,
      );
      expect(targetSnapshot, HttpStatus.ok);
      final targetActive =
          ((jsonDecode(targetSnapshotBody) as Map)['active'] as List)
              .cast<Map>();
      expect(targetActive.single['ownedByCurrent'], isTrue);

      // Решения по карточкам тоже меняют общий чат: источник получает тот же
      // отказ, что и на сообщение, а владелец решает.
      _backend
        ..emit(
          const ApprovalRequest(
            id: 'a-handoff',
            chatId: 'c1',
            toolName: 'run_command',
            summary: 'ls',
            reason: 'ask',
          ),
        )
        ..emit(
          const UserQuestion(id: 'q-handoff', chatId: 'c1', text: 'continue?'),
        )
        ..emit(
          const EditFileChangesRequest(
            id: 'e-handoff',
            chatId: 'c1',
            files: [],
            shellMayHaveChangedFiles: false,
          ),
        );

      for (final (path, body) in [
        ('/api/v1/approvals/a-handoff/decision', {'action': 'allowOnce'}),
        ('/api/v1/questions/q-handoff/answer', {'answer': 'yes'}),
        ('/api/v1/edit-file-changes/e-handoff/decision', {'choice': 'cancel'}),
      ]) {
        final (blocked, blockedBody) = await _request(
          client,
          sessionBase,
          'PUT',
          path,
          token: _token,
          session: sessionId,
          body: body,
        );
        expect(blocked, HttpStatus.conflict, reason: path);
        expect(
          (jsonDecode(blockedBody) as Map)['error']['code'],
          'chat_handed_off',
          reason: path,
        );

        final (allowed, _) = await _request(
          client,
          sessionBase,
          'PUT',
          path,
          token: _token,
          session: targetSession,
          body: body,
        );
        expect(allowed, HttpStatus.noContent, reason: path);
      }

      // Отказ — остановка, а не изменение чата: опасное действие можно
      // остановить с любого экрана, даже когда чат у другого представления.
      final (denied, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/approvals/a-handoff/decision',
        token: _token,
        session: sessionId,
        body: {'action': 'deny'},
      );
      expect(denied, HttpStatus.noContent);
      expect(_backend.decisions.last, ApprovalAction.deny);
    });

    test('mirror handoff follows read-only and can be stopped', () async {
      // Источник публикует позицию ленты: следящий экран получит её в снимке.
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'lastVisibleSeq': 7,
          'presenceRevision': 1,
        },
      );

      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'follow-tablet',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            follow: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'mirror',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'];

      final (acceptedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptedStatus, HttpStatus.ok);

      final (_, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: targetSession,
      );
      final sessions = ((jsonDecode(listBody) as Map)['sessions'] as List)
          .cast<Map>();
      final target = sessions.firstWhere((item) => item['current'] == true);
      final source = sessions.firstWhere(
        (item) => item['id'] == ApiAccessLog.fingerprint(sessionId),
      );
      expect(target['followSession'], ApiAccessLog.fingerprint(sessionId));
      expect(source['lastVisibleSeq'], 7);
      // Наблюдатель сразу получает позицию и чат источника: цепочка экранов не
      // ждёт отдельного heartbeat, а следующий наблюдатель видит то же место.
      expect(target['lastVisibleSeq'], 7);
      expect(target['activeChatId'], 'c1');

      // Наблюдатель не пишет: сервер отклоняет изменение, даже когда чат
      // никому не передан.
      final (blockedStatus, blockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the follower'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      expect(
        (jsonDecode(blockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Создание чата — тоже запись, хотя у нового чата ещё нет id для
      // проверки владельца. Наблюдатель не должен заводить второй чат.
      final (createBlocked, createBlockedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats',
        token: _token,
        session: targetSession,
        body: {'hostId': 'local'},
      );
      expect(createBlocked, HttpStatus.conflict);
      expect(
        (jsonDecode(createBlockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Курсор прочтения общий на чат: наблюдатель не должен гасить
      // непрочитанное у источника.
      final (readBlocked, readBlockedBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/chats/c1/read',
        token: _token,
        session: targetSession,
        body: {'seq': 7},
      );
      expect(readBlocked, HttpStatus.conflict);
      expect(
        (jsonDecode(readBlockedBody) as Map)['error']['code'],
        'follow_mode_read_only',
      );

      // Источник по-прежнему владеет чатом и может писать.
      final (sourceStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the source'},
      );
      expect(sourceStatus, HttpStatus.accepted);

      final (stopStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/follow',
        token: _token,
        session: targetSession,
      );
      expect(stopStatus, HttpStatus.noContent);

      final (_, stoppedBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: targetSession,
      );
      final stopped = ((jsonDecode(stoppedBody) as Map)['sessions'] as List)
          .cast<Map>()
          .firstWhere((item) => item['current'] == true);
      expect(stopped['followSession'], isNull);

      // После выключения слежения экран снова может писать.
      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'after follow'},
      );
      expect(allowedStatus, HttpStatus.accepted);
    });

    test('workspace handoff moves every open chat', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'openChatIds': ['c1', 'c2'],
          'activeArea': 'projects',
          'activeProjectId': 'p1',
          'presenceRevision': 1,
        },
      );

      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'workspace-phone',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(
            handoff: true,
            workspace: true,
            approvalActions: true,
          ).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetJson = jsonDecode(targetBody) as Map;
      final targetSession = targetJson['sessionId'] as String;
      final targetFingerprint = ApiAccessLog.fingerprint(targetSession);

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'mode': 'move',
          'workspace': true,
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final requestJson = jsonDecode(requestBody) as Map;
      final handoffId = requestJson['handoffId'] as String;
      final workspace = requestJson['workspace'] as Map;
      expect(workspace['activeChatId'], 'c1');
      expect(workspace['activeArea'], 'projects');
      expect(workspace['activeProjectId'], 'p1');
      expect(
        (workspace['chats'] as List).cast<Map>().map((item) => item['id']),
        ['c1', 'c2'],
      );

      final (acceptStatus, acceptBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: targetSession,
      );
      expect(acceptStatus, HttpStatus.ok);
      expect((jsonDecode(acceptBody) as Map)['workspace'], isNotNull);

      // Целевой экран владеет обоими чатами: область переносится целиком, а не
      // только активный чат.
      final (_, targetSnapshot) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: targetSession,
      );
      final targetActive =
          ((jsonDecode(targetSnapshot) as Map)['active'] as List).cast<Map>();
      expect(targetActive.map((item) => item['chatId']), ['c1', 'c2']);
      expect(
        targetActive.every((item) => item['ownedByCurrent'] == true),
        isTrue,
      );

      final (blockedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c2/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'from the old screen'},
      );
      expect(blockedStatus, HttpStatus.conflict);
      final (allowedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c2/messages',
        token: _token,
        session: targetSession,
        body: {'text': 'from the restored workspace'},
      );
      expect(allowedStatus, HttpStatus.accepted);

      // Отмена возвращает управление всей областью, а не одному чату.
      final (cancelStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/handoff/$handoffId',
        token: _token,
        session: sessionId,
      );
      expect(cancelStatus, HttpStatus.noContent);
      final (_, sourceSnapshot) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/handoffs',
        token: _token,
        session: sessionId,
      );
      expect((jsonDecode(sourceSnapshot) as Map)['active'], isEmpty);
    });

    test('workspace handoff needs the target capability', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'plain-phone',
          'x-client-platform': 'android',
        },
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetFingerprint = ApiAccessLog.fingerprint(
        (jsonDecode(targetBody) as Map)['sessionId'] as String,
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': targetFingerprint,
          'workspace': true,
        },
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'workspace_not_supported',
      );
    });

    test('handoff rejects a target without the capability', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'old-install'},
        body: {'protocol': 1},
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;

      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(targetSession),
          'mode': 'move',
        },
      );

      expect(status, HttpStatus.conflict);
      expect(
        (jsonDecode(body) as Map)['error']['code'],
        'handoff_not_supported',
      );
    });

    test('declining a handoff keeps the source in control', () async {
      final (targetStatus, targetBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(targetStatus, HttpStatus.ok);
      final targetSession =
          (jsonDecode(targetBody) as Map)['sessionId'] as String;

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(targetSession),
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'] as String;

      final (declineStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/decline',
        token: _token,
        session: targetSession,
      );
      expect(declineStatus, HttpStatus.noContent);

      final (sendStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/chats/c1/messages',
        token: _token,
        session: sessionId,
        body: {'text': 'still mine'},
      );
      expect(sendStatus, HttpStatus.accepted);
    });

    test('deleting a handed off chat releases it with a reason', () async {
      final (phoneStatus, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'phone-install'},
        body: {
          'protocol': 1,
          'capabilities': const DeviceCapabilities(handoff: true).toJson(),
        },
      );
      expect(phoneStatus, HttpStatus.ok);
      final phone = (jsonDecode(phoneBody) as Map)['sessionId'] as String;

      // Источник слушает SSE: событие о снятии владения адресовано всем, но
      // проверить причину нужно на живом потоке.
      final sse = await client.getUrl(Uri.parse('$sessionBase/api/v1/events'));
      sse.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', sessionId);
      final lines = StreamIterator(
        (await sse.close())
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final (requestStatus, requestBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff',
        token: _token,
        session: sessionId,
        body: {
          'chatId': 'c1',
          'targetSession': ApiAccessLog.fingerprint(phone),
          'mode': 'move',
        },
      );
      expect(requestStatus, HttpStatus.accepted);
      final handoffId = (jsonDecode(requestBody) as Map)['handoffId'] as String;
      final (acceptStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
        token: _token,
        session: phone,
      );
      expect(acceptStatus, HttpStatus.ok);

      // Удалить чат может владелец: источник получил бы тот же конфликт, что и
      // на сообщение.
      final (deleteStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/chats/c1',
        token: _token,
        session: phone,
      );
      expect(deleteStatus, HttpStatus.ok);

      final ended = await _waitSseEvent(lines, 'handoffEnded');
      expect(ended['chatId'], 'c1');
      expect(ended['reason'], 'chat_deleted');
      await lines.cancel();
    });

    test('delete closes the session', () async {
      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/session',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (after, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(after, HttpStatus.gone);
    });

    test('another screen can be removed by its fingerprint', () async {
      final (secondStatus, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'client-install-2'},
        body: {'protocol': 1},
      );
      expect(secondStatus, HttpStatus.ok);
      final secondSessionId =
          (jsonDecode(secondBody) as Map)['sessionId'] as String;
      final fingerprint = ApiAccessLog.fingerprint(secondSessionId);

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/$fingerprint',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: secondSessionId,
      );
      expect(gone, HttpStatus.gone);

      // Текущий экран не пострадал: закрывается ровно одно подключение.
      final (current, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(current, HttpStatus.ok);

      // Повтор по устаревшему списку и неизвестный fingerprint безопасны.
      final (repeated, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/$fingerprint',
        token: _token,
        session: sessionId,
      );
      expect(repeated, HttpStatus.noContent);

      final (unknown, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/sessions/unknown1',
        token: _token,
        session: sessionId,
      );
      expect(unknown, HttpStatus.noContent);
    });

    test('device registry carries name, last seen and live sessions', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.ok);
      final json = jsonDecode(body) as Map;
      final devices = (json['devices'] as List).cast<Map>();
      expect(devices, hasLength(1));
      final device = devices.single;
      expect(device['id'], 'client-install-1');
      expect(device['name'], 'ProbablyWorks · linux');
      expect(device['online'], isTrue);
      expect(device['sessionCount'], 1);
      expect(device['current'], isTrue);
      expect(device['lastSeenAt'], isA<String>());

      final (_, sessionsBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/sessions',
        token: _token,
        session: sessionId,
      );
      final sessions = (jsonDecode(sessionsBody) as Map)['sessions'] as List;
      expect((sessions.single as Map)['deviceName'], 'ProbablyWorks · linux');
    });

    test('manual control moves attention to the chosen device', () async {
      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'client-install-2',
          'x-client-platform': 'android',
        },
        body: {'protocol': 1},
      );
      final second = jsonDecode(secondBody) as Map;
      expect(second['supportsControl'], isTrue);

      Future<(int, Map)> sessions() async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/sessions',
          token: _token,
          session: sessionId,
        );
        expect(status, HttpStatus.ok);
        return (status, jsonDecode(body) as Map);
      }

      final (takeStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/control',
        token: _token,
        session: sessionId,
      );
      expect(takeStatus, HttpStatus.noContent);

      var (_, snapshot) = await sessions();
      Map sessionOf(String clientId) => (snapshot['sessions'] as List)
          .cast<Map>()
          .singleWhere((item) => item['clientId'] == clientId);
      expect(snapshot['controlDeviceKey'], 'client-install-1');
      expect(sessionOf('client-install-1')['control'], isTrue);
      expect(sessionOf('client-install-1')['attention'], isTrue);
      expect(sessionOf('client-install-2')['control'], isFalse);
      expect(sessionOf('client-install-2')['attention'], isFalse);

      final (switchStatus, _) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(switchStatus, HttpStatus.noContent);

      (_, snapshot) = await sessions();
      expect(sessionOf('client-install-2')['control'], isTrue);
      expect(sessionOf('client-install-2')['attention'], isTrue);
      expect(sessionOf('client-install-1')['control'], isFalse);

      final (releaseStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(releaseStatus, HttpStatus.noContent);

      (_, snapshot) = await sessions();
      expect(snapshot['controlDeviceKey'], isNull);

      final (_, devicesBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      final devices = (jsonDecode(devicesBody) as Map)['devices'] as List;
      expect(
        devices.cast<Map>().every((device) => device['control'] == false),
        isTrue,
      );
    });

    test('manual control rejects unknown and offline devices', () async {
      final (unknown, unknownBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/missing/control',
        token: _token,
        session: sessionId,
      );
      expect(unknown, HttpStatus.notFound);
      expect(
        ((jsonDecode(unknownBody) as Map)['error'] as Map)['code'],
        'device_not_found',
      );

      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-id': 'client-install-2',
          'x-client-platform': 'android',
        },
        body: {'protocol': 1},
      );
      final secondSessionId = (jsonDecode(secondBody) as Map)['sessionId'];
      final (deleteStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/session',
        token: _token,
        session: secondSessionId as String,
      );
      expect(deleteStatus, HttpStatus.noContent);

      final (offline, offlineBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-2/control',
        token: _token,
        session: sessionId,
      );
      expect(offline, HttpStatus.conflict);
      expect(
        ((jsonDecode(offlineBody) as Map)['error'] as Map)['code'],
        'device_offline',
      );
    });

    test('rejects empty and overlong device names', () async {
      for (final name in ['   ', 'a' * 65]) {
        final (status, body) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1',
          token: _token,
          session: sessionId,
          body: {'name': name},
        );
        expect(status, HttpStatus.badRequest);
        final error = (jsonDecode(body) as Map)['error'] as Map;
        expect(error['code'], 'bad_device_name');
      }

      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1',
        token: _token,
        session: sessionId,
        body: {'name': ' \tРабочий Mac\n '},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['name'], 'Рабочий Mac');
    });

    test('malformed client name header does not break handshake', () async {
      // Сырой `%` не является percent-кодированием: сервер обязан использовать
      // заголовок как есть, а не отвечать 500 на рукопожатии.
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-name': '100%'},
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['sessionId'], isA<String>());
    });

    test('renaming a device survives later handshakes', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1',
        token: _token,
        session: sessionId,
        body: {'name': 'Рабочий Mac'},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['name'], 'Рабочий Mac');

      final (_, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {
          ...clientHeaders,
          'x-client-name': Uri.encodeComponent('Чужое имя'),
        },
        body: {'protocol': 1},
      );
      final handshake = jsonDecode(handshakeBody) as Map;
      expect(handshake['deviceName'], 'Рабочий Mac');

      final (_, listBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: sessionId,
      );
      final device = ((jsonDecode(listBody) as Map)['devices'] as List)
          .cast<Map>()
          .single;
      expect(device['name'], 'Рабочий Mac');
      expect(device['sessionCount'], 2);
    });

    test(
      'device push registration stores a token and syncs the snapshot',
      () async {
        final (status, body) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {'token': 'fcm-token', 'platform': 'linux'},
        );
        expect(status, HttpStatus.ok);
        final push = (jsonDecode(body) as Map)['push'] as Map;
        expect(push['hasToken'], isTrue);
        expect(push['policy'], 'all');
        expect(push['revision'], 1);

        final (listStatus, listBody) = await _request(
          client,
          sessionBase,
          'GET',
          '/api/v1/client/devices',
          token: _token,
          session: sessionId,
        );
        expect(listStatus, HttpStatus.ok);
        final device = ((jsonDecode(listBody) as Map)['devices'] as List)
            .cast<Map>()
            .single;
        expect((device['push'] as Map)['hasToken'], isTrue);
      },
    );

    test('device push policy and quiet hours use the form revision', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      final (status, body) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {
          'policy': 'decisions',
          'quietHours': {
            'enabled': true,
            'startMinutes': 23 * 60,
            'endMinutes': 7 * 60,
            'utcOffsetMinutes': 180,
          },
          'expectedRevision': 1,
        },
      );
      expect(status, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['policy'], 'decisions');
      expect((push['quietHours'] as Map)['startMinutes'], 23 * 60);

      final (conflict, conflictBody) = await _request(
        client,
        sessionBase,
        'PATCH',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'policy': 'off', 'expectedRevision': 1},
      );
      expect(conflict, HttpStatus.conflict);
      expect(
        ((jsonDecode(conflictBody) as Map)['error'] as Map)['code'],
        'device_push_conflict',
      );
    });

    test(
      'device push rejects malformed values without echoing the token',
      () async {
        for (final token in ['   ', 'a' * 5000]) {
          final (status, body) = await _request(
            client,
            sessionBase,
            'PUT',
            '/api/v1/client/devices/client-install-1/push',
            token: _token,
            session: sessionId,
            body: {'token': token},
          );
          expect(status, HttpStatus.badRequest);
          if (token.trim().isNotEmpty) {
            expect(body.contains(token.trim()), isFalse);
          }
        }
        final (policyStatus, policyBody) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {'policy': 'some'},
        );
        expect(policyStatus, HttpStatus.badRequest);
        expect(
          ((jsonDecode(policyBody) as Map)['error'] as Map)['code'],
          'bad_device_push_policy',
        );
        final (quietStatus, quietBody) = await _request(
          client,
          sessionBase,
          'PATCH',
          '/api/v1/client/devices/client-install-1/push',
          token: _token,
          session: sessionId,
          body: {
            'quietHours': {'startMinutes': 1440},
          },
        );
        expect(quietStatus, HttpStatus.badRequest);
        expect(
          ((jsonDecode(quietBody) as Map)['error'] as Map)['code'],
          'quiet_start_out_of_range',
        );
      },
    );

    test('device push test and revoke act on one device', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      final (testStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/devices/client-install-1/push/test',
        token: _token,
        session: sessionId,
      );
      expect(testStatus, HttpStatus.noContent);
      expect(devicePushApi.testedDevices, ['client-install-1']);

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);
      final (again, body) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
      );
      expect(again, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['hasToken'], isFalse);
      expect(push['revokedAt'], isA<String>());
    });

    test('device push keeps the platform and takes the zone offset', () async {
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {
          'token': 'fcm-token',
          'platform': 'android',
          'utcOffsetMinutes': 180,
        },
      );
      // Повтор без платформы: это обычный рефреш токена, и он не должен
      // стирать подпись, пришедшую при первом рукопожатии.
      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token-2'},
      );
      expect(status, HttpStatus.ok);
      final push = (jsonDecode(body) as Map)['push'] as Map;
      expect(push['platform'], 'android');
      expect((push['quietHours'] as Map)['utcOffsetMinutes'], 180);

      final (badStatus, badBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/client-install-1/push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token', 'utcOffsetMinutes': 5000},
      );
      expect(badStatus, HttpStatus.badRequest);
      expect(
        ((jsonDecode(badBody) as Map)['error'] as Map)['code'],
        'quiet_offset_out_of_range',
      );
    });

    test('device push rejects an empty device id', () async {
      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices//push',
        token: _token,
        session: sessionId,
        body: {'token': 'fcm-token'},
      );
      expect(status, HttpStatus.badRequest);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'bad_device_id',
      );
      final (testStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/devices//push/test',
        token: _token,
        session: sessionId,
      );
      expect(testStatus, HttpStatus.badRequest);
    });

    test('disconnecting a device leaves the current screen alive', () async {
      final (_, secondBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      final secondSessionId =
          (jsonDecode(secondBody) as Map)['sessionId'] as String;

      final (status, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/sessions',
        token: _token,
        session: sessionId,
      );
      expect(status, HttpStatus.noContent);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: secondSessionId,
      );
      expect(gone, HttpStatus.gone);
      final (current, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: sessionId,
      );
      expect(current, HttpStatus.ok);
    });

    test('pairing trusts devices and can be required for handshakes', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (trustedStatus, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      expect(trustedStatus, HttpStatus.ok);
      final trusted = jsonDecode(trustedBody) as Map;
      expect(trusted['trusted'], isTrue);
      expect(trusted['trustRequired'], isFalse);
      expect(trusted['devicePaired'], isTrue);
      expect(trusted['canPairCurrentDevice'], isFalse);
      final trustedSession = trusted['sessionId'] as String;

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final phoneToken = await _pairDevice(
        client,
        sessionBase,
        token: _token,
        session: trustedSession,
        deviceHeaders: phoneHeaders,
      );
      final (phoneStatus, phoneBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      expect(phoneStatus, HttpStatus.ok);
      expect((jsonDecode(phoneBody) as Map)['trusted'], isTrue);

      final (requiredStatus, requiredBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );
      expect(requiredStatus, HttpStatus.ok, reason: requiredBody);
      expect(jsonDecode(requiredBody), containsPair('required', true));

      final (deniedStatus, deniedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: {...clientHeaders, 'x-client-id': 'tablet-install'},
        body: {'protocol': 1},
      );
      expect(deniedStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'device_not_trusted',
      );

      final (_, devicesBody) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/client/devices',
        token: _token,
        session: trustedSession,
      );
      final devices = jsonDecode(devicesBody) as Map;
      expect(devices['trustRequired'], isTrue);
      expect(
        (devices['devices'] as List).cast<Map>().every(
          (device) =>
              device['id'] == 'client-install-1' ||
              device['id'] == 'phone-install',
        ),
        isTrue,
      );
      final phone = (devices['devices'] as List).cast<Map>().firstWhere(
        (device) => device['id'] == 'phone-install',
      );
      expect(phone['trusted'], isTrue);
    });

    test('pairing emits devicePaired with the claimed device', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, handshakeBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      final trustedSession =
          (jsonDecode(handshakeBody) as Map)['sessionId'] as String;
      final (_, startBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/pairing/start',
        token: _token,
        session: trustedSession,
      );
      final offer = jsonDecode(startBody) as Map;

      final request = await client.getUrl(
        Uri.parse('$sessionBase/api/v1/events'),
      );
      request.headers
        ..set(HttpHeaders.authorizationHeader, 'Bearer $_token')
        ..set('x-client-session', trustedSession);
      final response = await request.close();
      final lines = StreamIterator(
        response
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 3)),
      );
      expect(await lines.moveNext(), isTrue);
      expect(lines.current, ': connected');

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final (claimStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/pairing/claim',
        token: _token,
        headers: phoneHeaders,
        body: {'code': offer['code']},
      );
      expect(claimStatus, HttpStatus.ok);

      String? event;
      Map<String, dynamic>? data;
      while (await lines.moveNext()) {
        if (lines.current.startsWith('event:')) {
          event = lines.current.replaceFirst('event:', '').trim();
        } else if (lines.current.startsWith('data:') && event != null) {
          data = Map<String, dynamic>.from(
            jsonDecode(lines.current.replaceFirst('data:', '').trim()) as Map,
          );
          if (event == 'devicePaired') break;
        }
      }
      await lines.cancel();

      expect(event, 'devicePaired');
      expect(data, isNotNull);
      expect(data!['pairingId'], offer['id']);
      expect(data['deviceId'], 'phone-install');
      expect(data['deviceName'], isNotEmpty);
      expect(data['trustedAt'], isA<String>());
    });

    test('revoking a device closes sessions and rejects its key', () async {
      final currentToken = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': currentToken},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;

      final phoneHeaders = {
        ...clientHeaders,
        'x-client-id': 'phone-install',
        'x-client-platform': 'android',
      };
      final phoneToken = await _pairDevice(
        client,
        sessionBase,
        token: _token,
        session: trustedSession,
        deviceHeaders: phoneHeaders,
      );
      final (_, phoneHandshake) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      final phoneSession =
          (jsonDecode(phoneHandshake) as Map)['sessionId'] as String;

      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );

      final (revokeStatus, _) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/phone-install/trust',
        token: _token,
        session: trustedSession,
      );
      expect(revokeStatus, HttpStatus.ok);

      final (gone, _) = await _request(
        client,
        sessionBase,
        'GET',
        '/api/v1/chats',
        token: _token,
        session: phoneSession,
      );
      expect(gone, HttpStatus.gone);

      final (denied, deniedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: phoneHeaders,
        body: {'protocol': 1, 'deviceToken': phoneToken},
      );
      expect(denied, HttpStatus.forbidden);
      expect(
        ((jsonDecode(deniedBody) as Map)['error'] as Map)['code'],
        'device_not_trusted',
      );
    });

    test('the last trusted device cannot be revoked while required', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );

      final (status, body) = await _request(
        client,
        sessionBase,
        'DELETE',
        '/api/v1/client/devices/client-install-1/trust',
        token: _token,
        session: trustedSession,
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'last_trusted_device',
      );
      expect(deviceStore.devices['client-install-1']?.trusted, isTrue);
    });

    test(
      'enabled trust rejects unpaired handshakes even from loopback',
      () async {
        final token = await _pairSelf(
          client,
          sessionBase,
          token: _token,
          session: sessionId,
          deviceHeaders: clientHeaders,
        );
        final (_, trustedBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: clientHeaders,
          body: {'protocol': 1, 'deviceToken': token},
        );
        final trustedSession =
            (jsonDecode(trustedBody) as Map)['sessionId'] as String;
        final (enableStatus, enableBody) = await _request(
          client,
          sessionBase,
          'PUT',
          '/api/v1/client/devices/trust',
          token: _token,
          session: trustedSession,
          body: {'required': true},
        );
        expect(enableStatus, HttpStatus.ok);
        expect((jsonDecode(enableBody) as Map)['recoveryKey'], isNotEmpty);

        // Все тестовые запросы идут с loopback — исключения для него больше
        // нет.
        final tabletHeaders = {
          ...clientHeaders,
          'x-client-id': 'tablet-install',
          'x-client-platform': 'linux',
        };
        final (handshakeStatus, handshakeBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/handshake',
          token: _token,
          headers: tabletHeaders,
          body: {'protocol': 1},
        );
        expect(handshakeStatus, HttpStatus.forbidden);
        expect(
          ((jsonDecode(handshakeBody) as Map)['error'] as Map)['code'],
          'device_not_trusted',
        );

        // При включённом требовании самопарение закрыто даже у текущего
        // доверенного окна: новый ключ ставится только кодом.
        final (selfStatus, selfBody) = await _request(
          client,
          sessionBase,
          'POST',
          '/api/v1/client/devices/self/pair',
          token: _token,
          session: trustedSession,
          headers: clientHeaders,
        );
        expect(selfStatus, HttpStatus.forbidden);
        expect(
          ((jsonDecode(selfBody) as Map)['error'] as Map)['code'],
          'pairing_not_allowed',
        );
      },
    );

    test('a one-time recovery key opens the fence and is burned', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      final (_, enableBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true},
      );
      final recoveryKey =
          (jsonDecode(enableBody) as Map)['recoveryKey'] as String;
      expect(recoveryKey, isNotEmpty);

      final tabletHeaders = {
        ...clientHeaders,
        'x-client-id': 'tablet-install',
        'x-client-platform': 'linux',
      };
      final (lockedStatus, _) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: tabletHeaders,
        body: {'protocol': 1},
      );
      expect(lockedStatus, HttpStatus.forbidden);

      final (badStatus, badBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': 'not-the-key'},
      );
      expect(badStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(badBody) as Map)['error'] as Map)['code'],
        'recovery_key_invalid',
      );

      final (recoverStatus, recoverBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': recoveryKey},
      );
      expect(recoverStatus, HttpStatus.ok);
      expect(jsonDecode(recoverBody), containsPair('required', false));

      final (openedStatus, openedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: tabletHeaders,
        body: {'protocol': 1},
      );
      expect(openedStatus, HttpStatus.ok);
      expect((jsonDecode(openedBody) as Map)['trusted'], isFalse);

      // Ключ одноразовый: повтор после успеха не открывает забор.
      final (reusedStatus, reusedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/trust/recover',
        token: _token,
        body: {'recoveryKey': recoveryKey},
      );
      expect(reusedStatus, HttpStatus.forbidden);
      expect(
        ((jsonDecode(reusedBody) as Map)['error'] as Map)['code'],
        'recovery_key_invalid',
      );
    });

    test('pairing the current device works before trust is enabled', () async {
      final store = _FakeClientDeviceStore();
      final localServer = ApiServer(
        _backend,
        _token,
        port: 0,
        clientDevices: store,
        clientSessions: ClientSessionRegistry(
          ttl: const Duration(seconds: 60),
          sweepInterval: const Duration(hours: 1),
          now: () => sessionNow,
        ),
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final localBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['trusted'], isFalse);
      expect(handshake['devicePaired'], isFalse);
      expect(handshake['canPairCurrentDevice'], isTrue);
      final localSession = handshake['sessionId'] as String;
      expect(store.devices['client-install-1']?.trusted, isFalse);

      final (selfStatus, selfBody) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/devices/self/pair',
        token: _token,
        session: localSession,
        headers: clientHeaders,
      );
      expect(selfStatus, HttpStatus.ok);
      expect((jsonDecode(selfBody) as Map)['devicePaired'], isTrue);
      expect(store.devices['client-install-1']?.trusted, isTrue);
    });

    test('a lost device key is repaired by pairing again', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      expect(deviceStore.devices['client-install-1']?.trusted, isTrue);

      // Клиент потерял секрет, но запись в реестре ещё доверенная:
      // представление не должно называть себя сопряжённым.
      final (status, body) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.ok);
      final handshake = jsonDecode(body) as Map;
      expect(handshake['trusted'], isFalse);
      expect(handshake['devicePaired'], isFalse);
      expect(handshake['canPairCurrentDevice'], isTrue);

      final replacement = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: handshake['sessionId'] as String,
        deviceHeaders: clientHeaders,
      );
      expect(replacement, isNot(token));
      final (_, afterBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': replacement},
      );
      expect((jsonDecode(afterBody) as Map)['devicePaired'], isTrue);

      // Новый ключ заменил старый: прежний секрет больше не доверенный.
      final (_, staleBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      expect((jsonDecode(staleBody) as Map)['trusted'], isFalse);
    });

    test('degraded trust explains how to get back in', () async {
      final store = _FakeClientDeviceStore()
        ..config = const DeviceTrustConfig(required: true, revision: 4);
      final localServer = ApiServer(
        _backend,
        _token,
        port: 0,
        clientDevices: store,
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final localBase = 'http://127.0.0.1:$port';
      final (status, body) = await _request(
        client,
        localBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1},
      );
      expect(status, HttpStatus.forbidden);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'device_trust_degraded',
      );
    });

    test('a store failure does not reject the device key', () async {
      final store = _FakeClientDeviceStore()..failVerify = true;
      final localServer = ApiServer(
        _backend,
        _token,
        port: 0,
        clientDevices: store,
      );
      final port = await localServer.start();
      addTearDown(localServer.stop);
      final (status, body) = await _request(
        client,
        'http://127.0.0.1:$port',
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': 'device-secret'},
      );
      // Отдельный код: клиент по `device_not_trusted` стирает ключ, а сбой
      // хранилища его не отменяет.
      expect(status, HttpStatus.serviceUnavailable);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'device_store_unavailable',
      );
    });

    test('trust setting rejects a stale revision', () async {
      final token = await _pairSelf(
        client,
        sessionBase,
        token: _token,
        session: sessionId,
        deviceHeaders: clientHeaders,
      );
      final (_, trustedBody) = await _request(
        client,
        sessionBase,
        'POST',
        '/api/v1/client/handshake',
        token: _token,
        headers: clientHeaders,
        body: {'protocol': 1, 'deviceToken': token},
      );
      final trustedSession =
          (jsonDecode(trustedBody) as Map)['sessionId'] as String;
      final (firstStatus, firstBody) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': true, 'expectedRevision': 0},
      );
      expect(firstStatus, HttpStatus.ok);
      expect(jsonDecode(firstBody), containsPair('revision', 1));

      final (status, body) = await _request(
        client,
        sessionBase,
        'PUT',
        '/api/v1/client/devices/trust',
        token: _token,
        session: trustedSession,
        body: {'required': false, 'expectedRevision': 0},
      );
      expect(status, HttpStatus.conflict);
      expect(
        ((jsonDecode(body) as Map)['error'] as Map)['code'],
        'trust_revision_conflict',
      );
    });
  });
}
