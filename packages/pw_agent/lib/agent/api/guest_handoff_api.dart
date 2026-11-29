/// Что разрешено гостевому экрану.
///
/// `read` — только смотреть историю чата. `approve` — дополнительно
/// подтверждать или отклонять запросы агента. Писать в чат нельзя ни в одном
/// режиме: это отдельная узкая capability, а не клиентская сессия.
enum GuestHandoffScope {
  read,
  approve;

  /// Разбирает значение из JSON. Неизвестное значение — `null`.
  static GuestHandoffScope? parse(Object? raw) {
    for (final scope in values) {
      if (scope.name == raw) return scope;
    }
    return null;
  }
}

/// Короткоживущая ссылка на один чат для устройства без установленного клиента.
///
/// [url] открывает лёгкую страницу, которая показывает код. Пока пользователь
/// не введёт код на исходном устройстве, доступа нет. Секрет лежит во
/// фрагменте ссылки и не попадает в журналы сервера.
final class GuestHandoffGrant {
  const GuestHandoffGrant({
    required this.id,
    required this.url,
    required this.chatId,
    required this.chatTitle,
    required this.scope,
    required this.expiresAt,
  });

  /// Непрозрачный id записи: по нему доступ подтверждают и отзывают.
  final String id;

  /// Ссылка для QR. Секрет находится во фрагменте (`#`).
  final String url;

  final String chatId;
  final String chatTitle;
  final GuestHandoffScope scope;
  final DateTime expiresAt;
}

/// Изменение состояния гостевой ссылки, адресованное исходному экрану.
sealed class GuestHandoffUpdate {
  const GuestHandoffUpdate({
    required this.grantId,
    required this.chatId,
    required this.reason,
  });

  final String grantId;
  final String chatId;

  /// Причина закрытия или пустая строка для успешного подтверждения.
  final String reason;
}

/// Гостевой экран подтвердил код и получил доступ.
final class GuestHandoffApproved extends GuestHandoffUpdate {
  const GuestHandoffApproved({
    required super.grantId,
    required super.chatId,
    required this.scope,
    required this.deviceName,
    required this.expiresAt,
  }) : super(reason: '');

  final GuestHandoffScope scope;
  final String deviceName;
  final DateTime expiresAt;
}

/// Ссылка больше не действует: истекла, отозвана, чат удалён или исходный
/// экран закрылся.
final class GuestHandoffClosed extends GuestHandoffUpdate {
  const GuestHandoffClosed({
    required super.grantId,
    required super.chatId,
    required super.reason,
  });
}

/// Возможность исходного экрана открыть один чат на неавторизованном устройстве.
///
/// Необязательный контракт: встроенный агент без HTTP-сервера такой ссылки не
/// выдаёт, а старый демон не знает маршрута. Интерфейс в обоих случаях не
/// показывает действие, а не ловит ошибку после нажатия.
abstract interface class GuestHandoffApi {
  /// Умеет ли подключённый сервер выдавать гостевую ссылку.
  bool get supportsGuestHandoff;

  /// Подтверждения и закрытия гостевых ссылок этого экрана.
  Stream<GuestHandoffUpdate> get guestHandoffUpdates;

  /// Открывает ссылку на [chatId] с указанной областью доступа.
  Future<GuestHandoffGrant> createGuestHandoff(
    String chatId,
    GuestHandoffScope scope,
  );

  /// Подтверждает доступ кодом, который показал гостевой экран.
  ///
  /// Бросает [AgentApiException] с кодом `guest_handoff_code_invalid`, если код
  /// не совпал, и `guest_handoff_unavailable`, если ссылка уже закрыта.
  Future<void> confirmGuestHandoff(String grantId, String code);

  /// Закрывает доступ досрочно. Повторный вызов и истёкшая ссылка безопасны.
  Future<void> revokeGuestHandoff(String grantId);
}
