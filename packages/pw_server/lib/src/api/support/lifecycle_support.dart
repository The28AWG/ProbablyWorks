import 'dart:async';

import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/support/companion_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/api/support/guest_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';
import 'package:pw_server/src/api/support/run_control_support.dart';

/// Подписки и обратные вызовы, которые связывают доменные реестры с ядром.
///
/// Ядро остаётся хранилищем общего состояния, а жизненный цикл доменов
/// подключается в одном месте. Так конструктор ядра не зависит от маршрутов,
/// а события handoff, companion и терминалов по-прежнему уходят до первого
/// запроса.
extension ApiKernelRuntime on ApiKernel {
  /// Подключает обратные вызовы реестров и общие подписки.
  ///
  /// Вызывается один раз после создания ядра и до приёма запросов.
  void bindRuntime() {
    // Истёкший запрос исчезает сам: целевой экран иначе показывал бы баннер,
    // который уже нельзя подтвердить, а источник — «ждём ответа» навсегда.
    kHandoffs.onExpired = (expired) {
      for (final request in expired) {
        kEmitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: request.toSessionId,
          data: {
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': 'expired',
            'revision': kHandoffs.revision,
          },
        );
        kEmitHandoffEvent(
          name: 'handoffCancelled',
          chatId: request.chatId,
          targetSessionId: request.fromSessionId,
          data: {
            'handoffId': request.id,
            'chatId': request.chatId,
            'reason': 'expired',
            'revision': kHandoffs.revision,
          },
        );
      }
    };
    // Запросы к устройствам ищут адресата по живым сессиям и реестру.
    // Резолвер остаётся в сервере: сервис не должен знать про HTTP-слой.
    kDeviceRequests
      ..resolveTarget = kResolveDeviceRequestTarget
      ..listTargets = kLiveDeviceRequestTargets;
    // Запрос ушёл устройству или закрылся: событие адресовано только этому
    // устройству, поэтому данные собираются один раз, а доставку решает SSE.
    kDeviceRequestSub = kDeviceRequests.changes.listen((change) {
      if (kStateEvents.isClosed) return;
      kStateEvents.add(
        SseDeviceRequestEvent(
          name: change.kind == DeviceRequestChangeKind.requested
              ? 'deviceRequested'
              : 'deviceRequestResolved',
          requestId: change.request.id,
          targetDeviceKey: change.request.deviceKey,
          chatId: change.request.chatId,
          data: {...change.request.toJson(), 'revision': change.revision},
        ),
      );
    });
    // Истёкшее или вытесненное окно загрузки больше не примет файл. Рабочий
    // экран убирает диалог с QR, чтобы пользователь не фотографировал в
    // мёртвую ссылку.
    kCompanionUploads.onExpired = (expired) {
      for (final window in expired) {
        kEmitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'expired',
          },
        );
      }
    };
    // Ссылка на гостевой экран перестала действовать. Исходное устройство
    // убирает диалог с QR: подтверждать уже нечего.
    kGuestHandoffs.onClosed = (grants, reason) {
      for (final grant in grants) {
        kEmitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {'grantId': grant.id, 'chatId': grant.chatId, 'reason': reason},
        );
      }
    };
    // Lease терминала истёк: пользователь закрыл ноутбук, а ресурс должен
    // освободиться сам, иначе второе устройство не смогло бы взять ввод.
    kRunControls.onExpired = (expired) {
      for (final lease in expired) {
        kEmitRunClaimChanged(lease, reason: 'expired');
      }
    };
    // Сессия исчезает раньше следующего снимка: сохраняем её последнюю
    // активность в реестре устройств, иначе офлайн-устройство показывало бы
    // время рукопожатия вместо последнего запроса.
    kClientSessions.onSessionRemoved = (session) {
      final key = ClientSessionRegistry.deviceKeyOf(session);
      final cached = kDeviceCache[key];
      if (cached != null && cached.lastSeenAt.isBefore(session.lastSeenAt)) {
        // Кэш обновляется сразу: снимок присутствия уходит синхронно, и
        // офлайн-устройство не должно показать время до последнего запроса.
        kDeviceCache[key] = cached.copyWith(lastSeenAt: session.lastSeenAt);
      }
      final store = clientDevices;
      if (store != null) {
        unawaited(store.touch(key, session.lastSeenAt));
      }
      // Владелец чата и адресат запроса — живые представления. После их
      // исчезновения нельзя ни блокировать ввод навсегда, ни ждать
      // подтверждения от закрытого экрана.
      final cleanup = kHandoffs.cleanupSession(session.id);
      kEmitHandoffCleanup(cleanup, reason: 'session_gone');
      // Запрос к устройству адресован всем его экранам. Пока жив хотя бы
      // один, карточка остаётся; после последнего подтверждать некому.
      if (!kClientSessions.hasLiveDevice(key)) {
        kDeviceRequests.cleanupDevice(key, reason: 'session_gone');
      }
      // Окно загрузки принадлежит рабочему экрану: после его закрытия QR не
      // должен продолжать писать в черновик.
      for (final window in kCompanionUploads.cleanupSession(session.id)) {
        kEmitCompanionEvent(
          name: 'companionGrantClosed',
          chatId: window.chatId,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': window.chatId,
            'reason': 'session_gone',
          },
        );
      }
      // Исходный экран исчез: гостевая ссылка не должна переживать его.
      for (final grant in kGuestHandoffs.cleanupSession(session.id)) {
        kEmitGuestHandoffEvent(
          name: 'guestHandoffClosed',
          chatId: grant.chatId,
          targetSessionId: grant.createdBySessionId,
          data: {
            'grantId': grant.id,
            'chatId': grant.chatId,
            'reason': 'session_gone',
          },
        );
      }
      // Закрытый экран больше не может вводить в терминал. Освобождаем его
      // lease и снимаем его запросы, чтобы ввод не остался заблокированным.
      for (final lease in kRunControls.cleanupSession(session.id)) {
        kEmitRunClaimChanged(lease, reason: 'session_gone');
      }
      // Курсор закрытого окна не должен висеть в чужом черновике до TTL.
      for (final entry in kDraftPresence.removeSession(session.id)) {
        if (!kStateEvents.isClosed) {
          kStateEvents.add(
            SseDraftPresenceLeft(
              chatId: entry.chatId,
              sessionId: entry.sessionId,
            ),
          );
        }
      }
    };
    // Одна подписка на весь сервер: иначе каждая SSE-подписка добавляла бы
    // своё событие в общий kStateEvents и N клиентов получали бы N^2 копий.
    kSessionChangesSub = kClientSessions.changes.listen((_) {
      if (!kStateEvents.isClosed) {
        // Снимок уходит вместе с событием: иначе каждое окно после смены
        // присутствия делало бы отдельный GET /client/sessions, и нагрузка
        // росла бы вместе с числом экранов.
        final at = kClientSessions.now;
        final attentionKey = kClientSessions.attentionDeviceKeyAt(at);
        kStateEvents.add(
          SseClientSessionsChanged(
            [
              for (final session in kClientSessions.list())
                kClientSessionJson(
                  session,
                  current: false,
                  now: at,
                  attentionDeviceKey: attentionKey,
                ),
            ],
            kClientSessions.revision,
            kClientDevicesJson(currentSessionId: null),
            trustRequired: kTrustRequired,
            trustRevision: kTrustRevision,
            trustDegraded: kTrustRequired && !kHasTrustedDevices,
            recoveryKeySet: kRecoveryKeySet,
            canPairCurrentDevice: {
              for (final session in kClientSessions.list())
                ApiAccessLog.fingerprint(session.id): kCanPairSession(session),
            },
            controlDeviceKey: kClientSessions.controlDeviceKey,
          ),
        );
      }
    });

    // Доменные сервисы публикуют изменения сами. Путь-`switch` больше не
    // решает, что синхронизировать: новый маршрут поверх сервиса получает
    // событие автоматически.
    kDomainChangesSub = domainChanges?.changes.listen(
      (resource) => kEmitState(resource.area),
    );
    // Настройки пишутся не только HTTP-маршрутами: агент меняет модели и
    // лимиты во время работы. Изменения kv-таблицы уже отфильтрованы от
    // счётчиков расхода, поэтому подписка не создаёт лишнего трафика.
    final settings = settingsApi;
    if (settings is SettingsChangeSource) {
      kSettingsChangesSub = settings.settingsChanges.listen(
        (_) => kEmitState(SharedResource.settings.area),
      );
    }
  }
}
