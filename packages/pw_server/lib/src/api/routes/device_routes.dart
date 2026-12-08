import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/api_token.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/support/attention_support.dart';
import 'package:pw_server/src/api/support/chat_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';
import 'package:pw_server/src/api/support/run_control_support.dart';

/// Устройства: доверие, сопряжение, push и управление вводом.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class DeviceRoutes {
  DeviceRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Ручной выбор не является авторизацией: он только направляет внимание на
  /// конкретное устройство, пока у него есть живой экран. Устройство без
  /// экранов выбрать нельзя, иначе уведомления уходили бы в никуда.
  Future<void> takeControl(HttpRequest request, String deviceKey) {
    if (!kernel.kClientSessions.hasLiveDevice(deviceKey)) {
      final known =
          kernel.kDeviceCache.containsKey(deviceKey) ||
          kernel.kDevicePushCache.containsKey(deviceKey);
      throw AgentApiException(
        known ? HttpStatus.conflict : HttpStatus.notFound,
        known ? 'device_offline' : 'device_not_found',
        known
            ? 'the device has no live screens'
            : 'the device is not connected',
      );
    }
    kernel.kClientSessions.setControlDevice(deviceKey);
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимает ручной выбор основного устройства.
  ///
  /// Идемпотентно: повторное отпускание и отпускание с другого устройства
  /// возвращают `204`, чтобы устаревший список не показывал ошибку.
  Future<void> releaseControl(HttpRequest request, String deviceKey) {
    kernel.kClientSessions.clearControlDevice(deviceKey);
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок реестра устройств.
  ///
  /// В отличие от списка сессий, здесь остаются и устройства без активных
  /// экранов: последняя активность и имя переживают перезапуск. Маршрут нужен
  /// интерфейсу для офлайн-устройств и будущей адресной доставке уведомлений.
  Future<void> clientDeviceList(HttpRequest request) {
    final current = request.headers.value(ApiKernel.kClientSessionHeader);
    kernel.kJson(request.response, HttpStatus.ok, {
      'devices': kernel.kClientDevicesJson(currentSessionId: current),
      'presenceRevision': kernel.kClientSessions.revision,
      'supportsControl': true,
      'supportsHandoff': true,
      'supportsWorkspace': true,
      'supportsFollow': true,
      // Новый сервер умеет доску состояния без присутствия и права записи.
      'supportsMonitor': true,
      // Новый сервер хранит политику подтверждений отдельно от доверия.
      'supportsApprovalPolicy': true,
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      'supportsSseReplay': true,
      'supportsUndo': kernel.kSupportsUndo,
      'supportsRunControl': kernel.kSupportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      'supportsSideChats': kernel.kSupportsSideChats,
      // Новый сервер умеет переносить чат на другой Host вместе с папкой.
      'supportsHostHandoff': kernel.kSupportsHostHandoff,
      'controlDeviceKey': kernel.kClientSessions.controlDeviceKey,
      'trustRequired': kernel.kTrustRequired,
      'trustRevision': kernel.kTrustRevision,
      'trustDegraded': kernel.kTrustRequired && !kernel.kHasTrustedDevices,
      'recoveryKeySet': kernel.kRecoveryKeySet,
      'devicePaired': kernel.kIsSessionDevicePaired(
        kernel.kRequestSession(request),
      ),
      'canPairCurrentDevice': kernel.kCanPairCurrentDevice(request),
    });
    return Future<void>.value();
  }

  /// Переименовывает устройство в реестре.
  ///
  /// Это операция над подписью, а не над доступом: `clientId` не даёт прав, и
  /// переименование не меняет сессии. Устройство без записи в реестре не
  /// угадывается: клиент должен сначала подключиться, чтобы сервер узнал его
  /// платформу и приложение.
  Future<void> renameClientDevice(HttpRequest request, String deviceId) async {
    final store = kernel.clientDevices;
    if (store == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final body = await kernel.kBody(request);
    final raw = body['name'];
    if (raw is! String) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_name',
        'name must be a string',
      );
    }
    final problem = ClientDevice.validateName(raw);
    if (problem != null) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'bad_device_name',
        switch (problem) {
          ClientDeviceNameProblem.empty => 'name must not be empty',
          ClientDeviceNameProblem.tooLong =>
            'name must not be longer than ${ClientDevice.maxNameLength} '
                'characters',
        },
      );
    }
    final name = ClientDevice.normalizeName(raw);
    final device = await store.rename(deviceId, name);
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    kernel.kDeviceCache[device.id] = device;
    // Снимок присутствия несёт имена устройств: без нового события открытые
    // списки показывали бы старое имя до следующего heartbeat.
    kernel.kClientSessions.notifyChanged();
    kernel.kJson(
      request.response,
      HttpStatus.ok,
      kernel.kClientDeviceJson(
        key: device.id,
        cached: device,
        sessions: _sessionsOfDevice(device.id),
        currentSessionId: request.headers.value(ApiKernel.kClientSessionHeader),
        now: kernel.kClientSessions.now,
      ),
    );
  }

  /// Отключает все экраны устройства, кроме текущего представления.
  ///
  /// Это уборка зависших представлений, а не отзыв доступа: открытый экран
  /// пройдёт рукопожатие заново. Текущую сессию не трогаем, иначе нажатие на
  /// собственном устройстве закрыло бы окно, из которого его нажали.
  Future<void> deleteClientDeviceSessions(
    HttpRequest request,
    String deviceId,
  ) {
    final current = request.headers.value(ApiKernel.kClientSessionHeader);
    for (final session in kernel.kClientSessions.list()) {
      if (session.id == current) continue;
      if (ClientSessionRegistry.deviceKeyOf(session) == deviceId) {
        kernel.kClientSessions.remove(session.id);
      }
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  List<ClientSession> _sessionsOfDevice(String deviceId) => [
    for (final session in kernel.kClientSessions.list())
      if (ClientSessionRegistry.deviceKeyOf(session) == deviceId) session,
  ];

  /// Открывает окно сопряжения и показывает одноразовый код.
  ///
  /// Код может выдать только само сопряжённое устройство. Несопряжённое
  /// сначала ставит первый ключ (только до включения требования), а дальше
  /// получает код от доверенного устройства. При включённом требовании
  /// самопарение закрыто: если все ключи потеряны, используется ключ
  /// восстановления.
  Future<void> startPairing(HttpRequest request) async {
    final store = kernel.kRequireDeviceStore();
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    if (!await store.isTrusted(deviceKey)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_paired',
        'pair this device before adding another',
      );
    }
    if (!session.trusted) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'pairing can be started from a trusted device only',
      );
    }
    final grant = kernel.kPairing.start();
    kernel.kJson(request.response, HttpStatus.ok, {
      'id': grant.id,
      'code': grant.code,
      'createdAt': grant.createdAt.toUtc().toIso8601String(),
      'expiresAt': grant.expiresAt.toUtc().toIso8601String(),
      'ttlSeconds': kernel.kPairing.ttl.inSeconds,
    });
  }

  /// Сопрягает текущее устройство без одноразового кода.
  ///
  /// Доступно, пока требование доверенного устройства выключено: это первый
  /// шаг на новом агенте и одновременно восстановление после потери ключа
  /// (переустановка, сброс хранилища секретов) — новый ключ заменяет старый.
  /// Код для другого устройства после этого выдаёт уже сопряжённое.
  Future<void> pairCurrentDevice(HttpRequest request) async {
    final store = kernel.kRequireDeviceStore();
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    if (!kernel.kCanPairSession(session)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_not_allowed',
        'this device must be paired with a code from a trusted device',
      );
    }
    final info = kernel.kClientInfo(request);
    final recorded = await kernel.kRecordDevice(info);
    if (recorded == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final token = ApiTokenStore.generateApiToken();
    final device = await store.setTrust(
      id: recorded.id,
      credentialHash: kernel.kDeviceCredentialHash(token),
      at: kernel.kClientSessions.now,
    );
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    kernel.kDeviceCache[device.id] = device;
    kernel.kHasTrustedDevices = true;
    kernel.kClientSessions.setDeviceTrusted(device.id, true);
    kernel.kJson(request.response, HttpStatus.ok, {
      'deviceId': device.id,
      'deviceToken': token,
      'trustedAt': (kernel.kClientSessions.now).toUtc().toIso8601String(),
      'devicePaired': true,
      'canPairCurrentDevice': false,
      'recoveryKeySet': kernel.kRecoveryKeySet,
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'supportsApprovalPolicy': true,
    });
  }

  /// Отменяет открытое окно сопряжения.
  Future<void> cancelPairing(HttpRequest request, String pairingId) {
    kernel.kRequireDeviceStore();
    kernel.kPairing.cancel(pairingId);
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Погашает одноразовый код и выдаёт устройству его секрет.
  ///
  /// Маршрут не требует сессии: устройство ещё не допущено. Bearer-токен при
  /// этом обязателен, как и для рукопожатия. Сам секрет возвращается один раз
  /// и в реестре остаётся только его хеш.
  Future<void> claimPairing(HttpRequest request) async {
    final store = kernel.kRequireDeviceStore();
    final body = await kernel.kBody(request);
    final rawCode = body['code'];
    if (rawCode is! String || rawCode.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_pairing_code',
        'pairing code must be a non-empty string',
      );
    }
    final info = kernel.kClientInfo(request);
    final deviceKey = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    if (deviceKey.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'client_id_required',
        'X-Client-Id is required for pairing',
      );
    }
    if (kernel.kPairing.find(rawCode) == null) {
      // Неизвестный, истёкший и уже использованный код выглядят одинаково:
      // иначе можно было бы отличить «почти угадал» от «не угадал».
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_code_invalid',
        'pairing code is invalid or expired',
      );
    }
    // Устройство могло ещё ни разу не появляться в реестре: записываем его
    // описание до выдачи ключа, иначе доверять будет нечему. Код гасим только
    // после этого: сбой записи не должен сжигать единственную попытку.
    final recorded = await kernel.kRecordDevice(info);
    if (recorded == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    final claim = kernel.kPairing.claim(rawCode, deviceKey);
    if (claim == null) {
      // Окно закрыли или погасили параллельным запросом, пока мы записывали
      // устройство.
      throw const AgentApiException(
        HttpStatus.forbidden,
        'pairing_code_invalid',
        'pairing code is invalid or expired',
      );
    }
    final token = ApiTokenStore.generateApiToken();
    final device = await store.setTrust(
      id: deviceKey,
      credentialHash: kernel.kDeviceCredentialHash(token),
      at: kernel.kClientSessions.now,
    );
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    kernel.kDeviceCache[device.id] = device;
    kernel.kHasTrustedDevices = true;
    // Сопряжённое устройство может уже держать живое окно: обновляем признак
    // у всех его сессий, чтобы интерфейс не ждал нового рукопожатия.
    kernel.kClientSessions.setDeviceTrusted(deviceKey, true);
    // Устройство, которое показывало код, сразу узнаёт об успехе. Событие
    // глобальное, но интерфейс сопоставляет его по id окна сопряжения.
    if (!kernel.kStateEvents.isClosed) {
      final name = device.name.isNotEmpty
          ? device.name
          : ClientDevice.fallbackName(app: info.app, platform: info.platform);
      kernel.kStateEvents.add(
        SseDevicePaired(
          pairingId: claim.grant.id,
          deviceId: deviceKey,
          deviceName: name,
          trustedAt: kernel.kClientSessions.now,
        ),
      );
    }
    kernel.kJson(request.response, HttpStatus.ok, {
      'deviceId': deviceKey,
      'deviceToken': token,
      'trustedAt': (kernel.kClientSessions.now).toUtc().toIso8601String(),
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'trustRequired': kernel.kTrustRequired,
      'trustRevision': kernel.kTrustRevision,
      'recoveryKeySet': kernel.kRecoveryKeySet,
    });
  }

  /// Включает или выключает требование доверенного устройства.
  ///
  /// Включить требование может только сопряжённое устройство: забор ставит
  /// тот, кто уже внутри. При включении сервер выдаёт одноразовый ключ
  /// восстановления — единственный способ снять требование, если все ключи
  /// устройств потеряны. Выключение стирает старый ключ: следующее включение
  /// выдаст новый.
  Future<void> setTrustRequired(HttpRequest request) async {
    final store = kernel.kRequireDeviceStore();
    final body = await kernel.kBody(request);
    final required = body['required'];
    if (required is! bool) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_trust_setting',
        'required must be a boolean',
      );
    }
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    if (required && !kernel.kIsSessionDevicePaired(session)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_paired',
        'pair this device before requiring trusted devices',
      );
    }
    if ((required || kernel.kHasTrustedDevices) && !session.trusted) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'trust settings can be changed from a trusted device only',
      );
    }
    if (required && !await store.hasTrustedDevices()) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'no_trusted_devices',
        'pair a device before requiring trusted devices',
      );
    }
    final expected = body['expectedRevision'];
    final expectedRevision = expected is num && expected.isFinite
        ? expected.toInt()
        : null;
    // Ключ восстановления выдаётся один раз — при включении, если его ещё нет.
    final issueRecoveryKey = required && !await store.hasRecoveryKey();
    final recoveryKey = issueRecoveryKey
        ? ApiTokenStore.generateApiToken()
        : null;
    final DeviceTrustConfig config;
    try {
      config = await store.setTrustRequired(
        required: required,
        expectedRevision: expectedRevision,
        recoveryHash: recoveryKey == null
            ? null
            : kernel.kRecoveryHash(recoveryKey),
        // Выключение инвалидирует старую калитку: следующее включение
        // выдаст новый ключ.
        clearRecovery: !required,
      );
    } on DeviceTrustRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'trust_revision_conflict',
          'trust setting has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    kernel.kTrustRequired = config.required;
    kernel.kTrustRevision = config.revision;
    kernel.kRecoveryKeySet = config.recoveryKeySet;
    kernel.kHasTrustedDevices = await store.hasTrustedDevices();
    if (required) {
      // Ранее подключённые непроверенные окна больше не должны работать:
      // устройство без ключа сможет вернуться только после сопряжения.
      for (final item in kernel.kClientSessions.list()) {
        if (!item.trusted) kernel.kClientSessions.remove(item.id);
      }
    }
    kernel.kClientSessions.notifyChanged();
    kernel.kJson(request.response, HttpStatus.ok, {
      'required': kernel.kTrustRequired,
      'revision': kernel.kTrustRevision,
      'trustDegraded': kernel.kTrustRequired && !kernel.kHasTrustedDevices,
      'recoveryKeySet': kernel.kRecoveryKeySet,
      // Сырой ключ возвращается только в момент выпуска. Клиент показывает
      // его один раз; в базе остаётся только хеш.
      'recoveryKey': recoveryKey,
      'devicePaired': kernel.kIsSessionDevicePaired(
        kernel.kRequestSession(request),
      ),
      'canPairCurrentDevice': kernel.kCanPairCurrentDevice(request),
    });
  }

  /// Снимает требование сопряжения по одноразовому ключу восстановления.
  ///
  /// Маршрут не требует сессии: он нужен именно тогда, когда ни одно
  /// устройство не может пройти рукопожатие. Bearer-токен обязателен, ключ
  /// сравнивается с хешем в базе. После успеха ключ стирается, а следующее
  /// включение требования выдаст новый.
  Future<void> recoverTrust(HttpRequest request) async {
    final store = kernel.kRequireDeviceStore();
    final body = await kernel.kBody(request);
    final raw = body['recoveryKey'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_recovery_key',
        'recoveryKey must be a non-empty string',
      );
    }
    final valid = await store.verifyRecoveryKey(
      kernel.kRecoveryHash(raw.trim()),
    );
    if (!valid) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'recovery_key_invalid',
        'recovery key is invalid or already used',
      );
    }
    final DeviceTrustConfig config;
    try {
      config = await store.setTrustRequired(
        required: false,
        clearRecovery: true,
      );
    } on DeviceTrustRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'trust_revision_conflict',
          'trust setting has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    kernel.kTrustRequired = false;
    kernel.kTrustRevision = config.revision;
    kernel.kRecoveryKeySet = false;
    kernel.kHasTrustedDevices = await store.hasTrustedDevices();
    AppLog.root.warning(
      'device trust requirement disabled with a recovery key',
    );
    kernel.kClientSessions.notifyChanged();
    kernel.kJson(request.response, HttpStatus.ok, {
      'required': false,
      'revision': kernel.kTrustRevision,
      'trustDegraded': false,
      'recoveryKeySet': false,
    });
  }

  /// Отзывает доверие устройства и закрывает его окна.
  ///
  /// Последнее доверенное устройство нельзя отозвать, пока действует
  /// требование: это заперло бы владельца снаружи. Сначала нужно выключить
  /// требование или сопрячь другое устройство.
  Future<void> revokeDeviceTrust(HttpRequest request, String deviceId) async {
    final store = kernel.kRequireDeviceStore();
    final session = kernel.kRequestSession(request);
    if (kernel.kHasTrustedDevices && !(session?.trusted ?? false)) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'trusted_device_required',
        'devices can be revoked from a trusted device only',
      );
    }
    final existing = kernel.kDeviceCache[deviceId];
    if (existing != null && existing.trusted && kernel.kTrustRequired) {
      final remaining = await store.hasTrustedDevices(exceptId: deviceId);
      if (!remaining) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'last_trusted_device',
          'cannot revoke the last trusted device while trust is required',
        );
      }
    }
    final device = await store.revokeTrust(deviceId);
    if (device == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    kernel.kDeviceCache[device.id] = device;
    kernel.kHasTrustedDevices = await store.hasTrustedDevices();
    // Отзыв должен действовать сразу: закрываем все окна устройства, а не
    // ждём, пока они истекут по TTL.
    kernel.kClientSessions
      ..removeDeviceSessions(deviceId)
      ..notifyChanged();
    kernel.kJson(request.response, HttpStatus.ok, {
      'id': device.id,
      'trusted': false,
      'approvalPolicy': device.approvalPolicy.wireName,
      'approvalPolicyRevision': device.approvalPolicyRevision,
      'trustRequired': kernel.kTrustRequired,
      'trustRevision': kernel.kTrustRevision,
      'trustDegraded': kernel.kTrustRequired && !kernel.kHasTrustedDevices,
      'recoveryKeySet': kernel.kRecoveryKeySet,
      'devicePaired': kernel.kIsSessionDevicePaired(
        kernel.kRequestSession(request),
      ),
      'canPairCurrentDevice': kernel.kCanPairCurrentDevice(request),
    });
  }

  /// Проверяет идентификатор устройства из пути.
  ///
  /// Пустая строка после декодирования означает битый URL, а не «устройство
  /// без имени»: репозиторий отвергает такой ключ необработанным
  /// `ArgumentError`.
  String devicePushId(String deviceId) {
    final id = deviceId.trim();
    if (id.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_device_id',
        'device id must not be empty',
      );
    }
    return id;
  }

  /// Необязательное смещение зоны устройства из тела `PUT`.
  ///
  /// Приходит вместе с токеном от устройства, которое знает свою зону.
  /// Отсутствие поля — не ошибка: тогда сохраняется прежнее смещение.
  int? devicePushOffset(Object? raw) {
    if (raw == null) return null;
    if (raw is! num) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_quiet_offset',
        'utcOffsetMinutes must be a number',
      );
    }
    final offset = raw.toInt();
    if (offset.abs() > DeviceQuietHours.maxOffsetMinutes) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'quiet_offset_out_of_range',
        'quiet hours offset is out of range',
      );
    }
    return offset;
  }

  /// Тестовое уведомление только этому устройству.
  Future<void> testDevicePush(HttpRequest request, String deviceId) async {
    await kernel.kRequireDevicePushApi().testDevicePush(devicePushId(deviceId));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Обновляет кэш и рассылает изменение настроек устройства.
  ///
  /// Снимок присутствия несёт push-поля, поэтому открытый список устройств
  /// обновляется без отдельного запроса. `push` в общем bus нужен разделу
  /// настроек другого окна.
  Future<void> afterDevicePushChanged(String deviceId) async {
    final api = kernel.devicePushApi;
    if (api == null) return;
    final updated = await api.devicePush(deviceId);
    if (updated == null) {
      kernel.kDevicePushCache.remove(deviceId);
    } else {
      kernel.kDevicePushCache[deviceId] = updated;
    }
    kernel.domainChanges?.publish(SharedResource.push);
    kernel.kClientSessions.notifyChanged();
  }

  /// Меняет политику подтверждений устройства.
  ///
  /// Повышение до `destructive` разрешено только устройству, у которого эта
  /// политика уже есть: украденный Bearer-токен и самопарение не должны сами
  /// выдавать право на команды. Понижение доступно любому устройству, которое
  /// вообще подтверждает действия. Локальный `bootstrap` — единственное
  /// исключение: только для текущего устройства, только по loopback и только
  /// с токеном из `daemon.json`, который читает лишь приложение на машине
  /// агента. Удалённый запрос не получает ни адреса, ни токена.
  Future<void> setApprovalPolicy(HttpRequest request, String deviceId) async {
    final store = kernel.kRequireDeviceStore();
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final body = await kernel.kBody(request);
    final policy = switch (body['approvalPolicy']) {
      'none' => DeviceApprovalPolicy.none,
      'safe' => DeviceApprovalPolicy.safe,
      'destructive' => DeviceApprovalPolicy.destructive,
      final value => throw AgentApiException(
        HttpStatus.badRequest,
        'bad_approval_policy',
        'unknown approval policy: $value',
      ),
    };
    final rawRevision = body['expectedRevision'];
    if (rawRevision is! num || !rawRevision.isFinite) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_revision',
        'expectedRevision must be a number',
      );
    }
    final expectedRevision = rawRevision.toInt();
    final existing = kernel.kDeviceCache[deviceId];
    if (existing == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'device_not_found',
        'device is not registered',
      );
    }
    final sourceKey = ClientSessionRegistry.deviceKeyOf(session);
    final sourcePolicy = kernel.kApprovalPolicyFor(session);
    final bootstrap = body['bootstrap'] == true;
    if (bootstrap) {
      // Адрес проверяется как дополнительный признак, но границей доверия
      // служит токен из `daemon.json`: туннель или reverse proxy тоже
      // приходит с `127.0.0.1` и не должен получать право на bootstrap.
      final loopback =
          request.connectionInfo?.remoteAddress.isLoopback ?? false;
      final localToken = kernel.localBootstrapToken ?? '';
      final tokenMatches =
          localToken.isNotEmpty && body['localToken'] == localToken;
      if (!loopback || deviceId != sourceKey || !tokenMatches) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'bootstrap_local_required',
          'approval bootstrap is available only from the local app',
        );
      }
      if (policy != DeviceApprovalPolicy.destructive) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_bootstrap_policy',
          'bootstrap can grant destructive approvals only',
        );
      }
      if (!existing.trusted) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'device_not_paired',
          'pair this device before granting approvals',
        );
      }
    } else {
      // Подтверждать и менять политику может устройство, которому это
      // разрешено. `none` видит статус, но не управляет правами.
      if (!sourcePolicy.allowsApprovals) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'approval_policy_forbidden',
          'this device cannot change approval policies',
        );
      }
      if (policy.isAtLeast(DeviceApprovalPolicy.destructive) &&
          !sourcePolicy.allowsDestructiveApprovals) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'approval_policy_forbidden',
          'destructive approvals can be granted from a destructive device only',
        );
      }
      if (policy != DeviceApprovalPolicy.none && !existing.trusted) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'device_not_paired',
          'pair this device before granting approvals',
        );
      }
    }
    final ClientDevice updated;
    try {
      final device = await store.setApprovalPolicy(
        id: deviceId,
        policy: policy,
        expectedRevision: expectedRevision,
      );
      if (device == null) {
        throw const AgentApiException(
          HttpStatus.notFound,
          'device_not_found',
          'device is not registered',
        );
      }
      updated = device;
    } on DeviceApprovalPolicyRevisionConflict catch (error, stackTrace) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.conflict,
          'approval_policy_revision_conflict',
          'approval policy has revision ${error.currentRevision}',
        ),
        stackTrace,
      );
    }
    kernel.kDeviceCache[updated.id] = updated;
    // Политика видна в карточках и списке устройств: снимок нужно разослать
    // сразу, не дожидаясь следующего heartbeat.
    kernel.kClientSessions.notifyChanged();
    kernel.kJson(request.response, HttpStatus.ok, {
      'id': updated.id,
      'approvalPolicy': updated.approvalPolicy.wireName,
      'approvalPolicyRevision': updated.approvalPolicyRevision,
      'trusted': updated.trusted,
      'trustRequired': kernel.kTrustRequired,
      'trustRevision': kernel.kTrustRevision,
      'trustDegraded': kernel.kTrustRequired && !kernel.kHasTrustedDevices,
      'recoveryKeySet': kernel.kRecoveryKeySet,
    });
  }

  /// Разбирает тихие часы из необязательного вложенного объекта.
  ///
  /// Отсутствующее поле сохраняет текущее значение: `PATCH` может менять
  /// только политику или только окно, не пересылая остальную форму.
  DeviceQuietHours deviceQuietHours(Object? raw, DeviceQuietHours current) {
    if (raw == null) return current;
    if (raw is! Map) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_quiet_hours',
        'quietHours must be an object',
      );
    }
    final enabled = raw['enabled'] is bool
        ? raw['enabled'] as bool
        : current.enabled;
    final start = raw['startMinutes'] is num
        ? (raw['startMinutes'] as num).toInt()
        : current.startMinutes;
    final end = raw['endMinutes'] is num
        ? (raw['endMinutes'] as num).toInt()
        : current.endMinutes;
    final offset = raw['utcOffsetMinutes'] is num
        ? (raw['utcOffsetMinutes'] as num).toInt()
        : current.utcOffsetMinutes;
    final problem = DeviceQuietHours.validate(
      startMinutes: start,
      endMinutes: end,
      utcOffsetMinutes: offset,
    );
    if (problem != null) {
      throw AgentApiException(
        HttpStatus.badRequest,
        problem,
        'quiet hours are not valid',
      );
    }
    return DeviceQuietHours(
      enabled: enabled,
      startMinutes: start,
      endMinutes: end,
      utcOffsetMinutes: offset,
    );
  }

  /// Разбирает политику адресных push-уведомлений.
  DevicePushPolicy devicePushPolicy(Object? value) => switch (value) {
    'all' => DevicePushPolicy.all,
    'decisions' => DevicePushPolicy.decisions,
    'off' => DevicePushPolicy.off,
    _ => throw const AgentApiException(
      HttpStatus.badRequest,
      'bad_device_push_policy',
      'policy must be all, decisions or off',
    ),
  };

  /// Чтение и изменение push-настроек одного устройства.
  ///
  /// Токен регистрируется телом `PUT`; политика и тихие часы приходят
  /// отдельным `PATCH`, чтобы повторная регистрация токена при старте не
  /// перетирала выбор пользователя. Пустой `id` в пути — ошибка запроса, а не
  /// пустая запись: хранилище на пустой ключ ответило бы необработанным
  /// `ArgumentError` и 500.
  Future<void> routeDevicePush(HttpRequest request, String deviceId) async {
    final api = kernel.kRequireDevicePushApi();
    final id = devicePushId(deviceId);
    if (request.method == 'GET') {
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        kernel.kDevicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'PUT') {
      final body = await kernel.kBody(request);
      final rawToken = body['token'];
      if (rawToken is! String) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_push_token',
          'token must be a string',
        );
      }
      final problem = DevicePushRegistration.validateToken(rawToken);
      if (problem != null) {
        throw AgentApiException(
          HttpStatus.badRequest,
          problem,
          'push token is not valid',
        );
      }
      await api.registerDevicePushToken(
        id,
        rawToken,
        // Пустая подпись сохраняет платформу, уже известную устройству:
        // повторная регистрация без поля не должна её стирать.
        platform: body['platform'] is String ? body['platform'] as String : '',
        utcOffsetMinutes: devicePushOffset(body['utcOffsetMinutes']),
      );
      await afterDevicePushChanged(id);
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        kernel.kDevicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'PATCH') {
      final body = await kernel.kBody(request);
      final existing = await api.devicePush(id);
      final current = existing ?? DevicePushRegistration(deviceId: id);
      final rawPolicy = body['policy'];
      final policy = rawPolicy == null
          ? current.policy
          : devicePushPolicy(rawPolicy);
      final quiet = deviceQuietHours(body['quietHours'], current.quietHours);
      await api.saveDevicePushPreferences(
        id,
        policy: policy,
        quietHours: quiet,
        expectedRevision: kernel.kRevisionOf(body),
      );
      await afterDevicePushChanged(id);
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        kernel.kDevicePushEnvelope(id, await api.devicePush(id)),
      );
    }
    if (request.method == 'DELETE') {
      await api.revokeDevicePushToken(id);
      await afterDevicePushChanged(id);
      return kernel.kJson(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.methodNotAllowed,
      'method_not_allowed',
      'device push supports GET, PUT, PATCH and DELETE',
    );
  }
}
