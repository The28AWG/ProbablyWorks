import 'dart:convert';

import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Возможность устройства, которой адресован запрос агента.
///
/// Это тот же манифест, что и [DeviceCapabilities], но в виде одного имени:
/// запрос выбирает не устройство вообще, а поверхность, которую оно умеет
/// показать. Возможность описывает интерфейс, а не разрешение: даже устройство
/// с `diffView` сначала показывает карточку и ждёт решения пользователя.
enum DeviceRequestCapability {
  diffView,
  terminal,
  camera,
  voice,
  approvalActions,
  readState,
  handoff,
  workspace,
  follow;

  /// Имя в протоколе совпадает с полем манифеста.
  String get wireName => name;

  /// Разбирает имя возможности из запроса. Неизвестное значение — `null`:
  /// сервер отвечает ошибкой, а не угадывает поверхность.
  static DeviceRequestCapability? parse(Object? value) {
    for (final capability in values) {
      if (capability.name == value) return capability;
    }
    return null;
  }

  /// Умеет ли устройство эту поверхность по своему манифесту.
  ///
  /// [capabilities] равен `null` у старого клиента, который манифест не
  /// присылал. Для нового адресного события это означает «не умеет»:
  /// старый экран не покажет карточку, а отправлять ему запрос бессмысленно.
  bool isSupportedBy(DeviceCapabilities? capabilities) {
    if (capabilities == null) return false;
    return switch (this) {
      DeviceRequestCapability.diffView => capabilities.diffView,
      DeviceRequestCapability.terminal => capabilities.terminal,
      DeviceRequestCapability.camera => capabilities.camera,
      DeviceRequestCapability.voice => capabilities.voice,
      DeviceRequestCapability.approvalActions => capabilities.approvalActions,
      DeviceRequestCapability.readState => capabilities.readState,
      DeviceRequestCapability.handoff => capabilities.handoff,
      DeviceRequestCapability.workspace => capabilities.workspace,
      DeviceRequestCapability.follow => capabilities.follow,
    };
  }
}

/// Что именно агент просит сделать на устройстве.
///
/// Список закрыт намеренно: действие определяет обязательную возможность и
/// уровень риска на сервере, а не в тексте модели. Свободная строка позволила
/// бы агенту назвать destructive-действие безопасным и обойти проверку
/// доверенного устройства.
enum DeviceRequestAction {
  /// Показать unified diff в карточке или на экране чата.
  openDiff(DeviceRequestCapability.diffView),

  /// Открыть файл на устройстве, обычно рядом с diff.
  openFile(DeviceRequestCapability.diffView),

  /// Сделать снимок камерой устройства.
  screenshot(DeviceRequestCapability.camera),

  /// Показать запрос подтверждения на этом устройстве.
  ///
  /// Это destructive-действие: само подтверждение не меняет файлы, но даёт
  /// агенту право продолжить опасный шаг, поэтому запрос уходит только
  /// устройству с политикой подтверждений, разрешающей destructive.
  confirm(DeviceRequestCapability.approvalActions, destructive: true),

  /// Открыть терминал запуска.
  ///
  /// Открытие терминала само по себе не команда, но даёт ввод в живой PTY,
  /// поэтому требует устройства с политикой, разрешающей destructive, так же,
  /// как destructive-карточка.
  openTerminal(DeviceRequestCapability.terminal, destructive: true);

  const DeviceRequestAction(this.capability, {this.destructive = false});

  /// Возможность, без которой устройство не сможет выполнить действие.
  final DeviceRequestCapability capability;

  /// Действие требует доверенного устройства с политикой destructive и
  /// явного подтверждения.
  final bool destructive;

  /// Разбирает действие из запроса. Неизвестное значение — `null`.
  static DeviceRequestAction? parse(Object? value) {
    for (final action in values) {
      if (action.name == value) return action;
    }
    return null;
  }
}

/// Состояние запроса агента к устройству.
enum DeviceRequestStatus {
  /// Ждёт решения пользователя на целевом устройстве.
  pending,

  /// Пользователь подтвердил запрос на устройстве.
  accepted,

  /// Пользователь отклонил запрос или закрыл карточку.
  declined,

  /// Срок истёк: подтверждать уже нечего.
  expired,

  /// Запрос снят агентом, устройством или вместе с чатом.
  cancelled;

  /// Запрос ещё ждёт ответа. Срок проверяется у самого запроса.
  bool get isPending => this == pending;
}

