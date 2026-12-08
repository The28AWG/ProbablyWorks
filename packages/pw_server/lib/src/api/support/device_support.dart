import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';

/// Реестр устройств, доверие, снимки присутствия и адресные запросы.
extension DeviceApiKernel on ApiKernel {
  /// Проверяет, что реестр устройств доступен.
  ClientDeviceStore kRequireDeviceStore() {
    final store = clientDevices;
    if (store == null) {
      throw const AgentApiException(
        HttpStatus.serviceUnavailable,
        'devices_unavailable',
        'device registry is not available',
      );
    }
    return store;
  }

  /// Сопряжено ли представление, от которого пришёл запрос.
  ///
  /// Опираемся на признак сессии, а не на запись в реестре: секрет есть только
  /// у клиента, предъявившего его в рукопожатии. Запись в реестре может быть
  /// доверенной, а клиент — уже без ключа (переустановка, сброс хранилища
  /// секретов), и интерфейсу нужно предлагать сопряжение, а не «сопряжено».
  bool kIsSessionDevicePaired(ClientSession? session) =>
      session?.trusted ?? false;

  /// Можно ли сопрячь текущее устройство без кода.
  ///
  /// Пока требование выключено, устройство без действующего ключа может
  /// поставить себе ключ. После включения забора самопарение закрыто: новые
  /// устройства приглашают кодом, а если все ключи потеряны — используется
  /// ключ восстановления, который сначала снимает требование.
  bool kCanPairSession(ClientSession? session) {
    if (session == null || kTrustRequired) return false;
    return !kIsSessionDevicePaired(session);
  }

  /// Можно ли сопрячь текущее устройство из этого запроса.
  bool kCanPairCurrentDevice(HttpRequest request) =>
      kCanPairSession(kRequestSession(request));

  /// SHA-256 одноразового ключа восстановления в hex.
  String kRecoveryHash(String key) =>
      sha256.convert(utf8.encode(key)).toString();

  /// SHA-256 секрета устройства в hex.
  ///
  /// В реестре хранится только хеш: утечка базы не даёт подключиться как
  /// доверенное устройство.
  String kDeviceCredentialHash(String token) =>
      sha256.convert(utf8.encode(token)).toString();

  Map<String, Object?> kDevicePushEnvelope(
    String deviceId,
    DevicePushRegistration? registration,
  ) => {'deviceId': deviceId, 'push': kDevicePushJson(registration)};

