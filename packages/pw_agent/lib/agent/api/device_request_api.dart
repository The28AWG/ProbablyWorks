import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/device_request.dart';

/// Запрос агента к этому устройству в снимке и событии.
///
/// Это именно предложение пользователю: [destructive] означает, что сервер
/// допустит выполнение только с доверенного устройства, а решение всё равно
/// принимает человек на карточке.
final class DeviceRequestView {
  const DeviceRequestView({
    required this.id,
    required this.action,
    required this.targetCapability,
    required this.deviceId,
    required this.deviceName,
    required this.title,
    required this.payload,
    required this.destructive,
    required this.status,
    required this.createdAt,
    required this.expiresAt,
    this.chatId,
    this.origin,
    this.resolvedAt,
    this.result,
    this.reason,
    this.revision = 0,
  });

  final String id;
  final DeviceRequestAction action;
  final DeviceRequestCapability targetCapability;

  /// Ключ устройства, которому адресован запрос. Совпадает с текущим
  /// устройством, иначе карточка бы не пришла.
  final String deviceId;

  final String deviceName;
  final String? chatId;
  final String title;
  final Map<String, Object?> payload;
  final bool destructive;
  final DeviceRequestStatus status;
  final ActionOrigin? origin;
  final DateTime createdAt;
  final DateTime expiresAt;
  final DateTime? resolvedAt;
  final Map<String, Object?>? result;
  final String? reason;

  /// Ревизия снимка запросов. По ней клиент отбрасывает устаревший ответ.
  final int revision;

  /// Запрос ещё ждёт решения к моменту [at].
  bool isPendingAt(DateTime at) => status.isPending && at.isBefore(expiresAt);

  /// Разбирает запрос из снимка или SSE.
  ///
  /// Неизвестное действие или возможность означает, что новый сервер прислал
  /// поверхность, которую эта сборка не умеет показывать. Такой запрос
  /// пропускается, а не показывается пустой карточкой. Статус и риск
  /// неизвестных значений не получают: по умолчанию это ожидание и `false`.
  static DeviceRequestView? fromJson(Object? raw, {int revision = 0}) {
    if (raw is! Map) return null;
    final id = raw['requestId'];
    if (id is! String || id.isEmpty) return null;
    final action = DeviceRequestAction.parse(raw['action']);
    final capability = DeviceRequestCapability.parse(raw['targetCapability']);
    if (action == null || capability == null) return null;
    final createdAt = _date(raw['createdAt']);
    final expiresAt = _date(raw['expiresAt']);
    if (createdAt == null || expiresAt == null) return null;
    return DeviceRequestView(
      id: id,
      action: action,
      targetCapability: capability,
      deviceId: _string(raw['deviceId']),
      deviceName: _string(raw['deviceName']),
      chatId: _optionalString(raw['chatId']),
      title: _string(raw['title']),
      payload: _map(raw['payload']),
      destructive: raw['destructive'] == true,
      status: _status(raw['status']),
      origin: ActionOrigin.fromJson(raw['origin']),
      createdAt: createdAt,
      expiresAt: expiresAt,
      resolvedAt: _date(raw['resolvedAt']),
      result: raw['result'] is Map ? _map(raw['result']) : null,
      reason: _optionalString(raw['reason']),
      revision: raw['revision'] is num
          ? (raw['revision'] as num).toInt()
          : revision,
    );
  }

  static DeviceRequestStatus _status(Object? value) {
    for (final status in DeviceRequestStatus.values) {
      if (status.name == value) return status;
    }
    return DeviceRequestStatus.pending;
  }

  static String _string(Object? value) => value is String ? value : '';

  static String? _optionalString(Object? value) {
    if (value is! String || value.isEmpty) return null;
    return value;
  }

  static Map<String, Object?> _map(Object? value) {
    if (value is! Map) return const {};
    return {
      for (final entry in value.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }

  static DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value) : null;
}

/// Снимок запросов, адресованных этому устройству.
final class DeviceRequestSnapshot {
  const DeviceRequestSnapshot({this.pending = const [], this.revision = 0});

  final List<DeviceRequestView> pending;
  final int revision;

  /// Первый ожидающий запрос для карточки оболочки.
  DeviceRequestView? get current => pending.isEmpty ? null : pending.first;
}

/// Событие запроса к устройству из SSE.
///
/// Запрос и его итог приходят только адресованному устройству: остальные окна
/// не должны показывать чужую карточку и не должны знать, что агент просил.
sealed class DeviceRequestEvent {
  const DeviceRequestEvent({required this.revision});

  final int revision;
}

/// Устройству предложено действие. Требует решения пользователя.
final class DeviceRequested extends DeviceRequestEvent {
  const DeviceRequested(this.request, {required super.revision});

  final DeviceRequestView request;
}

/// Запрос закрыт: подтверждён, отклонён, истёк или снят.
final class DeviceRequestResolved extends DeviceRequestEvent {
  const DeviceRequestResolved(this.request, {required super.revision});

  final DeviceRequestView request;
}

/// API запросов агента к конкретному устройству.
///
/// Отдельный интерфейс: старый демон не знает маршрутов
/// `/client/device-requests`. Наличие интерфейса не обещает поддержку —
/// решает [supportsDeviceRequests].
abstract interface class ClientDeviceRequestsApi {
  /// Умеет ли подключённый сервер адресные запросы к устройству.
  ///
  /// false — старый демон или встроенный агент: карточка не показывается, а
  /// остальные поверхности работают как раньше.
  bool get supportsDeviceRequests;

  /// События запросов: новый запрос и его итог.
  Stream<DeviceRequestEvent> get deviceRequestEvents;

  /// Читает снимок запросов этого устройства.
  ///
  /// Нужен после переподключения: событие могло прийти, пока SSE был закрыт.
  Future<DeviceRequestSnapshot> refreshDeviceRequests();

  /// Подтверждает запрос. Вызывать должен экран адресованного устройства.
  ///
  /// [result] — небольшой результат, который сервер вернёт агенту. Например,
  /// устройство сообщает, что diff открыт.
  Future<void> acceptDeviceRequest(
    String requestId, {
    Map<String, Object?> result = const {},
  });

  /// Отклоняет запрос. Отказ доступен с любого экрана устройства.
  Future<void> declineDeviceRequest(String requestId, {String? reason});
}
