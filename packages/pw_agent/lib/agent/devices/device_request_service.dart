import 'dart:async';
import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/domain/device_request.dart';
import 'package:uuid/uuid.dart';

/// Ошибка создания или решения запроса к устройству.
///
/// Сервис бросает её вместо возврата `null`, чтобы вызывающий код различал
/// «устройство не умеет» и «запрос уже закрыт»: агент и HTTP-клиент
/// показывают разные тексты, а не общее «не получилось».
final class DeviceRequestException implements Exception {
  const DeviceRequestException(this.problem, [this.detail = '']);

  final DeviceRequestProblem problem;
  final String detail;

  @override
  String toString() =>
      'DeviceRequestException(${problem.name}${detail.isEmpty ? '' : ': $detail'})';
}

/// Реестр запросов агента к устройствам.
///
/// Живёт в памяти процесса рядом с клиентскими сессиями: запрос адресован
/// живому устройству и теряет смысл после его исчезновения или перезапуска
/// демона. Результат возвращается агенту будущим, поэтому инструмент модели
/// может ждать решения пользователя, не опрашивая сервер.
///
/// Сервис не решает, какое устройство подходит: это делает резолвер рядом с
/// реестром сессий. Здесь остаются жизненный цикл, идемпотентность и проверка
/// риска. Возможность устройства — описание интерфейса, а не разрешение, а
/// destructive-запрос дополнительно требует доверенного устройства с политикой,
/// разрешающей destructive.
@lazySingleton
final class DeviceRequestService {
  DeviceRequestService()
    : this._(
        const Duration(minutes: 2),
        const Duration(seconds: 30),
        DateTime.now,
        _generateId,
      );

  /// Конструктор для тестов: часы и id подменяются без ожидания таймера.
  DeviceRequestService.withClock({
    DateTime Function()? now,
    String Function()? idGenerator,
    Duration ttl = const Duration(minutes: 2),
    Duration sweepInterval = const Duration(seconds: 30),
  }) : this._(
         ttl,
         sweepInterval,
         now ?? DateTime.now,
         idGenerator ?? _generateId,
       );

  DeviceRequestService._(
    this.ttl,
    this.sweepInterval,
    this._now,
    this._idGenerator,
  );

  /// Сколько ждёт ответа по умолчанию. Короткий срок не даёт карточке
  /// всплыть через час на экране, который пользователь уже закрыл.
  final Duration ttl;

  /// Как часто убирать истёкшие запросы.
  final Duration sweepInterval;

  /// Предел полезной нагрузки в символах JSON. Запрос — подсказка устройству,
  /// а не канал передачи файлов: большой payload раздувает SSE и push.
  static const maxPayloadChars = 4096;

  /// Предел длины заголовка карточки.
  static const maxTitleChars = 120;

  /// Сколько закрытых запросов хранить для идемпотентного повтора и итога.
  ///
  /// Агенту нужен только недавний результат: бесконечный архив превратил бы
  /// реестр в журнал действий, а это отдельная задача.
  static const _maxCompleted = 64;

  final DateTime Function() _now;
  final String Function() _idGenerator;

  /// Поиск живого устройства. Ставит сервер после сборки реестра сессий.
  ///
  /// `null` — встроенный агент без удалённых экранов: запрос некуда отправить,
  /// и сервис отвечает `noCapableDevice`, а не создаёт висящую карточку.
  DeviceRequestTargetResolver? resolveTarget;

  /// Список живых устройств для инструмента `device_list`.
  DeviceRequestTargetLister? listTargets;

  Timer? _sweepTimer;

  final Map<String, DeviceRequest> _pending = {};
  final Map<String, DeviceRequest> _completed = {};
  final Map<String, Completer<DeviceRequestOutcome>> _outcomes = {};

  final _changes = StreamController<DeviceRequestChange>.broadcast();

  var _revision = 0;

  /// Монотонная ревизия снимка и событий.
  int get revision => _revision;

  /// Текущее время сервиса; в тестах управляется снаружи.
  DateTime get now => _now();