  DevicePushApi kRequireDevicePushApi() {
    final api = devicePushApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'device push API is not available',
      );
    }
    return api;
  }

  /// Переводит доменную причину в HTTP-ошибку.
  AgentApiException kDeviceRequestFailure(DeviceRequestException error) {
    final (status, code) = switch (error.problem) {
      DeviceRequestProblem.invalidAction => (
        HttpStatus.badRequest,
        'bad_device_request_action',
      ),
      DeviceRequestProblem.noCapableDevice => (
        HttpStatus.conflict,
        'no_capable_device',
      ),
      DeviceRequestProblem.deviceNotFound => (
        HttpStatus.notFound,
        'device_not_found',
      ),
      DeviceRequestProblem.deviceOffline => (
        HttpStatus.conflict,
        'device_offline',
      ),
      DeviceRequestProblem.capabilityUnsupported => (
        HttpStatus.conflict,
        'device_capability_not_supported',
      ),
      DeviceRequestProblem.untrustedDevice => (
        HttpStatus.forbidden,
        'device_not_trusted',
      ),
      DeviceRequestProblem.destructiveForbidden => (
        HttpStatus.forbidden,
        'device_destructive_forbidden',
      ),
      DeviceRequestProblem.alreadyResolved => (
        HttpStatus.conflict,
        'device_request_unavailable',
      ),
      DeviceRequestProblem.payloadTooLarge => (
        HttpStatus.requestEntityTooLarge,
        'device_request_payload_too_large',
      ),
      DeviceRequestProblem.wrongDevice => (
        HttpStatus.forbidden,
        'device_request_wrong_device',
      ),
    };
    final detail = error.detail.isEmpty ? error.problem.name : error.detail;
    return AgentApiException(status, code, detail);
  }

  /// Ищет живое устройство под запрос.
  DeviceRequestTargetResult kResolveDeviceRequestTarget(
    DeviceRequestTargetQuery query,
  ) {
    final targets = kLiveDeviceRequestTargets();
    final key = query.deviceKey?.trim() ?? '';
    if (key.isNotEmpty) {
      for (final target in targets) {
        if (target.deviceKey != key) continue;
        if (!target.supports(query.capability)) {
          return const DeviceRequestTargetResult.failure(
            DeviceRequestProblem.capabilityUnsupported,
          );
        }
        return DeviceRequestTargetResult.found(target);
      }
      // Устройство могло быть известно раньше и просто закрыть все окна.
      final known =
          kDeviceCache.containsKey(key) ||
          kClientSessions.list().any(
            (session) => ClientSessionRegistry.deviceKeyOf(session) == key,
          );
      return DeviceRequestTargetResult.failure(
        known
            ? DeviceRequestProblem.deviceOffline
            : DeviceRequestProblem.deviceNotFound,
      );
    }
    final hint = query.deviceHint?.trim().toLowerCase() ?? '';
    final filtered = hint.isEmpty
        ? targets
        : [
            for (final target in targets)
              if (target.deviceKey.toLowerCase().contains(hint) ||
                  target.deviceName.toLowerCase().contains(hint))
                target,
          ];
    for (final target in filtered) {
      if (target.supports(query.capability)) {
        return DeviceRequestTargetResult.found(target);
      }
    }
    if (filtered.isNotEmpty) {
      return const DeviceRequestTargetResult.failure(
        DeviceRequestProblem.capabilityUnsupported,
      );
    }
    return const DeviceRequestTargetResult.failure(
      DeviceRequestProblem.noCapableDevice,
    );
  }

  /// Живые устройства без досок состояния.
  ///
  /// Монитор только читает и не может подтвердить запрос, поэтому адресатом
  /// он не становится. Порядок ставит основное устройство и текущее внимание
  /// вперёд: запрос без явного адресата должен попасть туда, где пользователь
  /// действительно работает.
  List<DeviceRequestTarget> kLiveDeviceRequestTargets() {
    final at = kClientSessions.now;
    final preferred =
        kClientSessions.controlDeviceKey ??
        kClientSessions.attentionDeviceKeyAt(at);
    final byKey = <String, DeviceRequestTarget>{};
    for (final session in kClientSessions.list()) {
      if (session.isMonitor || session.isExpiredAt(at)) continue;
      final key = ClientSessionRegistry.deviceKeyOf(session);
      if (key.isEmpty) continue;
      final existing = byKey[key];
      final capabilities =
          kDeviceRequestCapabilitiesFor(key) ?? session.capabilities;
      final trusted = kIsDeviceTrustedNow(session, key);
      byKey[key] = DeviceRequestTarget(
        deviceKey: key,
        deviceName: kDeviceNameFor(session),
        // Манифест одного окна не должен скрывать возможность соседнего:
        // effectiveCapabilitiesOfDevice уже объединяет живые экраны.
        capabilities: capabilities ?? existing?.capabilities,
        trusted: trusted || (existing?.trusted ?? false),
        // Trusted — это сопряжение, а не право на опасные действия. Второй
        // флаг читает сохранённую политику устройства; без него код,
        // сопряжённый по коду, получил бы destructive-запрос с политикой safe.
        mayApproveDestructive:
            kApprovalPolicyFor(session).allowsDestructiveApprovals ||
            (existing?.mayApproveDestructive ?? false),
      );
    }
    return [...byKey.values]..sort((a, b) {
      final aPreferred = a.deviceKey == preferred ? 0 : 1;
      final bPreferred = b.deviceKey == preferred ? 0 : 1;
      if (aPreferred != bPreferred) return aPreferred - bPreferred;
      return a.deviceName.compareTo(b.deviceName);
    });
  }

  /// Доверие конкретного представления или записи устройства.
  bool kIsDeviceTrustedNow(ClientSession session, String deviceKey) =>
      session.trusted || (kDeviceCache[deviceKey]?.trusted ?? false);

  /// Возможности живых экранов устройства без досок состояния.
  ///
  /// Монитор не может подтвердить запрос, поэтому его `diffView` не должен
  /// делать устройство адресатом: иначе карточка пришла бы телефону, который
  /// эту поверхность не показывает. `combine` сохраняет прежний OR по окнам и
  /// возвращает `null`, если манифеста не было ни у одного экрана.
  DeviceCapabilities? kDeviceRequestCapabilitiesFor(String deviceKey) {
    final at = kClientSessions.now;
    final manifests = <DeviceCapabilities?>[];
    for (final session in kClientSessions.list()) {
      if (session.isMonitor || session.isExpiredAt(at)) continue;
      if (ClientSessionRegistry.deviceKeyOf(session) != deviceKey) continue;
      manifests.add(session.capabilities);
    }
    return DeviceCapabilities.combine(manifests);
  }

  /// Ограничивает срок запроса разумным окном.
  Duration? kDeviceRequestTtl(Object? raw) {
    if (raw is! num || !raw.isFinite || raw <= 0) return null;
    return Duration(milliseconds: raw.toInt());
  }

  /// JSON-объект из тела запроса.
  Map<String, Object?> kDeviceRequestMap(Object? raw) {
    if (raw is! Map) return const {};
    return {
      for (final entry in raw.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }

  /// Загружает реестр устройств в память при старте.
  ///
  /// Ошибка базы не мешает поднять API: присутствие и сессии остаются
  /// рабочими, а имя устройства будет браться из заголовка клиента.
  Future<void> kLoadDevices() async {
    final store = clientDevices;
    if (store != null) {
      try {
        final devices = await store.list();
        kDeviceCache
          ..clear()
          ..addEntries(devices.map((device) => MapEntry(device.id, device)));
      } on Object catch (error) {
        AppLog.root.warning('cannot load client devices', error);
      }
      // Настройка доверия читается отдельно от списка: ошибка списка не должна
      // оставлять забор выключенным, иначе сервер молча принимал бы
      // несопряжённые рукопожатия.
      await kRefreshTrustState();
    }
    // Push-настройки грузятся независимо от реестра устройств: у них своя
    // таблица, и узкая сборка без реестра всё равно должна отдавать снимок.
    final pushStore = devicePush;
    if (pushStore == null) return;
    try {
      final registrations = await pushStore.list();
      kDevicePushCache
        ..clear()
        ..addEntries(
          registrations.map((item) => MapEntry(item.deviceId, item)),
        );
    } on Object catch (error) {
      AppLog.root.warning('cannot load device push settings', error);
    }
  }

  /// Перечитывает настройку доверия и наличие сопряжённых устройств.
  ///
  /// Ошибка хранилища не должна ронять API: остаётся последнее известное
  /// значение, а доверие в худшем случае не включается.
  Future<void> kRefreshTrustState() async {
    final store = clientDevices;
    if (store == null) {
      kTrustRequired = false;
      kTrustRevision = 0;
      kHasTrustedDevices = false;
      return;
    }
    try {
      final config = await store.trustConfig();
      kTrustRequired = config.required;
      kTrustRevision = config.revision;
      kRecoveryKeySet = config.recoveryKeySet;
      kHasTrustedDevices = await store.hasTrustedDevices();
    } on Object catch (error) {
      AppLog.root.warning('cannot read device trust settings', error);
    }
  }

  /// Сохраняет последнюю активность живых сессий перед остановкой сервера.
  ///
  /// Сессии живут в памяти, поэтому без этого шага после штатного перезапуска
  /// «последняя активность» устройства осталась бы на времени рукопожатия.
  Future<void> kFlushDeviceActivity() async {
    final store = clientDevices;
    if (store == null) return;
    for (final session in kClientSessions.list()) {
      try {
        await store.touch(
          ClientSessionRegistry.deviceKeyOf(session),
          session.lastSeenAt,
        );
      } on Object catch (error) {
        AppLog.root.fine('cannot persist device activity: $error');
      }
    }
  }

  /// Записывает устройство из заголовков рукопожатия в кэш и хранилище.
  ///
  /// [capabilities] сохраняется последним известным манифестом: адресный push
  /// должен знать возможности устройства и тогда, когда живой сессии уже нет.
  /// [capabilitiesRevision] не даёт запоздавшему рукопожатию откатить
  /// обновление, которое клиент успел прислать отдельным запросом.
  Future<ClientDevice?> kRecordDevice(
    ClientSessionInfo info, {
    DeviceCapabilities? capabilities,
    int? capabilitiesRevision,
  }) async {
    final store = clientDevices;
    if (store == null) return null;
    final key = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    if (key.isEmpty) return null;
    try {
      final device = await store.recordSeen(
        id: key,
        name: info.name,
        platform: info.platform,
        app: info.app,
        appVersion: info.version,
        lastSeenAt: kClientSessions.now,
        capabilities: capabilities,
        capabilitiesRevision: capabilitiesRevision,
      );
      kDeviceCache[device.id] = device;
      return device;
    } on Object catch (error) {
      AppLog.root.warning('cannot record client device', error);
      return null;
    }
  }

  /// Манифест возможностей сессии, к которой относится запрос.
  ///
  /// `null` — запрос без сессии, неизвестная сессия или старый клиент. Тогда
  /// сохраняется прежнее поведение: полный diff и все действия.
  DeviceCapabilities? kRequestCapabilities(HttpRequest request) {
    final sessionId = request.headers.value(ApiKernel.kClientSessionHeader);
    if (sessionId == null || sessionId.isEmpty) return null;
    return kClientSessions.byId(sessionId)?.capabilities;
  }

  /// Политика подтверждений устройства текущего запроса.
  ///
  /// Читается из реестра, а не из `trusted`: ключ устройства означает
  /// сопряжение, а не разрешение на опасные действия. Без реестра (встроенная
  /// или узкая конфигурация) сохраняется прежнее поведение: безопасные
  /// действия доступны, destructive — доверенному представлению.
  DeviceApprovalPolicy kApprovalPolicyFor(ClientSession? session) {
    if (clientDevices == null) {
      return (session?.trusted ?? false)
          ? DeviceApprovalPolicy.destructive
          : DeviceApprovalPolicy.safe;
    }
    if (session == null) return DeviceApprovalPolicy.none;
    return kDeviceCache[ClientSessionRegistry.deviceKeyOf(session)]
            ?.approvalPolicy ??
        DeviceApprovalPolicy.none;
  }

  /// Политика подтверждений, применимая к карточке в этом запросе.
  DeviceApprovalPolicy kRequestApprovalPolicy(HttpRequest request) =>
      kApprovalPolicyFor(kRequestSession(request));

  /// Имя устройства для снимка присутствия.
  String kDeviceNameFor(ClientSession session) {
    final device = kDeviceCache[ClientSessionRegistry.deviceKeyOf(session)];
    if (device != null && device.name.isNotEmpty) return device.name;
    if (session.clientName.isNotEmpty) return session.clientName;
    return ClientDevice.fallbackName(
      app: session.clientApp,
      platform: session.clientPlatform,
    );
  }

  /// Снимок реестра устройств: persistent-записи вместе с живыми сессиями.
  ///
  /// Устройство без сессий остаётся в списке с сохранённой последней
  /// активностью. Устройство в сети берёт максимум из записи и живых сессий:
  /// база обновляется не на каждый heartbeat, а присутствие знает точное время.
  List<Map<String, Object?>> kClientDevicesJson({
    required String? currentSessionId,
  }) {
    final now = kClientSessions.now;
    final sessions = kClientSessions.list();
    final byDevice = <String, List<ClientSession>>{};
    for (final session in sessions) {
      byDevice
          .putIfAbsent(ClientSessionRegistry.deviceKeyOf(session), () => [])
          .add(session);
    }
    final keys = {
      ...kDeviceCache.keys,
      ...byDevice.keys,
      ...kDevicePushCache.keys,
    };
    final items = [
      for (final key in keys)
        kClientDeviceJson(
          key: key,
          cached: kDeviceCache[key],
          sessions: byDevice[key] ?? const [],
          currentSessionId: currentSessionId,
          now: now,
        ),
    ];
    return [...items]..sort((a, b) {
      final byOnline = (b['online'] == true ? 1 : 0).compareTo(
        a['online'] == true ? 1 : 0,
      );
      if (byOnline != 0) return byOnline;
      final left = a['lastSeenAt'];
      final right = b['lastSeenAt'];
      if (left is String && right is String) {
        final bySeen = right.compareTo(left);
        if (bySeen != 0) return bySeen;
      }
      return '${a['name']}'.compareTo('${b['name']}');
    });
  }

  Map<String, Object?> kClientDeviceJson({
    required String key,
    required ClientDevice? cached,
    required List<ClientSession> sessions,
    required String? currentSessionId,
    required DateTime now,
  }) {
    final firstSession = sessions.isEmpty ? null : sessions.first;
    final platform = cached?.platform.isNotEmpty == true
        ? cached!.platform
        : firstSession?.clientPlatform ?? '';
    final app = cached?.app.isNotEmpty == true
        ? cached!.app
        : firstSession?.clientApp ?? '';
    final version = cached?.appVersion.isNotEmpty == true
        ? cached!.appVersion
        : firstSession?.clientVersion ?? '';
    final fallbackName = ClientDevice.fallbackName(
      app: app,
      platform: platform,
    );
    final sessionName = firstSession?.clientName ?? '';
    final name = switch (cached?.name) {
      final value? when value.isNotEmpty => value,
      _ when sessionName.isNotEmpty => sessionName,
      _ => fallbackName,
    };
    // Устройство, известное только по push-настройкам, не должно выглядеть
    // «только что активным»: время активности — когда их заводили, иначе
    // запись из чужого запроса всплывала бы вверху списка как живая.
    final push = kDevicePushCache[key];
    var lastSeenAt =
        cached?.lastSeenAt ?? firstSession?.createdAt ?? push?.updatedAt ?? now;
    var firstSeenAt =
        cached?.firstSeenAt ??
        firstSession?.createdAt ??
        push?.updatedAt ??
        now;
    for (final session in sessions) {
      if (session.lastSeenAt.isAfter(lastSeenAt)) {
        lastSeenAt = session.lastSeenAt;
      }
      if (session.createdAt.isBefore(firstSeenAt)) {
        firstSeenAt = session.createdAt;
      }
    }
    // Для устройства булевы возможности объединяются по живым сессиям, а
    // предел payload берётся минимальным из положительных. Сохранённая запись
    // остаётся запасным вариантом для устройства без сессий.
    final capabilities =
        kClientSessions.effectiveCapabilitiesOfDevice(key) ??
        cached?.capabilities;
    final liveRevision = kClientSessions.capabilitiesRevisionOfDevice(key);
    final capabilitiesRevision =
        liveRevision > (cached?.capabilitiesRevision ?? 0)
        ? liveRevision
        : cached?.capabilitiesRevision ?? 0;
    return {
      'id': key,
      'name': name,
      'platform': platform,
      'app': app,
      'version': version,
      'firstSeenAt': firstSeenAt.toUtc().toIso8601String(),
      'lastSeenAt': lastSeenAt.toUtc().toIso8601String(),
      'capabilities': capabilities?.toJson(),
      'capabilitiesRevision': capabilitiesRevision,
      // Серверная политика подтверждений. Старый клиент поле игнорирует, а
      // новый показывает «все / безопасные / недоступны».
      'approvalPolicy':
          (cached?.approvalPolicy ?? DeviceApprovalPolicy.none).wireName,
      'approvalPolicyRevision': cached?.approvalPolicyRevision ?? 0,
      'online': sessions.any((session) => !session.isExpiredAt(now)),
      'sessionCount': sessions.length,
      'current': sessions.any((session) => session.id == currentSessionId),
      // Ручной выбор основного устройства. У офлайн-записи всегда false:
      // сервер сбрасывает выбор, когда живой экран исчезает.
      'control': kClientSessions.isControlDevice(key),
      // Доверие — свойство устройства, а не конкретного окна. Живая сессия
      // может нести ещё не обновлённый признак, поэтому опираемся на запись.
      'trusted': cached?.trusted ?? false,
      'trustedAt': cached?.trustedAt?.toUtc().toIso8601String(),
      // null — push-настройки устройства ещё не заводились. Клиент тогда не
      // показывает политику и не притворяется, что токен есть.
      'push': kDevicePushJson(push),
    };
  }

  /// Снимок адресных push-настроек устройства без самого токена.
  Map<String, Object?>? kDevicePushJson(DevicePushRegistration? registration) {
    if (registration == null) return null;
    return {
      'policy': registration.policy.wireName,
      'hasToken': registration.hasToken,
      'revision': registration.revision,
      'platform': registration.platform,
      'tokenUpdatedAt': registration.tokenUpdatedAt?.toUtc().toIso8601String(),
      'revokedAt': registration.revokedAt?.toUtc().toIso8601String(),
      'quietHours': {
        'enabled': registration.quietHours.enabled,
        'startMinutes': registration.quietHours.startMinutes,
        'endMinutes': registration.quietHours.endMinutes,
        'utcOffsetMinutes': registration.quietHours.utcOffsetMinutes,
      },
    };
  }

  Map<String, Object?> kClientSessionJson(
    ClientSession session, {
    required bool current,
    required DateTime now,
    required String? attentionDeviceKey,
  }) {
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    return {
      // Короткий fingerprint вместо сырого id: список нужен для группировки и
      // подписи, а не для продолжения сессии.
      'id': ApiAccessLog.fingerprint(session.id),
      'deviceId': session.deviceId,
      'clientId': session.clientId,
      'clientApp': session.clientApp,
      'clientPackage': session.clientPackage,
      'clientVersion': session.clientVersion,
      'clientBuild': session.clientBuild,
      'clientPlatform': session.clientPlatform,
      // Имя устройства, если пользователь его задал или клиент прислал
      // подсказку. Пустая строка — старый сервер/клиент: интерфейс соберёт
      // подпись из приложения и платформы, как раньше.
      'deviceName': kDeviceNameFor(session),
      // Режим представления. Старый клиент поле игнорирует, а новый по нему
      // отличает доску состояния от обычного экрана в списке устройств.
      'mode': session.mode.name,
      'createdAt': session.createdAt.toUtc().toIso8601String(),
      'lastSeenAt': session.lastSeenAt.toUtc().toIso8601String(),
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      'focused': session.focused,
      'visibility': session.visibility,
      'lastInteractionAt': session.lastInteractionAt?.toUtc().toIso8601String(),
      // null — старый клиент без манифеста. Интерфейс тогда ведёт себя как
      // раньше и не скрывает действия, которых на самом деле не знает.
      'capabilities': session.capabilities?.toJson(),
      'capabilitiesRevision': session.capabilitiesRevision,
      // Политика устройства, а не окна: право подтверждать принадлежит
      // установке и не зависит от того, какая вкладка сейчас открыта.
      'approvalPolicy':
          (kDeviceCache[deviceKey]?.approvalPolicy ?? DeviceApprovalPolicy.none)
              .wireName,
      'approvalPolicyRevision':
          kDeviceCache[deviceKey]?.approvalPolicyRevision ?? 0,
      'activeChatId': session.activeChatId,
      'activeChatAtEnd': session.activeChatAtEnd,
      // Рабочая область экрана: набор открытых чатов и активный раздел.
      // Старый сервер этих полей не присылал, а старый клиент их игнорирует.
      'openChatIds': (session.workspaceChatIds.toList()..sort()),
      'activeArea': session.activeArea,
      'activeProjectId': session.activeProjectId,
      // Режим наблюдения: источник отдаётся коротким fingerprint, как и id
      // сессий. Следящий экран по этому полю открывает тот же чат и скрывает
      // ввод; сервер отдельно отклоняет его изменения.
      'followSession': session.followSessionId == null
          ? null
          : ApiAccessLog.fingerprint(session.followSessionId!),
      // Позиция внимания источника, а не его курсор прочтения. null — у конца
      // ленты или позиция ещё не публиковалась.
      'lastVisibleSeq': session.lastVisibleSeq,
      // Именно экран, а не всё устройство: фоновое окно того же клиента не
      // должно выглядеть как «пользователь здесь» и глушить уведомления.
      'active': session.isPresentAt(now, kClientSessions.activeTimeout),
      'attention': deviceKey == attentionDeviceKey,
      // Ручной выбор пользователя: устройство основное для уведомлений и
      // продолжения работы. Это не признак авторизации и не замена доверию.
      'control': kClientSessions.isControlDevice(deviceKey),
      // Признак конкретного представления: после сопряжения он появляется у
      // всех окон устройства, после отзыва — сессии закрываются.
      'trusted': session.trusted,
      'presenceRevision': session.presenceRevision,
      'online': !session.isExpiredAt(now),
      'current': current,
    };
  }

  /// Подпись действия для текущего HTTP-запроса.
  ///
  /// Источник — сессия рукопожатия, а не тело запроса: клиент не должен
  /// выбирать, с какого устройства он выглядит. Запрос без сессии получает
  /// пользовательский origin без устройства: встроенный режим не различает
  /// экраны, а боевой демон с обязательной сессией такого запроса не пустит.
  ActionOrigin kActionOrigin(HttpRequest request) {
    final session = kRequestSession(request);
    if (session == null) {
      return ActionOrigin(actor: ActionActor.user, at: DateTime.now().toUtc());
    }
    return ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: ApiAccessLog.fingerprint(session.id),
      deviceKey: ClientSessionRegistry.deviceKeyOf(session),
      clientId: session.clientId,
      deviceName: kDeviceNameFor(session),
      at: DateTime.now().toUtc(),
    );
  }
}
