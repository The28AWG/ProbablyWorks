/// Короткоживущее разрешение на добавление файла или текста в черновик чата.
///
/// Это не токен доступа: [url] открывает лёгкую страницу, которая умеет
/// только дополнить конкретный черновик. Разрешение живёт минуты, не даёт
/// читать чат и заканчивается вместе с окном на рабочем устройстве. Секрет
/// лежит только во фрагменте ссылки, поэтому не попадает в журналы сервера.
final class CompanionUploadGrant {
  const CompanionUploadGrant({
    required this.id,
    required this.url,
    required this.code,
    required this.expiresAt,
    required this.maxBytes,
    required this.maxAttachments,
    required this.allowText,
    required this.allowAttachments,
  });

  /// Непрозрачный id окна: по нему рабочий экран отзывает разрешение.
  final String id;

  /// Ссылка для QR. Секрет и короткий код находятся во фрагменте (`#`).
  final String url;

  /// Короткий код, который телефон показывает рядом с названием чата.
  ///
  /// Пользователь сравнивает его с кодом на рабочем экране: подменённый QR
  /// уведёт в другое окно, и коды не совпадут.
  final String code;

  final DateTime expiresAt;

  /// Предел одного файла в байтах. Совпадает с лимитом вложений агента.
  final int maxBytes;

  /// Сколько вложений ещё можно добавить в этот черновик.
  final int maxAttachments;

  /// Можно ли добавлять текст (рукописный или надиктованный).
  final bool allowText;

  /// Можно ли загружать файлы и фотографии.
  final bool allowAttachments;
}

/// Окно загрузки закрылось на сервере.
///
/// Причина — `expired`, `revoked`, `completed`, `session_gone` или
/// `chat_deleted`. Диалог с QR должен закрыться: ссылка больше не работает,
/// даже если телефон ещё не успел её открыть.
final class CompanionGrantClosed {
  const CompanionGrantClosed({
    required this.grantId,
    required this.chatId,
    required this.reason,
  });

  /// Id окна, которое закрыло сервер.
  final String grantId;

  /// Чат, к черновику которого было привязано окно.
  final String chatId;

  final String reason;
}

/// Возможность рабочего экрана принимать файлы и текст с телефона.
///
/// Отдельный необязательный контракт: встроенный агент без HTTP-сервера
/// телефону недоступен, поэтому действие «Добавить с телефона» скрыто. Старый
/// демон тоже не умеет маршрут, и экран не должен показывать кнопку, которая
/// заведомо получит 404.
abstract interface class CompanionUploadApi {
  /// Умеет ли подключённый сервер выдавать окно загрузки.
  bool get supportsCompanionUpload;

  /// Закрытия окон загрузки, адресованные этому экрану.
  ///
  /// Сервер присылает событие только представлению, открывшему QR. Диалог
  /// слушает поток и закрывается, чтобы не показывать мёртвую ссылку.
  Stream<CompanionGrantClosed> get closedGrants;

  /// Открывает окно для черновика [chatId].
  ///
  /// Бросает [AgentApiException] с кодом `chat_not_found`, если чат исчез, и
  /// `chat_handed_off`, если управление черновиком уже у другого экрана.
  Future<CompanionUploadGrant> createCompanionGrant(String chatId);

  /// Закрывает окно досрочно. Повторный вызов и уже истёкшее окно безопасны.
  Future<void> revokeCompanionGrant(String grantId);
}