  /// Изменения запросов: создание, подтверждение, отказ, срок и отмена.
  Stream<DeviceRequestChange> get changes => _changes.stream;

  /// Живые устройства для выбора адресата. Пустой список — резолвер не
  /// подключён или экранов нет.
  List<DeviceRequestTarget> liveTargets() =>
      listTargets?.call() ?? const <DeviceRequestTarget>[];

  /// Запросы, ждущие решения устройства [deviceKey].
  ///
  /// Карточку показывает любой экран этого устройства: запрос адресован
  /// устройству, а не конкретной вкладке, иначе reload терял бы его.
  List<DeviceRequest> pendingForDevice(String deviceKey) {
    sweep();
    return [
      for (final request in _pending.values)
        if (request.deviceKey == deviceKey) request,
    ];
  }

  /// Запросы, связанные с [chatId]. Нужны при удалении чата.
  List<DeviceRequest> pendingForChat(String chatId) {
    sweep();
    return [
      for (final request in _pending.values)
        if (request.chatId == chatId) request,
    ];
  }

  /// Запрос по id, если он ещё ждёт ответа.
  DeviceRequest? pendingById(String id) {
    sweep();
    return _pending[id];
  }

  /// Последний результат по id, включая закрытые запросы.
  DeviceRequest? byId(String id) => _pending[id] ?? _completed[id];

  /// Создаёт запрос и возвращает его итог.
  ///
  /// Повтор с тем же [requestId] возвращает уже созданный запрос. Без
  /// `requestId` повтором считается тот же адресат, действие, чат и payload:
  /// устаревший экран или повторный вызов инструмента не должен показать
  /// вторую карточку. Другой файл, URL или устройство — новый запрос, иначе
  /// агент молча получил бы чужой результат.
  ///
  /// Бросает [DeviceRequestException], если адресата нет, возможность не
  /// объявлена, destructive-запрос адресован недоверенному устройству или его
  /// политика не разрешает опасные подтверждения.
  DeviceRequestStart request({
    required DeviceRequestAction action,
    ActionOrigin origin = ActionOrigin.agent,
    String? requestId,
    String? deviceKey,
    String? deviceHint,
    String? chatId,
    String? title,
    Map<String, Object?> payload = const {},
    Duration? expiresIn,
    DeviceRequestCapability? declaredCapability,
  }) {
    sweep();
    if (declaredCapability != null && declaredCapability != action.capability) {
      throw DeviceRequestException(
        DeviceRequestProblem.invalidAction,
        '${action.name} requires ${action.capability.wireName}',
      );
    }
    // Текст карточки не переводится на сервере: пустой title клиент заменяет
    // своим локализованным заголовком действия.
    final normalizedTitle = _normalizeTitle(title ?? '');
    final normalizedPayload = _normalizePayload(payload);
    // Явный requestId — быстрый путь: повтор должен вернуть исходный итог
    // даже если адресат уже стал офлайн или не подходит.
    if (requestId != null && requestId.isNotEmpty) {
      final explicit = _pending[requestId] ?? _completed[requestId];
      if (explicit != null) {
        return DeviceRequestStart(explicit, _outcomeFor(explicit));
      }
    }
    final resolved = _resolve(
      capability: action.capability,
      deviceKey: deviceKey,
      deviceHint: deviceHint,
    );
    final target = resolved.target;
    if (target == null) {
      throw DeviceRequestException(
        resolved.problem ?? DeviceRequestProblem.noCapableDevice,
      );
    }
    // Идемпотентность считается по уже выбранному адресату: подсказка имени
    // не должна превращать запрос к другому устройству в повтор первого.
    final existing = _findExisting(
      action: action,
      deviceKey: target.deviceKey,
      chatId: chatId,
      payload: normalizedPayload,
    );
    if (existing != null) {
      return DeviceRequestStart(existing, _outcomeFor(existing));
    }
    if (action.destructive) {
      if (!target.trusted) {
        throw const DeviceRequestException(
          DeviceRequestProblem.untrustedDevice,
        );
      }
      if (!target.mayApproveDestructive) {
        throw const DeviceRequestException(
          DeviceRequestProblem.destructiveForbidden,
        );
      }
    }
    final at = now;
    final lifetime = _clampLifetime(expiresIn ?? ttl);
    final request = DeviceRequest(
      id: requestId == null || requestId.isEmpty ? _idGenerator() : requestId,
      action: action,
      capability: action.capability,
      deviceKey: target.deviceKey,
      deviceName: target.deviceName,
      chatId: chatId,
      title: normalizedTitle,
      payload: normalizedPayload,
      destructive: action.destructive,
      origin: origin,
      createdAt: at,
      expiresAt: at.add(lifetime),
    );
    _pending[request.id] = request;
    final completer = Completer<DeviceRequestOutcome>();
    _outcomes[request.id] = completer;
    // Таймер запускается только при первом запросе: построенный сервис без
    // работы не держит тестовый процесс и не просыпается зря.
    _ensureSweepTimer();
    _publish(request, DeviceRequestChangeKind.requested);
    return DeviceRequestStart(request, completer.future);
  }

