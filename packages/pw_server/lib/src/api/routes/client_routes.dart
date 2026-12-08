import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/support/attention_support.dart';
import 'package:pw_server/src/api/support/chat_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';
import 'package:pw_server/src/api/support/run_control_support.dart';

/// Сессии клиентов: проверка демона, рукопожатие, присутствие и подписки.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class ClientRoutes {
  ClientRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Проверка живого демона и токена без создания клиентской сессии.
  ///
  /// Нужна локальному GUI: discovery-файл подтверждает только адрес, а
  /// настоящий запрос к API без сессии получает `400 session_required`.
  /// Создавать сессию ради проверки и сразу удалять её — лишние события
  /// присутствия для остальных окон.
  Future<void> probe(HttpRequest request) {
    kernel.kJson(request.response, HttpStatus.ok, {
      'ok': true,
      'protocol': ApiKernel.clientProtocol,
      'instanceId': kernel.instanceId,
      // Новый сервер продолжает SSE по `Last-Event-ID`, а не только
      // перечитывает снимки. Старый клиент поле игнорирует.
      'supportsSseReplay': true,
      'supportsUndo': kernel.kSupportsUndo,
      'supportsRunControl': kernel.kSupportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      'supportsMonitor': true,
    });
    return Future<void>.value();
  }

  /// Рукопожатие: сервер сам выдаёт сессию, клиент её только сохраняет.
  ///
  /// `previousSessionId` и `previousSessionSecret` — подсказка для
  /// непрерывности после reload, а не доказательство. Без секрета, выданного
  /// этой же сессии, id не переиспользуется: список сессий не должен
  /// позволять одному окну «усыновить» другое.
  Future<void> handshake(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final protocol = body['protocol'] is num
        ? (body['protocol'] as num).toInt()
        : ApiKernel.clientProtocol;
    if (protocol != ApiKernel.clientProtocol) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'unsupported_protocol',
        'unsupported client protocol',
      );
    }
    final previous = body['previousSessionId'] is String
        ? body['previousSessionId'] as String
        : null;
    final previousSecret = body['previousSessionSecret'] is String
        ? body['previousSessionSecret'] as String
        : null;
    final info = kernel.kClientInfo(request);
    // Манифест необязателен: старый клиент поля не присылает, и сервер
    // сохраняет для него прежнее поведение. Явно присланный объект читается
    // строго, поэтому опечатка не расширяет возможности устройства.
    final capabilities = DeviceCapabilities.fromJson(body['capabilities']);
    // Ревизия необязательна вместе с манифестом. Старый клиент её не
    // присылает, а без манифеста номер не имеет смысла.
    final capabilitiesRevision = kernel.kNonNegativeInt(
      body['capabilitiesRevision'],
    );
    // Режим необязателен: старый клиент его не присылает и остаётся обычным
    // экраном. Неизвестное значение тоже считается обычным, чтобы опечатка не
    // превращала рабочую область в монитор без ввода.
    final mode = ClientSessionMode.parse(body['mode']);
    // Доверие проверяется до записи устройства: отклонённое рукопожатие не
    // должно выглядеть в реестре как успешное подключение. Требование
    // действует для всех интерфейсов, включая loopback: неявных исключений
    // нет. Если все ключи потеряны, доступ открывает только одноразовый ключ
    // восстановления.
    final deviceKey = info.clientId.isNotEmpty ? info.clientId : info.deviceId;
    final deviceToken = body['deviceToken'];
    final store = kernel.clientDevices;
    var trusted = false;
    if (store != null &&
        deviceKey.isNotEmpty &&
        deviceToken is String &&
        deviceToken.isNotEmpty) {
      try {
        trusted = await store.verifyTrust(
          deviceKey,
          kernel.kDeviceCredentialHash(deviceToken),
        );
      } on Object catch (error, stackTrace) {
        // Сбой хранилища — не отказ ключу: клиент по `device_not_trusted`
        // стирает сохранённый секрет, и временная ошибка базы стоила бы
        // повторного сопряжения. Отдельный код оставляет ключ на месте.
        AppLog.root.warning('cannot verify device credential', error);
        Error.throwWithStackTrace(
          const AgentApiException(
            HttpStatus.serviceUnavailable,
            'device_store_unavailable',
            'cannot verify the device credential',
          ),
          stackTrace,
        );
      }
    }
    if (kernel.kTrustRequired && !trusted) {
      // Если доверенных устройств не осталось, пускать некуда и некого:
      // клиент по этому коду показывает, что доступ открывает только ключ
      // восстановления, вместо невнятного «устройство не сопряжено».
      if (!kernel.kHasTrustedDevices) {
        throw const AgentApiException(
          HttpStatus.forbidden,
          'device_trust_degraded',
          'no trusted device is left; open access with a recovery key',
        );
      }
      throw const AgentApiException(
        HttpStatus.forbidden,
        'device_not_trusted',
        'this device is not paired with the agent',
      );
    }
    // Устройство записывается до создания сессии: событие присутствия уже
    // должно нести сохранённое имя, иначе первое подключение показывало бы
    // подпись без имени до следующего heartbeat.
    final device = await kernel.kRecordDevice(
      info,
      capabilities: capabilities,
      capabilitiesRevision: capabilitiesRevision,
    );
    // Манифест сессии — описание конкретного окна, поэтому авторитетен
    // присланный набор, а не сохранённый в реестре. Ревизия продолжает общий
    // номер устройства: после перезапуска клиент начинает нумерацию с нуля,
    // и без подъёма до сохранённого его следующее обновление выглядело бы
    // устаревшим.
    final deviceRevision = device?.capabilitiesRevision ?? 0;
    final effectiveRevision = capabilities == null
        ? null
        : max(capabilitiesRevision ?? 0, deviceRevision);
    final session = kernel.kClientSessions.handshake(
      info: info,
      capabilities: capabilities,
      capabilitiesRevision: effectiveRevision,
      previousSessionId: previous,
      previousSessionSecret: previousSecret,
      trusted: trusted,
      mode: mode,
    );
    kernel.kJson(request.response, HttpStatus.ok, {
      'sessionId': session.id,
      // Секрет продолжения не попадает в список сессий: клиент хранит его
      // рядом с sessionId и присылает только в рукопожатии.
      'resumeSecret': session.resumeSecret,
      'instanceId': kernel.instanceId,
      'deviceId': session.deviceId,
      'clientId': session.clientId,
      'deviceName': device?.name ?? session.clientName,
      'protocol': ApiKernel.clientProtocol,
      // Эхо режима: клиент проверяет, что сервер понял `monitor`, а не
      // оставил страницу обычным экраном с правом записи.
      'mode': session.mode.name,
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      'heartbeatIntervalMs':
          kernel.kClientSessions.heartbeatInterval.inMilliseconds,
      // Клиент продолжает нумерацию присутствия с этого значения. Без него
      // reload начинал бы ревизии заново, и сервер отклонял бы новые
      // обновления как устаревшие.
      'presenceRevision': session.presenceRevision,
      // Клиент продолжает нумерацию манифеста с этого значения: reload не
      // должен начинать ревизии заново и получать отказ как устаревший.
      'capabilitiesRevision': session.capabilitiesRevision,
      // Новый сервер принимает обновление манифеста без рукопожатия.
      'supportsCapabilitiesUpdate': true,
      // Новый сервер хранит отдельную политику подтверждений устройства.
      // Старый клиент поле просто не читает.
      'supportsApprovalPolicy': true,
      // Политика конкретного устройства: не выводится из `trusted` и
      // управляется отдельным маршрутом.
      'approvalPolicy': device?.approvalPolicy.wireName ?? 'none',
      'approvalPolicyRevision': device?.approvalPolicyRevision ?? 0,
      // Новый сервер умеет ручной выбор основного устройства. Старый клиент
      // просто не показывает действие, если поля нет.
      'supportsControl': true,
      'controlDeviceKey': kernel.kClientSessions.controlDeviceKey,
      // Новый сервер умеет транзакцию handoff. Старый клиент просто не
      // показывает действие, если поля нет.
      'supportsHandoff': true,
      // Новый сервер умеет переносить рабочую область, а не один чат.
      'supportsWorkspace': true,
      // Новый сервер умеет режим слежения вторым экраном.
      'supportsFollow': true,
      // Новый сервер умеет доску состояния без присутствия и права записи.
      'supportsMonitor': true,
      // Новый сервер умеет открыть окно «Добавить с телефона».
      'supportsCompanionUpload': true,
      // Новый сервер умеет открыть один чат на неавторизованном устройстве.
      'supportsGuestHandoff': true,
      // Новый сервер продолжает SSE по `Last-Event-ID` и сообщает об этом
      // заголовком `x-sse-replay`.
      'supportsSseReplay': true,
      'supportsUndo': kernel.kSupportsUndo,
      'supportsRunControl': kernel.kSupportsRunControl,
      // Новый сервер умеет адресный запрос агента к конкретному устройству.
      // Старый клиент поле не читает и карточку не показывает.
      'supportsDeviceRequests': true,
      // Новый сервер умеет боковые ветки от сообщения. Старый клиент просто
      // не показывает действие, если поля нет.
      'supportsSideChats': kernel.kSupportsSideChats,
      // Новый сервер умеет переносить чат на другой Host вместе с папкой.
      'supportsHostHandoff': kernel.kSupportsHostHandoff,
      // Эхо принятого манифеста. Новый клиент уже знает свои возможности, но
      // ответ позволяет отличить сервер, который понял поле, от старого.
      'capabilities': session.capabilities?.toJson(),
      // Доверие конкретного представления и общая настройка. Клиент по ним
      // решает, показывать ли «сопряжено» и предлагать ли ввод кода.
      'trusted': session.trusted,
      'trustRequired': kernel.kTrustRequired,
      'trustRevision': kernel.kTrustRevision,
      'trustDegraded': kernel.kTrustRequired && !kernel.kHasTrustedDevices,
      'recoveryKeySet': kernel.kRecoveryKeySet,
      // Сопряжено ли это представление: клиент потерял ключ — значит, нет,
      // даже если на агенте запись устройства ещё доверенная. По этому полю
      // интерфейс показывает «устройство сопряжено» и предлагает самопарение.
      'devicePaired': session.trusted,
      'canPairCurrentDevice': kernel.kCanPairSession(session),
    });
  }

  /// Heartbeat и необязательное присутствие: фокус и открытый чат.
  Future<void> heartbeat(HttpRequest request) async {
    final sessionId = request.headers.value(ApiKernel.kClientSessionHeader);
    if (sessionId == null || sessionId.isEmpty) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    final body = await kernel.kBody(request);
    // Браузер присылает closing из pagehide. Это не мгновенное удаление:
    // сессия закроется через closeGrace, если reload не успеет вернуться.
    if (body['closing'] == true) {
      final closing = kernel.kClientSessions.markClosing(sessionId);
      if (closing == null) {
        throw const AgentApiException(
          HttpStatus.gone,
          'session_expired',
          'session is unknown or expired',
        );
      }
      kernel.kJson(request.response, HttpStatus.ok, {
        'expiresAt': closing.expiresAt.toUtc().toIso8601String(),
      });
      return;
    }
    final hasActiveChatId = body.containsKey('activeChatId');
    final focused = body['focused'];
    final revision = body['presenceRevision'];
    // Неизвестное значение не должно сделать устройство навсегда неактивным:
    // считаем его отсутствующим и сохраняем прежнее поведение по `focused`.
    final rawVisibility = body['visibility'];
    final visibility = switch (rawVisibility) {
      'foreground' || 'background' || 'locked' => rawVisibility as String,
      _ => null,
    };
    final hasVisibility = visibility != null;
    // Клиент присылает возраст последнего взаимодействия, а не абсолютное
    // время: часы устройства и сервера могут расходиться. Сервер переводит
    // возраст в свою отметку.
    final idleMs = body['idleMs'];
    final hasInteraction = idleMs is num && idleMs.isFinite && idleMs >= 0;
    DateTime? lastInteractionAt;
    if (hasInteraction) {
      // Ограничение защищает от абсурдного значения в теле и переполнения
      // Duration: для решения «активно или нет» достаточно суток.
      final idle = idleMs
          .toDouble()
          .clamp(0.0, const Duration(days: 1).inMilliseconds.toDouble())
          .toInt();
      lastInteractionAt = kernel.kClientSessions.now.subtract(
        Duration(milliseconds: idle),
      );
    }
    final atEnd = body['activeChatAtEnd'];
    // Рабочая область необязательна: старый клиент присылает только
    // activeChatId, и для него остаётся прежнее поведение. Список читается
    // строго: неверный тип не должен сбрасывать уже принятый набор.
    final rawOpenChatIds = body['openChatIds'];
    final hasOpenChatIds = rawOpenChatIds is List;
    final openChatIds = <String>{};
    if (hasOpenChatIds) {
      for (final item in rawOpenChatIds) {
        if (item is String && item.isNotEmpty) openChatIds.add(item);
      }
    }
    final activeArea = ClientWorkspaceArea.parse(body['activeArea']);
    final hasActiveArea = activeArea != null;
    final hasActiveProject = body.containsKey('activeProjectId');
    final activeProjectId = body['activeProjectId'];
    // Follow — короткий fingerprint источника. Явный null выключает режим
    // наблюдения, отсутствие поля сохраняет прежнее значение.
    final hasFollowSession = body.containsKey('followSession');
    final followSession = body['followSession'];
    // Верхнее видимое сообщение источника. Явный null означает «у конца
    // ленты»; отсутствие поля не затирает уже опубликованную позицию.
    final hasVisibleSeq = body.containsKey('lastVisibleSeq');
    final rawVisibleSeq = body['lastVisibleSeq'];
    final lastVisibleSeq =
        rawVisibleSeq is num && rawVisibleSeq.isFinite && rawVisibleSeq >= 0
        ? rawVisibleSeq.toInt()
        : null;
    final session = kernel.kClientSessions.updatePresence(
      sessionId,
      focused: focused is bool ? focused : null,
      activeChatId: hasActiveChatId && body['activeChatId'] is String
          ? body['activeChatId'] as String
          : null,
      activeChatIdSpecified: hasActiveChatId,
      visibility: visibility,
      visibilitySpecified: hasVisibility,
      lastInteractionAt: lastInteractionAt,
      interactionSpecified: hasInteraction,
      activeChatAtEnd: atEnd is bool ? atEnd : null,
      openChatIds: hasOpenChatIds ? openChatIds : null,
      openChatIdsSpecified: hasOpenChatIds,
      activeArea: activeArea?.name,
      activeAreaSpecified: hasActiveArea,
      activeProjectId: activeProjectId is String && activeProjectId.isNotEmpty
          ? activeProjectId
          : null,
      activeProjectIdSpecified: hasActiveProject,
      followSession: followSession is String && followSession.isNotEmpty
          ? followSession
          : null,
      followSessionSpecified: hasFollowSession,
      lastVisibleSeq: lastVisibleSeq,
      lastVisibleSeqSpecified: hasVisibleSeq,
      revision: revision is num && revision.isFinite ? revision.toInt() : null,
    );
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    kernel.kJson(request.response, HttpStatus.ok, {
      'expiresAt': session.expiresAt.toUtc().toIso8601String(),
      // Принятая ревизия. Если клиент отстал (сессию делит другая вкладка),
      // его снимок отклонён как устаревший, и по этому значению он догоняет
      // сервер, а не остаётся незамеченным до перезагрузки.
      'presenceRevision': session.presenceRevision,
    });
  }

  /// Обновляет манифест возможностей без нового рукопожатия.
  ///
  /// Манифест применяется к сессии по её собственной ревизии: у каждого окна
  /// свой номер, и запоздавший запрос этого окна не возвращает отозванную
  /// камеру или кнопки. Общий номер устройства ведёт реестр: сохранённый
  /// манифест меняется только более высокой ревизией и переживает окна без
  /// сессий. Ответ всегда несёт состояние сессии, а номер поднят до
  /// сохранённого, чтобы следующие обновления окна не оказались устаревшими.
  Future<void> updateCapabilities(HttpRequest request) async {
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'session_required',
        'client session is required',
      );
    }
    final body = await kernel.kBody(request);
    final revision = kernel.kNonNegativeInt(body['capabilitiesRevision']);
    if (revision == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_capabilities_revision',
        'capabilitiesRevision must be a non-negative integer',
      );
    }
    final capabilities = DeviceCapabilities.fromJson(body['capabilities']);
    if (capabilities == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_capabilities',
        'capabilities must be an object',
      );
    }
    final deviceKey = ClientSessionRegistry.deviceKeyOf(session);
    // Ревизия сессии монотонна для этого окна. Ревизия устройства в реестре
    // не должна отклонять манифест отставшего окна: иначе вторая вкладка
    // навсегда теряла бы свои изменения после обновления первой.
    var changed =
        kernel.kClientSessions.updateCapabilities(
          session.id,
          capabilities,
          revision,
        ) ??
        false;
    if (changed) {
      // Сначала сохраняем манифест, потом рассылаем снимок: иначе соседнее
      // окно успело бы прочитать событие со старой записью реестра.
      await _persistSessionCapabilities(session);
    }
    // Реестр мог уйти вперёд отдельным запросом соседнего окна. Поднимаем
    // номер сессии до сохранённого, не подменяя её манифест: следующее
    // обновление этого окна тогда сохранится, а не будет отброшено как
    // устаревшее.
    final significantRevision =
        kernel.kDeviceCache[deviceKey]?.capabilitiesRevision ?? 0;
    if (significantRevision > session.capabilitiesRevision) {
      changed =
          (kernel.kClientSessions.updateCapabilities(
                session.id,
                session.capabilities ?? capabilities,
                significantRevision,
              ) ??
              false) ||
          changed;
    }
    if (changed) kernel.kClientSessions.notifyChanged();
    kernel.kJson(request.response, HttpStatus.ok, {
      'accepted': changed,
      'capabilitiesRevision': session.capabilitiesRevision,
      'capabilities': session.capabilities?.toJson(),
    });
  }

  /// Сохраняет принятый манифест сессии в реестр устройств.
  ///
  /// Ошибка хранилища не отменяет обновление в памяти: сессия уже работает с
  /// новым набором, а адресный push сохранит его при следующем рукопожатии.
  Future<void> _persistSessionCapabilities(ClientSession session) async {
    final store = kernel.clientDevices;
    final capabilities = session.capabilities;
    if (store == null || capabilities == null) return;
    final key = ClientSessionRegistry.deviceKeyOf(session);
    if (key.isEmpty) return;
    try {
      final device = await store.updateCapabilities(
        id: key,
        capabilities: capabilities,
        revision: session.capabilitiesRevision,
        at: session.lastSeenAt,
      );
      if (device != null) kernel.kDeviceCache[device.id] = device;
    } on Object catch (error) {
      AppLog.root.warning('cannot persist device capabilities', error);
    }
  }

  Future<void> deleteSession(HttpRequest request) {
    final sessionId = request.headers.value(ApiKernel.kClientSessionHeader);
    if (sessionId != null && sessionId.isNotEmpty) {
      kernel.kClientSessions.remove(sessionId);
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Убирает другое подключение по fingerprint из `GET /client/sessions`.
  ///
  /// Это не отзыв доступа: Bearer-токен и возможность пройти рукопожатие
  /// заново остаются. Действие нужно для зависших экранов, которые уже не
  /// держат SSE, но ещё видны в списке до истечения TTL. Сырой `sessionId` в
  /// списке не раскрывается, поэтому поиск идёт по тому же короткому
  /// fingerprint. Повторное удаление и несовпадение fingerprint безопасны:
  /// ответ всегда `204`, чтобы устаревший список не давал ошибку.
  Future<void> deleteOtherSession(HttpRequest request, String fingerprint) {
    final at = kernel.kClientSessions.now;
    for (final session in kernel.kClientSessions.list()) {
      if (!session.isExpiredAt(at) &&
          ApiAccessLog.fingerprint(session.id) == fingerprint) {
        kernel.kClientSessions.remove(session.id);
        break;
      }
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Снимок клиентских сессий для диагностики и UI.
  ///
  /// Сырой `sessionId` и `resumeSecret` наружу не отдаются: для списка
  /// достаточно fingerprint. Иначе соседнее окно могло бы попытаться
  /// продолжить чужую сессию, а для UI хватает короткой подписи.
  Future<void> clientSessionList(HttpRequest request) {
    final current = request.headers.value(ApiKernel.kClientSessionHeader);
    final at = kernel.kClientSessions.now;
    final sessions = kernel.kClientSessions.list();
    final attentionKey = kernel.kClientSessions.attentionDeviceKeyAt(at);
    kernel.kJson(request.response, HttpStatus.ok, {
      'currentSessionId': current == null
          ? null
          : ApiAccessLog.fingerprint(current),
      'instanceId': kernel.instanceId,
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
      'sessions': [
        for (final session in sessions)
          kernel.kClientSessionJson(
            session,
            current: session.id == current,
            now: at,
            attentionDeviceKey: attentionKey,
          ),
      ],
      'devices': kernel.kClientDevicesJson(currentSessionId: current),
    });
    return Future<void>.value();
  }

  /// Подписка экрана на тяжёлые события открытых чатов.
  ///
  /// Клиент присылает список при открытии и закрытии чата. Пока список не
  /// пришёл, сессия получает все события как старый клиент; после первого
  /// запроса сервер отдаёт дельты, очередь и сообщения только для указанных
  /// чатов. Карточки, удаление чата и присутствие остаются глобальными.
  Future<void> updateChatSubscriptions(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final raw = body['chatIds'];
    final chatIds = <String>{};
    if (raw != null) {
      if (raw is! List) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_subscriptions',
          'chatIds must be a list of strings',
        );
      }
      for (final item in raw) {
        if (item is String && item.isNotEmpty) chatIds.add(item);
      }
    }
    final sessionId = request.headers.value(ApiKernel.kClientSessionHeader);
    if (sessionId != null && sessionId.isNotEmpty) {
      final session = kernel.kClientSessions.updateChatSubscriptions(
        sessionId,
        chatIds,
      );
      if (session == null) {
        throw const AgentApiException(
          HttpStatus.gone,
          'session_expired',
          'session is unknown or expired',
        );
      }
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Выключает режим слежения на текущем экране.
  ///
  /// Идемпотентно: экран, который не следил, получает тот же `204`. Ввод снова
  /// доступен, только если чат не передан другому экрану: follow и `move` —
  /// разные ограничения и проверяются независимо.
  Future<void> stopFollowing(HttpRequest request) {
    final session = kernel.kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.gone,
        'session_expired',
        'session is unknown or expired',
      );
    }
    kernel.kClientSessions.stopFollowing(session.id);
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }
}
