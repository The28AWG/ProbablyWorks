import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/run_terminal_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/host/host_terminal.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/run_control.dart';
import 'package:pw_server/src/api/support/device_support.dart';

/// Управление терминалом запуска: lease и снимки для окон.
extension RunControlApiKernel on ApiKernel {
  /// Рассылает новое состояние управления терминалом.
  ///
  /// Снимок собирается без текущей сессии: признаки `ownedByCurrent` и
  /// `requestedByCurrent` добавляются при отправке конкретному соединению,
  /// потому что событие одно на все окна.
  void kEmitRunClaimChanged(RunControlLease lease, {required String reason}) {
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseRunClaimChanged(
        chatId: lease.chatId,
        runId: lease.runId,
        claim: kRunControlState(
          lease,
          null,
          terminal:
              kTerminalApi?.terminalForRun(lease.chatId, lease.runId) != null,
        ),
        reason: reason,
      ),
    );
  }

  /// Снимок lease для запуска в ответе списка.
  ///
  /// Возвращает `null` для завершённых запусков без записи в реестре: не
  /// нужно обещать управление терминалом, которого уже нет.
  Map<String, Object?>? kRunClaimJsonFor(ToolRun run, ClientSession? session) =>
      kRunControlStateForRun(run, session)?.toJson();

  /// Снимок lease для запуска или `null`, если терминала нет и lease не было.
  RunControlState? kRunControlStateForRun(
    ToolRun run, [
    ClientSession? session,
  ]) {
    final terminal = kTerminalApi;
    if (terminal == null) return null;
    final live = terminal.terminalForRun(run.chatId, run.id) != null;
    if (!live && !run.isActive && !kRunControls.has(run.id)) return null;
    final lease = kRunControls.view(
      runId: run.id,
      chatId: run.chatId,
      kind: RunControlKind.terminal,
    );
    return kRunControlState(lease, session, terminal: live);
  }

  /// Собирает состояние lease для конкретного соединения.
  ///
  /// Сырые id сессий остаются в реестре, наружу уходят только fingerprint и
  /// подпись устройства. Признаки «мой» считаются здесь, потому что одно
  /// событие получают все окна.
  RunControlState kRunControlState(
    RunControlLease lease,
    ClientSession? session, {
    bool terminal = true,
  }) {
    final ownerSession = lease.ownerSessionId == null
        ? null
        : kClientSessions.byId(lease.ownerSessionId!);
    final ownerAcquiredAt = lease.ownerAcquiredAt;
    final owner = ownerSession == null || ownerAcquiredAt == null
        ? null
        : RunControlOwner(
            sessionFingerprint: ApiAccessLog.fingerprint(ownerSession.id),
            deviceKey: ClientSessionRegistry.deviceKeyOf(ownerSession),
            clientId: ownerSession.clientId,
            deviceName: kDeviceNameFor(ownerSession),
            acquiredAt: ownerAcquiredAt,
          );
    final requests = <RunControlRequester>[];
    for (final entry in lease.requests.entries) {
      final requester = kClientSessions.byId(entry.key);
      if (requester == null) continue;
      requests.add(
        RunControlRequester(
          sessionFingerprint: ApiAccessLog.fingerprint(requester.id),
          deviceKey: ClientSessionRegistry.deviceKeyOf(requester),
          deviceName: kDeviceNameFor(requester),
          requestedAt: entry.value,
        ),
      );
    }
    requests.sort((a, b) => a.requestedAt.compareTo(b.requestedAt));
    final currentId = session?.id;
    return RunControlState(
      runId: lease.runId,
      chatId: lease.chatId,
      kind: lease.kind,
      generation: lease.generation,
      owner: owner,
      requests: requests,
      ownedByCurrent: currentId != null && lease.ownerSessionId == currentId,
      requestedByCurrent:
          currentId != null && lease.requests.containsKey(currentId),
      terminal: terminal,
    );
  }

  /// Сессия, без которой нельзя определить владельца терминала.
  ClientSession kRequireRunSession(HttpRequest request) {
    final session = kRequestSession(request);
    if (session == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'session_required',
        'run control requires a client session',
      );
    }
    return session;
  }

  /// Устройство без терминала не получает и поток PTY.
  void kRequireRunTerminalCapability(HttpRequest request) {
    final capabilities = kRequestCapabilities(request);
    if (capabilities != null && !capabilities.supportsTerminal) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'capability_not_supported',
        'this device does not support terminals',
      );
    }
  }

  HostTerminal kRequireRunTerminal(String chatId, String runId) {
    final api = kTerminalApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'not_supported',
        'run terminals are not available',
      );
    }
    final terminal = api.terminalForRun(chatId, runId);
    if (terminal == null) {
      throw const AgentApiException(
        HttpStatus.notFound,
        'run_terminal_unavailable',
        'the run has no live terminal',
      );
    }
    return terminal;
  }

  void kThrowRunControlFailure(RunControlResult result) {
    final failure = result.failure;
    if (failure == null) return;
    throw switch (failure) {
      RunControlFailure.stale => const AgentApiException(
        HttpStatus.conflict,
        'run_claim_conflict',
        'the run control generation is stale',
      ),
      RunControlFailure.owned => const AgentApiException(
        HttpStatus.conflict,
        'run_claimed',
        'the run is controlled by another screen',
      ),
      RunControlFailure.notOwner => const AgentApiException(
        HttpStatus.conflict,
        'run_not_owned',
        'the run is not controlled by this screen',
      ),
    };
  }

  /// Терминал запуска, если агент вообще умеет его отдавать.
  RunTerminalApi? get kTerminalApi {
    final Object backend = kBackend;
    return backend is RunTerminalApi ? backend : null;
  }

  /// Умеет ли бэкенд отдавать живой PTY и принимать lease.
  bool get kSupportsRunControl => kTerminalApi != null;
}