  /// Подтверждает запрос с устройства [deviceKey].
  ///
  /// Возвращает итог и завершает будущее агента. Повторное подтверждение уже
  /// принятого запроса возвращает тот же итог, а не создаёт второе действие;
  /// если запрос уже отклонён или истёк — бросает
  /// [DeviceRequestProblem.alreadyResolved].
  ///
  /// [trusted] — устройство сопряжено, [mayApproveDestructive] — его политика
  /// подтверждений разрешает опасные действия. Второго флага недостаточно
  /// выводить из первого: сопряжение по коду даёт политику `safe`.
  DeviceRequestOutcome accept(
    String id, {
    required String deviceKey,
    required DeviceCapabilities? capabilities,
    required bool trusted,
    required bool mayApproveDestructive,
    Map<String, Object?> result = const {},
    String? reason,
  }) {
    sweep();
    final pending = _pending[id];
    if (pending == null) {
      final completed = _completed[id];
      if (completed != null &&
          completed.status == DeviceRequestStatus.accepted &&
          completed.deviceKey == deviceKey) {
        return DeviceRequestOutcome(completed);
      }
      throw const DeviceRequestException(DeviceRequestProblem.alreadyResolved);
    }
    if (pending.deviceKey != deviceKey) {
      throw const DeviceRequestException(DeviceRequestProblem.wrongDevice);
    }
    if (!pending.capability.isSupportedBy(capabilities)) {
      throw const DeviceRequestException(
        DeviceRequestProblem.capabilityUnsupported,
      );
    }
    if (pending.destructive) {
      if (!trusted) {
        throw const DeviceRequestException(
          DeviceRequestProblem.untrustedDevice,
        );
      }
      if (!mayApproveDestructive) {
        throw const DeviceRequestException(
          DeviceRequestProblem.destructiveForbidden,
        );
      }
    }
    final normalized = _normalizePayload(result);
    _finish(
      pending,
      DeviceRequestStatus.accepted,
      result: normalized,
      reason: reason,
      kind: DeviceRequestChangeKind.accepted,
    );
    return DeviceRequestOutcome(pending);
  }

  /// Отклоняет запрос с устройства [deviceKey].
  ///
  /// Отказ доступен любому экрану устройства, даже недоверенному: остановить
  /// предложенное действие можно всегда. Повторный отказ возвращает тот же
  /// итог, а не ошибку.
  DeviceRequestOutcome decline(
    String id, {
    required String deviceKey,
    String? reason,
  }) {
    sweep();
    final pending = _pending[id];
    if (pending == null) {
      final completed = _completed[id];
      if (completed != null &&
          completed.status == DeviceRequestStatus.declined &&
          completed.deviceKey == deviceKey) {
        return DeviceRequestOutcome(completed);
      }
      throw const DeviceRequestException(DeviceRequestProblem.alreadyResolved);
    }
    if (pending.deviceKey != deviceKey) {
      throw const DeviceRequestException(DeviceRequestProblem.wrongDevice);
    }
    _finish(
      pending,
      DeviceRequestStatus.declined,
      reason: reason,
      kind: DeviceRequestChangeKind.declined,
    );
    return DeviceRequestOutcome(pending);
  }