/// Причина, по которой запрос не удалось создать или принять.
///
/// Домен не знает HTTP-кодов: сервер переводит причину в код ошибки, а
/// интерфейс — в текст.
enum DeviceRequestProblem {
  /// Действие неизвестно или несовместимо с заявленной возможностью.
  invalidAction,

  /// Ни одно живое устройство не объявило нужную возможность.
  noCapableDevice,

  /// Указанное устройство не найдено в реестре.
  deviceNotFound,

  /// Указанное устройство известно, но сейчас не в сети.
  deviceOffline,

  /// Устройство не объявило возможность, которой адресован запрос.
  capabilityUnsupported,

  /// Destructive-запрос адресован недоверенному устройству.
  untrustedDevice,

  /// Устройство доверенное, но его политика не разрешает destructive.
  destructiveForbidden,

  /// Запрос уже закрыт другим решением.
  alreadyResolved,

  /// Полезная нагрузка или заголовок не помещаются в предел.
  payloadTooLarge,

  /// Запрос адресован не тому устройству.
  wrongDevice,
}

/// Запрос агента к конкретному устройству.
///
/// Запрос — предложение пользователю, а не удалённая команда. Пока он
/// `pending`, устройство показывает карточку; после подтверждения или отказа
/// результат уходит агенту. [id] устойчив: повтор с тем же значением не
/// создаёт второе действие.
final class DeviceRequest {
  DeviceRequest({
    required this.id,
    required this.action,
    required this.capability,
    required this.deviceKey,
    required this.deviceName,
    required this.title,
    required this.payload,
    required this.destructive,
    required this.origin,
    required this.createdAt,
    required this.expiresAt,
    this.chatId,
    this.status = DeviceRequestStatus.pending,
  });

  /// Непрозрачный id запроса. Его видят агент и устройство.
  final String id;

  final DeviceRequestAction action;

  /// Возможность, которую объявило выбранное устройство.
  final DeviceRequestCapability capability;

  /// Ключ устройства, которому адресован запрос.
  final String deviceKey;

  /// Имя устройства на момент запроса: карточка не должна зависеть от того,
  /// успел ли экран загрузить реестр.
  final String deviceName;

  /// Чат, к которому относится запрос. `null` — запрос не привязан к чату.
  final String? chatId;

  /// Короткий заголовок карточки, уже очищенный от переводов строк.
  final String title;

  /// Небольшая полезная нагрузка: путь, diff, url. Предел проверяет сервис.
  final Map<String, Object?> payload;

  /// Запрос требует доверенного устройства и явного подтверждения.
  final bool destructive;

  /// Кто и откуда попросил устройство. Для агентского запроса актор —
  /// [ActionActor.agent].
  final ActionOrigin origin;

  final DateTime createdAt;
  final DateTime expiresAt;

  DeviceRequestStatus status;

  /// Когда запрос закрылся. `null`, пока он ждёт ответа.
  DateTime? resolvedAt;

  /// Результат, который устройство вернуло агенту. Содержимое небольшое и
  /// не является секретом: ключи и пароли в него не попадают.
  Map<String, Object?>? result;

  /// Причина отказа, отмены или истечения.
  String? reason;

  /// Запрос ещё ждёт ответа к моменту [at] и не истёк.
  bool isPendingAt(DateTime at) => status.isPending && at.isBefore(expiresAt);

  /// JSON для SSE и HTTP.
  Map<String, Object?> toJson() => {
    'requestId': id,
    'action': action.name,
    'targetCapability': capability.wireName,
    'deviceId': deviceKey,
    'deviceName': deviceName,
    'chatId': ?chatId,
    'title': title,
    'payload': payload,
    'destructive': destructive,
    'status': status.name,
    'origin': origin.toJson(),
    'createdAt': createdAt.toUtc().toIso8601String(),
    'expiresAt': expiresAt.toUtc().toIso8601String(),
    if (resolvedAt != null) 'resolvedAt': resolvedAt!.toUtc().toIso8601String(),
    if (result != null) 'result': result,
    if (reason != null) 'reason': reason,
  };
}

/// Живое устройство, которому можно адресовать запрос.
///
/// [capabilities] равен `null` только в списке устройств для агента: такое
/// устройство нельзя выбрать адресатом, но полезно показать, что оно есть и
/// почему не подходит.
final class DeviceRequestTarget {
  const DeviceRequestTarget({
    required this.deviceKey,
    required this.deviceName,
    required this.capabilities,
    required this.trusted,
    this.mayApproveDestructive = false,
  });

