import 'dart:async';
import 'dart:collection';

import 'package:pw_agent/agent/domain/run_control.dart';

/// Почему реестр не выполнил claim или release.
///
/// Ошибки не бросаются исключениями: реестр не знает про HTTP, а сервер сам
/// выбирает код ответа. Это же позволяет тестировать гонки без сети.
enum RunControlFailure {
  /// Клиент прислал поколение, которое уже устарело.
  stale,

  /// Ресурсом управляет другой экран.
  owned,

  /// Освободить или изменить lease пытается не владелец.
  notOwner,
}

/// Итог операции над lease.
final class RunControlResult {
  const RunControlResult._(this.lease, this.failure, {required this.changed});

  const RunControlResult.ok(RunControlLease lease, {required bool changed})
    : this._(lease, null, changed: changed);

  const RunControlResult.failed(RunControlFailure failure)
    : this._(null, failure, changed: false);

  final RunControlLease? lease;
  final RunControlFailure? failure;

  /// Состояние изменилось и его нужно разослать окнам.
  final bool changed;

  bool get isOk => failure == null;
}

/// Текущий lease одного ресурса запуска.
///
/// [generation] не уменьшается даже после освобождения: клиент сравнивает
/// поколение своего снимка с сервером, и сброс в ноль вернул бы гонку.
final class RunControlLease {
  RunControlLease({
    required this.runId,
    required this.chatId,
    required this.kind,
    required this.generation,
  });

  final String runId;
  final String chatId;
  final RunControlKind kind;

  int generation;

  /// Сырой id сессии владельца. Наружу уходит только fingerprint.
  String? ownerSessionId;

  DateTime? ownerAcquiredAt;
  DateTime? ownerExpiresAt;

  /// Ожидающие передачи экраны в порядке запроса.
  final LinkedHashMap<String, DateTime> requests = LinkedHashMap();

  bool get isOwned => ownerSessionId != null;

  bool isExpiredAt(DateTime at) {
    final expires = ownerExpiresAt;
    return ownerSessionId != null && expires != null && !at.isBefore(expires);
  }
}