  /// Снимает запрос. [reason] объясняет агенту, почему ответа не будет.
  DeviceRequestOutcome? cancel(String id, {String reason = 'cancelled'}) {
    final pending = _pending[id];
    if (pending == null) return null;
    _finish(
      pending,
      DeviceRequestStatus.cancelled,
      reason: reason,
      kind: DeviceRequestChangeKind.cancelled,
    );
    return DeviceRequestOutcome(pending);
  }

  /// Снимает все запросы устройства, если его экраны исчезли.
  List<DeviceRequest> cleanupDevice(
    String deviceKey, {
    String reason = 'device_gone',
  }) {
    final cancelled = <DeviceRequest>[];
    for (final request in [..._pending.values]) {
      if (request.deviceKey != deviceKey) continue;
      _finish(
        request,
        DeviceRequestStatus.cancelled,
        reason: reason,
        kind: DeviceRequestChangeKind.cancelled,
      );
      cancelled.add(request);
    }
    return cancelled;
  }

  /// Снимает запросы удалённого чата: открывать diff в несуществующем чате
  /// нельзя.
  List<DeviceRequest> cleanupChat(
    String chatId, {
    String reason = 'chat_deleted',
  }) {
    final cancelled = <DeviceRequest>[];
    for (final request in [..._pending.values]) {
      if (request.chatId != chatId) continue;
      _finish(
        request,
        DeviceRequestStatus.cancelled,
        reason: reason,
        kind: DeviceRequestChangeKind.cancelled,
      );
      cancelled.add(request);
    }
    return cancelled;
  }

  /// Убирает истёкшие запросы и сообщает о них.
  ///
  /// Вызывается таймером и перед чтением: снимок не должен показать запрос,
  /// который уже нельзя подтвердить.
  void sweep() {
    final at = now;
    final expired = <DeviceRequest>[];
    for (final request in [..._pending.values]) {
      if (at.isBefore(request.expiresAt)) continue;
      _finish(
        request,
        DeviceRequestStatus.expired,
        reason: 'expired',
        kind: DeviceRequestChangeKind.expired,
      );
      expired.add(request);
    }
  }

  /// Запускает таймер истечения при первом запросе.
  void _ensureSweepTimer() {
    if (_sweepTimer != null || sweepInterval <= Duration.zero) return;
    _sweepTimer = Timer.periodic(sweepInterval, (_) => sweep());
  }