  final String deviceKey;
  final String deviceName;

  /// Манифест живого устройства. `null` — старый клиент без манифеста.
  final DeviceCapabilities? capabilities;

  /// У устройства есть доверенная сессия или запись в реестре.
  ///
  /// Доверие означает сопряжение, а не право на опасные действия: его
  /// недостаточно для destructive-запроса.
  final bool trusted;

  /// Устройству разрешено подтверждать destructive-действия.
  ///
  /// Это `trusted` вместе с политикой подтверждений устройства. Отдельное поле
  /// нужно потому, что сопряжённое по коду устройство получает политику `safe`
  /// и не должно подтверждать опасный шаг. Значение по умолчанию `false`:
  /// забыть его выставить безопасно, ошибиться в сторону разрешения — нет.
  final bool mayApproveDestructive;

  /// Умеет ли устройство запрошенную поверхность.
  bool supports(DeviceRequestCapability capability) =>
      capability.isSupportedBy(capabilities);
}

/// Что сервер знает о живом устройстве для выбора адресата.
final class DeviceRequestTargetQuery {
  const DeviceRequestTargetQuery({
    required this.capability,
    this.deviceKey,
    this.deviceHint,
  });

  /// Возможность, без которой запрос исполнить нельзя.
  final DeviceRequestCapability capability;

  /// Точный ключ устройства, если адресат назван явно.
  final String? deviceKey;

  /// Подстрока имени или ключа для выбора устройства человеком.
  ///
  /// Модель не обязана знать точный `clientId`: «десктоп» или «MacBook» —
  /// достаточная подсказка, а сервер сам проверяет уникальность и возможность.
  final String? deviceHint;
}

/// Результат выбора адресата.
final class DeviceRequestTargetResult {
  const DeviceRequestTargetResult.found(DeviceRequestTarget this.target)
    : problem = null;

  const DeviceRequestTargetResult.failure(DeviceRequestProblem this.problem)
    : target = null;

  final DeviceRequestTarget? target;
  final DeviceRequestProblem? problem;

  bool get isFound => target != null;
}

/// Как сервер находит живое устройство под запрос.
///
/// Реализация живёт рядом с реестром сессий: сам сервис запросов не знает о
/// `ClientSessionRegistry`, чтобы не тянуть HTTP-слой в домен агента.
typedef DeviceRequestTargetResolver = DeviceRequestTargetResult Function(
  DeviceRequestTargetQuery query,
);

/// Список живых устройств для инструмента `device_list`.
typedef DeviceRequestTargetLister = List<DeviceRequestTarget> Function();

/// Изменение запроса для SSE и подписчиков сервиса.
enum DeviceRequestChangeKind {
  requested,
  accepted,
  declined,
  expired,
  cancelled,
}

/// Событие жизненного цикла запроса.
final class DeviceRequestChange {
  const DeviceRequestChange({
    required this.request,
    required this.kind,
    required this.revision,
  });

  final DeviceRequest request;
  final DeviceRequestChangeKind kind;

  /// Монотонная ревизия сервиса: клиент отбрасывает устаревший снимок.
  final int revision;
}

/// Итог запроса, который получает агент.
final class DeviceRequestOutcome {
  const DeviceRequestOutcome(this.request);

  final DeviceRequest request;

  DeviceRequestStatus get status => request.status;

  /// Пользователь подтвердил запрос.
  bool get accepted => status == DeviceRequestStatus.accepted;

  /// Результат, который вернуло устройство.
  Map<String, Object?>? get result => request.result;

  /// Причина отказа, отмены или истечения.
  String? get reason => request.reason;

  /// Короткий текст для инструмента агента: модель не должна выводить итог из
  /// одного поля `status` и терять причину.
  String get summary {
    final suffix = reason == null || reason!.isEmpty ? '' : ': $reason';
    final payload = result;
    if (payload != null && payload.isNotEmpty) {
      return '${status.name}$suffix ${jsonEncode(payload)}';
    }
    return '${status.name}$suffix';
  }
}

/// Созданный запрос и будущий итог.
final class DeviceRequestStart {
  const DeviceRequestStart(this.request, this.outcome);

  final DeviceRequest request;
  final Future<DeviceRequestOutcome> outcome;
}
