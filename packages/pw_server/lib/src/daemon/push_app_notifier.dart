import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/notify/push_service.dart';
import 'package:pw_server/src/api/client_session.dart';

/// Отправляет уведомления агента во внешний push-relay.
///
/// Сервис резолвится лениво: DI агента регистрирует [PushService] после
/// регистрации [AppNotifier].
final class PushAppNotifier implements AppNotifier {
  PushAppNotifier(
    this._service, {
    this._clientSessions,
    this.isPaused,
    DevicePushStore Function()? pushDevices,
    ClientDeviceStore Function()? clientDevices,
    ApprovalRisk? Function(String approvalId)? approvalRisk,
    DateTime Function()? now,
    // Имя параметра публичное, а поле приватное: named-параметр с `_` нельзя
    // передать из демона в другой библиотеке. Отсюда ручное присваивание.
    // ignore: prefer_initializing_formals
  }) : _pushDevices = pushDevices,
       // ignore: prefer_initializing_formals, named-параметр без `_` нельзя передать в приватное поле
       _clientDevices = clientDevices,
       // ignore: prefer_initializing_formals, named-параметр без `_` нельзя передать в приватное поле
       _approvalRisk = approvalRisk,
       _now = now ?? DateTime.now;

  final PushService Function() _service;
  final ClientSessionRegistry? _clientSessions;

  /// Ленивый реестр адресных push-настроек.
  ///
  /// Колбэк, а не объект: notifier регистрируется до сборки агента, а реестр
  /// зависит от базы и защищённого хранилища. При отсутствии реестра работает
  /// прежний общий push — так старые сборки и узкие тесты не ломаются.
  final DevicePushStore Function()? _pushDevices;

  /// Ленивый реестр устройств.
  ///
  /// Нужен ради сохранённого манифеста возможностей: push часто уходит
  /// устройству без живой сессии, и без записи нельзя решить, отправлять ли
  /// ему кнопки подтверждения и полный текст. Отсутствие реестра сохраняет
  /// прежнее поведение.
  final ClientDeviceStore Function()? _clientDevices;

  /// Ленивый поиск риска ожидающего подтверждения.
  ///
  /// Нужен, чтобы не обещать кнопку approve устройству, которое сервер всё
  /// равно отклонит: опасное действие принимается только от сопряжённого
  /// устройства. Колбэк ленивый по той же причине, что и реестры: notifier
  /// создаётся до сборки агента. `null` возвращается для уже закрытой карточки.
  final ApprovalRisk? Function(String approvalId)? _approvalRisk;

  /// Часы для выбора активных устройств и тихих часов.
  ///
  /// В тестах подменяются, чтобы не зависеть от реального времени.
  final DateTime Function() _now;

  /// Действует ли сейчас общая пауза уведомлений.
  ///
  /// Проверка читает состояние сервиса внимания, а не настройку с диска:
  /// уведомление приходит на каждый шаг хода, и лишний запрос к базе здесь
  /// не нужен. Колбэк ленивый: при создании демона агент ещё не собран.
  final bool Function()? isPaused;