  /// Останавливает таймер и закрывает поток. Данные не нужны: реестр живёт
  /// вместе с сервером.
  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    for (final request in [..._pending.values]) {
      _finish(
        request,
        DeviceRequestStatus.cancelled,
        reason: 'disposed',
        kind: DeviceRequestChangeKind.cancelled,
        publish: false,
      );
    }
    _outcomes.clear();
    unawaited(_changes.close());
  }

  /// Ищет уже созданный запрос для идемпотентного повтора.
  ///
  /// Адресат здесь уже выбран резолвером. Payload входит в ключ: два разных
  /// файла или URL в одном чате — разные просьбы, а не повтор.
  DeviceRequest? _findExisting({
    required DeviceRequestAction action,
    required String deviceKey,
    required String? chatId,
    required Map<String, Object?> payload,
  }) {
    // Второй запрос с тем же адресатом, действием, чатом и payload почти
    // всегда означает повтор потерянного ответа. Вторая карточка только
    // запутала бы пользователя, поэтому возвращаем первый ожидающий запрос.
    for (final request in _pending.values) {
      if (request.action != action) continue;
      if (request.chatId != chatId) continue;
      if (request.deviceKey != deviceKey) continue;
      if (!_deepEquals(request.payload, payload)) continue;
      return request;
    }
    return null;
  }

  /// Выбирает устройство через резолвер и различает причины отказа.
  DeviceRequestTargetResult _resolve({
    required DeviceRequestCapability capability,
    required String? deviceKey,
    required String? deviceHint,
  }) {
    final resolver = resolveTarget;
    if (resolver == null) {
      return const DeviceRequestTargetResult.failure(
        DeviceRequestProblem.noCapableDevice,
      );
    }
    return resolver(
      DeviceRequestTargetQuery(
        capability: capability,
        deviceKey: deviceKey,
        deviceHint: deviceHint,
      ),
    );
  }

  /// Завершает запрос ровно один раз.
  void _finish(
    DeviceRequest request,
    DeviceRequestStatus status, {
    Map<String, Object?>? result,
    String? reason,
    required DeviceRequestChangeKind kind,
    bool publish = true,
  }) {
    if (_pending.remove(request.id) == null) return;
    request
      ..status = status
      ..resolvedAt = now
      ..result = result
      ..reason = reason;
    _completed[request.id] = request;
    while (_completed.length > _maxCompleted) {
      _completed.remove(_completed.keys.first);
    }
    final completer = _outcomes.remove(request.id);
    if (completer != null && !completer.isCompleted) {
      completer.complete(DeviceRequestOutcome(request));
    }
    if (publish) _publish(request, kind);
  }

  Future<DeviceRequestOutcome> _outcomeFor(DeviceRequest request) {
    final pending = _outcomes[request.id];
    if (pending != null) return pending.future;
    if (request.status == DeviceRequestStatus.pending) {
      final completer = Completer<DeviceRequestOutcome>();
      _outcomes[request.id] = completer;
      return completer.future;
    }
    return Future<DeviceRequestOutcome>.value(DeviceRequestOutcome(request));
  }

  void _publish(DeviceRequest request, DeviceRequestChangeKind kind) {
    _revision++;
    if (_changes.isClosed) return;
    _changes.add(
      DeviceRequestChange(request: request, kind: kind, revision: _revision),
    );
  }

  /// Ограничивает срок разумным окном. Слишком короткий срок не даёт
  /// пользователю увидеть карточку, слишком длинный превращает её в сюрприз.
  Duration _clampLifetime(Duration value) {
    const minimum = Duration(seconds: 5);
    const maximum = Duration(minutes: 10);
    if (value < minimum) return minimum;
    if (value > maximum) return maximum;
    return value;
  }

  static String _normalizeTitle(String value) {
    final line = value.replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ').trim();
    if (line.characters.length <= maxTitleChars) return line;
    return line.characters.take(maxTitleChars).toString().trim();
  }

  /// Проверяет, что payload — небольшой JSON-объект.
  ///
  /// Вложенные значения не кодируются повторно: сюда приходит уже разобранный
  /// JSON из HTTP или инструмента. Ограничение на строку защищает SSE и push,
  /// а не базу: запросы живут только в памяти.
  static Map<String, Object?> _normalizePayload(Map<String, Object?> payload) {
    if (payload.isEmpty) return const {};
    final encoded = jsonEncode(payload);
    if (encoded.length > maxPayloadChars) {
      throw const DeviceRequestException(DeviceRequestProblem.payloadTooLarge);
    }
    return Map<String, Object?>.unmodifiable(payload);
  }

  /// Сравнивает JSON-значения по содержимому.
  ///
  /// `Map ==` в Dart сравнивает ссылки, а payload при каждом вызове строится
  /// заново. Пакет `collection` не подключён, поэтому обход небольшой: сюда
  /// попадает только уже проверенный по размеру payload.
  static bool _deepEquals(Object? left, Object? right) {
    if (left is Map && right is Map) {
      if (left.length != right.length) return false;
      for (final key in left.keys) {
        if (!right.containsKey(key)) return false;
        if (!_deepEquals(left[key], right[key])) return false;
      }
      return true;
    }
    if (left is List && right is List) {
      if (left.length != right.length) return false;
      for (var i = 0; i < left.length; i++) {
        if (!_deepEquals(left[i], right[i])) return false;
      }
      return true;
    }
    return left == right;
  }

  static String _generateId() => const Uuid().v4();
}
