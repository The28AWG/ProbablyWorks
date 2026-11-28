import 'package:pw_agent/agent/api/device_push_store.dart';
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
    DateTime Function()? now,
    // Имя параметра публичное, а поле приватное: named-параметр с `_` нельзя
    // передать из демона в другой библиотеке. Отсюда ручное присваивание.
    // ignore: prefer_initializing_formals
  }) : _pushDevices = pushDevices,
       _now = now ?? DateTime.now;

  final PushService Function() _service;
  final ClientSessionRegistry? _clientSessions;

  /// Ленивый реестр адресных push-настроек.
  ///
  /// Колбэк, а не объект: notifier регистрируется до сборки агента, а реестр
  /// зависит от базы и защищённого хранилища. При отсутствии реестра работает
  /// прежний общий push — так старые сборки и узкие тесты не ломаются.
  final DevicePushStore Function()? _pushDevices;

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
      );
    }

    final at = _now().toUtc();
    final targets = await store.targets();
    final tokens = <String>[];
    for (final target in targets) {
      final registration = target.registration;
      if (!registration.allows(kind, at)) continue;
      // Устройство, которое прямо сейчас видит конец этого чата, не должно
      // получить push: остальные устройства при этом остаются адресатами.
      if (_clientSessions?.hasVisibleChatOnDevice(
            registration.deviceId,
            chatId,
          ) ??
          false) {
        continue;
      }
      tokens.add(target.token);
    }
    if (tokens.isEmpty) return;
    return _service().notify(
      kind: kind,
      chatTitle: chatTitle,
      detail: detail,
      profileId: profileId,
      chatId: chatId,
      approvalId: approvalId,
      questionId: questionId,
      noticeId: noticeId,
      deviceTokens: tokens,
    );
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