  @override
  Future<void> notify({
    required AgentNoticeKind kind,
    required String chatTitle,
    String? detail,
    String? profileId,
    String? chatId,
    String? approvalId,
    String? questionId,
    String? noticeId,
  }) async {
    // Общая пауза выключает уведомления на всех устройствах. Событие не
    // теряется: чат, карточка и непрочитанное остаются, а после паузы
    // приходит один дайджест.
    if (isPaused?.call() ?? false) return;

    // Опасное действие можно подтвердить только с устройства, которому
    // политика разрешает destructive. В общем (неадресном) режиме неизвестно,
    // какие устройства получат уведомление и какие у них права, поэтому
    // approve для опасной карточки не обещаем никому. Безопасные
    // подтверждения остаются с approve, как раньше: отказ доступен всегда, а
    // устройство с политикой `none` всё равно получит его от сервера.
    final destructive = _isDestructiveApproval(kind, approvalId);
    final broadcastApprovalAllowed = !destructive;

    final store = _pushDevices?.call();
    if (store == null) {
      // Старый режим: relay сам рассылает общий токен. Подавляем push только
      // там, где пользователь действительно смотрит чат. Открытое, но давно
      // забытое окно больше не подавляет уведомление. Конец ленты тоже
      // важен: при прокрутке вверх новое сообщение ещё не видно.
      if (_clientSessions?.hasVisibleChat(chatId) ?? false) return;
      return _service().notify(
        kind: kind,
        chatTitle: chatTitle,
        detail: detail,
        profileId: profileId,
        chatId: chatId,
        approvalId: approvalId,
        questionId: questionId,
        noticeId: noticeId,
        approvalActionsAllowed: broadcastApprovalAllowed,
      );
    }

    final registrations = await store.list();
    // Политику можно сохранить до того, как платформа выдаст токен. Такая
    // запись без `tokenUpdatedAt` ещё не означает адресный режим: иначе
    // первое же изменение настроек выключило бы push для всех старых
    // клиентов, у которых токена нет вовсе.
    final targeted = registrations.any(
      (registration) => registration.tokenUpdatedAt != null,
    );
    if (!targeted) {
      // Ни один клиент ещё не регистрировал токен: сохраняем прежнее
      // поведение, иначе старые клиенты потеряли бы уведомления после
      // обновления сервера.
      if (_clientSessions?.hasVisibleChat(chatId) ?? false) return;
      return _service().notify(
        kind: kind,
        chatTitle: chatTitle,
        detail: detail,
        profileId: profileId,
        chatId: chatId,
        approvalId: approvalId,
        questionId: questionId,
        noticeId: noticeId,
        approvalActionsAllowed: broadcastApprovalAllowed,
      );
    }

    final at = _now().toUtc();
    final targets = await store.targets();
    final devicesByKey = await _devicesByKey();
    // Получатели группируются по манифесту: payload уходит один раз на группу.
    // Иначе телефон без кнопок подтверждения получил бы их, потому что
    // десктоп в той же рассылке умеет их показывать. Для подтверждений группа
    // дополнительно делится по политике устройства: `none` получает только
    // deny и «открыть», `safe` — approve только для безопасных действий.
    final groups = <(DeviceCapabilities?, bool), List<String>>{};
    for (final target in targets) {
      final registration = target.registration;
      if (!registration.allows(kind, at)) continue;
      // Планшет на столе — доска состояния, а не адресат уведомлений.
      // Устройство без живых монитор-сессий остаётся адресатом: оно может
      // быть просто офлайн.
      if (_clientSessions?.isMonitorOnlyDevice(registration.deviceId) ??
          false) {
        continue;
      }
      // Устройство, которое прямо сейчас видит конец этого чата, не должно
      // получить push: остальные устройства при этом остаются адресатами.
      if (_clientSessions?.hasVisibleChatOnDevice(
            registration.deviceId,
            chatId,
          ) ??
          false) {
        continue;
      }
      final device = devicesByKey[registration.deviceId];
      // Живые сессии устройства объединяются: телефон и открытая на нём
      // вторая вкладка не должны отнимать друг у друга действия, а предел
      // payload берётся самым строгим. Офлайн-устройство использует
      // последний сохранённый манифест.
      final capabilities =
          _clientSessions?.effectiveCapabilitiesOfDevice(
            registration.deviceId,
          ) ??
          device?.capabilities;
      // Политику берём из реестра: она обновляется при сопряжении, отзыве и
      // явном изменении и живёт дольше сессий. Неизвестное устройство
      // считается `none` и не получает approve.
      final policy = device?.approvalPolicy ?? DeviceApprovalPolicy.none;
      final canApprove =
          kind != AgentNoticeKind.approvalNeeded ||
          (destructive
              ? policy.allowsDestructiveApprovals
              : policy.allowsApprovals);
      groups
          .putIfAbsent((capabilities, canApprove), () => [])
          .add(target.token);
    }
    if (groups.isEmpty) return;
    for (final entry in groups.entries) {
      if (entry.value.isEmpty) continue;
      await _service().notify(
        kind: kind,
        chatTitle: chatTitle,
        detail: detail,
        profileId: profileId,
        chatId: chatId,
        approvalId: approvalId,
        questionId: questionId,
        noticeId: noticeId,
        capabilities: entry.key.$1,
        approvalActionsAllowed: entry.key.$2,
        deviceTokens: entry.value,
      );
    }
  }

  /// Опасное ли подтверждение ждёт решения.
  ///
  /// Риск читается из живой карточки на агенте, а не из уведомления: так push
  /// и серверное решение используют один источник истины. Закрытая карточка
  /// даёт `null` и не ограничивает получателей.
  bool _isDestructiveApproval(AgentNoticeKind kind, String? approvalId) {
    if (kind != AgentNoticeKind.approvalNeeded) return false;
    final id = approvalId;
    if (id == null || id.isEmpty) return false;
    return _approvalRisk?.call(id) == ApprovalRisk.destructive;
  }

  /// Сохранённые устройства по ключу реестра.
  ///
  /// Нужны манифест возможностей и признак доверия: push часто уходит
  /// устройству без живой сессии. Ошибка хранилища не должна лишать
  /// пользователя уведомления: в этом случае карта пустая, и явно
  /// недоверенные устройства определяются по отсутствию записи.
  Future<Map<String, ClientDevice>> _devicesByKey() async {
    final store = _clientDevices?.call();
    if (store == null) return const {};
    try {
      final devices = await store.list();
      return {for (final device in devices) device.id: device};
    } on Object {
      return const {};
    }
  }

  /// Отменяет уведомление в relay по устойчивому ключу.
  ///
  /// Карточку могли закрыть на любом устройстве; отмена уходит на все
  /// устройства с активным токеном, независимо от политики и тихих часов:
  /// уведомление могло быть доставлено до того, как устройство ушло в тихий
  /// режим. Устройство без такой строки просто ничего не сделает.
  @override
  Future<void> cancel(String noticeId) async {
    final store = _pushDevices?.call();
    if (store == null) return _service().cancel(noticeId);
    final registrations = await store.list();
    final targeted = registrations.any(
      (registration) => registration.tokenUpdatedAt != null,
    );
    if (!targeted) return _service().cancel(noticeId);
    final targets = await store.targets();
    final tokens = [for (final target in targets) target.token];
    return _service().cancel(noticeId, deviceTokens: tokens);
  }

  /// Бейдж рисует устройство-получатель по полю `badge` в push payload.
  /// У сервера нет своей иконки, поэтому здесь обновлять нечего.
  @override
  Future<void> setUnreadCount(int count) => Future<void>.value();
}