/// Реестр lease-ов общих ресурсов запуска.
///
/// Живёт только в памяти: терминал и сессия тоже не переживают restart
/// сервера, а старый владелец после перезапуска не должен блокировать ресурс.
final class RunControlRegistry {
  RunControlRegistry({
    this.ttl = const Duration(minutes: 2),
    this.sweepInterval = const Duration(seconds: 15),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _sweepTimer = Timer.periodic(sweepInterval, (_) => sweep());
  }

  /// Сколько живёт lease без продления.
  ///
  /// Владелец продлевает его вводом, изменением размера или повторным claim.
  /// Срок нужен как страховка от заклинившего ресурса: закрытый экран не
  /// должен оставлять терминал чужим навсегда.
  final Duration ttl;

  final Duration sweepInterval;
  final DateTime Function() _now;
  Timer? _sweepTimer;

  final Map<String, RunControlLease> _leases = {};

  /// Вызывается, когда lease истёк. Сервер рассылает новое состояние, иначе
  /// снимок показывал бы владельца, которого уже нет.
  void Function(List<RunControlLease> expired)? onExpired;

  DateTime get now => _now();

  /// Состояние ресурса. Неизвестный запуск получает свободный lease с
  /// поколением ноль: клиент видит «взять управление», а не отсутствие поля.
  RunControlLease view({
    required String runId,
    required String chatId,
    required RunControlKind kind,
  }) {
    sweep();
    return _leaseFor(runId, chatId, kind);
  }

  /// Есть ли уже запись по запуску. Нужно, чтобы не создавать пустые lease-ы
  /// для давно завершённых запусков в снимке списка.
  bool has(String runId) {
    sweep();
    return _leases.containsKey(runId);
  }

  /// Забирает управление или просит его.
  ///
  /// Свободный ресурс отдаётся сразу, занятый — только через запрос. Повторный
  /// claim владельца продлевает срок и не меняет поколение.
  RunControlResult claim({
    required String runId,
    required String chatId,
    required RunControlKind kind,
    required String sessionId,
    int? expectedGeneration,
    bool request = false,
  }) {
    final lease = view(runId: runId, chatId: chatId, kind: kind);
    if (expectedGeneration != null && expectedGeneration != lease.generation) {
      return const RunControlResult.failed(RunControlFailure.stale);
    }
    if (lease.ownerSessionId == sessionId) {
      _extend(lease);
      return RunControlResult.ok(lease, changed: false);
    }
    if (lease.ownerSessionId != null) {
      if (!request) {
        return const RunControlResult.failed(RunControlFailure.owned);
      }
      final at = now;
      final added = !lease.requests.containsKey(sessionId);
      lease.requests[sessionId] = at;
      return RunControlResult.ok(lease, changed: added);
    }
    lease
      ..ownerSessionId = sessionId
      ..ownerAcquiredAt = now
      ..requests.remove(sessionId)
      ..generation = lease.generation + 1;
    _extend(lease);
    return RunControlResult.ok(lease, changed: true);
  }

  /// Продлевает lease при вводе и изменении размера терминала.
  ///
  /// Поколение не меняется: частый ввод не должен заставлять клиента
  /// перечитывать снимок. Устаревший `expectedGeneration` отклоняется.
  RunControlResult touch({
    required String runId,
    required String sessionId,
    int? expectedGeneration,
  }) {
    sweep();
    final lease = _leases[runId];
    if (lease == null || lease.ownerSessionId != sessionId) {
      return const RunControlResult.failed(RunControlFailure.notOwner);
    }
    if (expectedGeneration != null && expectedGeneration != lease.generation) {
      return const RunControlResult.failed(RunControlFailure.stale);
    }
    _extend(lease);
    return RunControlResult.ok(lease, changed: false);
  }

  /// Освобождает управление или снимает запрос.
  ///
  /// С [handoffToRequester] первый ожидающий сразу получает lease, иначе
  /// ресурс становится свободным. Запрос от экрана, который не владеет
  /// ресурсом, просто снимает его собственный запрос.
  RunControlResult release({
    required String runId,
    required String sessionId,
    int? expectedGeneration,
    bool handoffToRequester = false,
  }) {
    sweep();
    final lease = _leases[runId];
    if (lease == null) {
      return const RunControlResult.failed(RunControlFailure.notOwner);
    }
    if (lease.ownerSessionId != sessionId) {
      final removed = lease.requests.remove(sessionId) != null;
      if (!removed) {
        return const RunControlResult.failed(RunControlFailure.notOwner);
      }
      return RunControlResult.ok(lease, changed: true);
    }
    if (expectedGeneration != null && expectedGeneration != lease.generation) {
      return const RunControlResult.failed(RunControlFailure.stale);
    }
    lease.requests.remove(sessionId);
    if (handoffToRequester && lease.requests.isNotEmpty) {
      final next = lease.requests.keys.first;
      lease.requests.remove(next);
      lease
        ..ownerSessionId = next
        ..ownerAcquiredAt = now
        ..generation = lease.generation + 1;
      _extend(lease);
      return RunControlResult.ok(lease, changed: true);
    }
    _free(lease);
    return RunControlResult.ok(lease, changed: true);
  }

  /// Снимает всё, что связано с исчезнувшим экраном.
  ///
  /// Освобождённый ресурс не передаётся ожидающим автоматически: экран, за
  /// которым закрыли вкладку, не должен молча получить чужой терминал. Они
  /// увидят свободный ресурс и смогут взять его сами.
  List<RunControlLease> cleanupSession(String sessionId) {
    final changed = <RunControlLease>[];
    for (final lease in _leases.values) {
      var touched = false;
      if (lease.ownerSessionId == sessionId) {
        _free(lease);
        touched = true;
      } else if (lease.requests.remove(sessionId) != null) {
        touched = true;
      }
      if (touched) changed.add(lease);
    }
    return changed;
  }

  /// Убирает lease-ы удалённого чата.
  void cleanupChat(String chatId) {
    _leases.removeWhere((_, lease) => lease.chatId == chatId);
  }

  /// Убирает lease завершившегося запуска: терминала больше нет.
  void cleanupRun(String runId) {
    _leases.remove(runId);
  }

  /// Освобождает истёкшие lease-ы и сообщает о них.
  void sweep() {
    final at = now;
    final expired = <RunControlLease>[];
    for (final lease in _leases.values) {
      if (!lease.isExpiredAt(at)) continue;
      _free(lease);
      expired.add(lease);
    }
    if (expired.isNotEmpty) onExpired?.call(expired);
  }

  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
  }

  RunControlLease _leaseFor(String runId, String chatId, RunControlKind kind) {
    final existing = _leases[runId];
    if (existing != null) return existing;
    final lease = RunControlLease(
      runId: runId,
      chatId: chatId,
      kind: kind,
      generation: 0,
    );
    _leases[runId] = lease;
    return lease;
  }

  void _extend(RunControlLease lease) {
    lease.ownerExpiresAt = now.add(ttl);
  }

  void _free(RunControlLease lease) {
    lease
      ..ownerSessionId = null
      ..ownerAcquiredAt = null
      ..ownerExpiresAt = null;
    // Запросы были адресованы прежнему владельцу. Если он ушёл, ожидающие
    // должны увидеть свободный ресурс и решить сами, а не наследовать
    // управление молча.
    lease.requests.clear();
  }
}
