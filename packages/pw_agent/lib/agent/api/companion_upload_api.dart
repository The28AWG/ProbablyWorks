/// Чат, в который окно загрузки разрешает положить контекст.
///
/// Список приходит из окна, а не из общего списка чатов: телефон не получает
/// доступ к остальному API и видит только те чаты, которые пользователь явно
/// отметил на рабочем экране.
final class CompanionUploadChat {
  const CompanionUploadChat({required this.id, required this.title});

  factory CompanionUploadChat.fromJson(Map<String, dynamic> json) =>
      CompanionUploadChat(
        id: '${json['id'] ?? ''}',
        title: '${json['title'] ?? ''}',
      );

  final String id;
  final String title;

  Map<String, dynamic> toJson() => {'id': id, 'title': title};
}

/// Назначение окна загрузки.
enum CompanionUploadMode {
  /// Дополняет один черновик, выбранный при открытии окна.
  draft,

  /// Кладёт цитату или вложение в один из разрешённых чатов. Целевой чат
  /// выбирает телефон, а рабочий экран показывает список до отправки.
  deposit,
}

/// Короткоживущее разрешение на добавление файла или контекста в черновик.
///
/// Это не токен доступа: [url] открывает лёгкую страницу, которая умеет
/// только дополнить выбранный черновик. Разрешение живёт минуты, не даёт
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
    this.mode = CompanionUploadMode.draft,
    this.chats = const [],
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

  /// Режим окна: дополнение одного черновика или выбор чата на телефоне.
  final CompanionUploadMode mode;

  /// Чаты, в которые разрешено положить контекст.
  ///
  /// Пустой список у старого демона: тогда целью остаётся чат, открывший окно,
  /// и выбор на телефоне не показывается.
  final List<CompanionUploadChat> chats;

  /// Можно ли выбрать целевой чат на телефоне.
  bool get canChooseChat =>
      mode == CompanionUploadMode.deposit && chats.length > 1;
}

/// Контекст с телефона принят в один из разрешённых чатов.
///
/// Событие адресовано только представлению, открывшему QR. По нему диалог
/// показывает, в какой чат попал материал: если цель не открыта на этом
/// экране, иначе пользователь не увидел бы подтверждения до перехода в чат.
final class CompanionUploadReceived {
  const CompanionUploadReceived({
    required this.grantId,
    required this.chatId,
    required this.kind,
    this.name,
    this.chars = 0,
  });

  /// Id окна, к которому относится материал.
  final String grantId;

  /// Чат, в который сервер записал контекст.
  final String chatId;

  /// `attachment`, `text`, `url` или `selection`.
  final String kind;

  /// Имя файла для вложения; у текста null.
  final String? name;

  /// Сколько символов текста принято; у вложения 0.
  final int chars;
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

  /// Материал, принятый в один из чатов окна.
  ///
  /// Поток нужен диалогу, чтобы показать, куда именно попал контекст, даже
  /// если целевой чат не открыт на этом экране.
  Stream<CompanionUploadReceived> get receivedUploads;

  /// Открывает окно для черновика [chatId].
  ///
  /// [chatIds] — чаты, в которые телефону разрешено положить контекст. Список
  /// проверяет сервер: чужой чат и чат вне списка получают отказ. [deposit]
  /// включает режим цитаты и выбор целевого чата на телефоне; без него окно
  /// по-прежнему дополняет непосредственно черновик [chatId].
  ///
  /// Бросает [AgentApiException] с кодом `chat_not_found`, если чат исчез, и
  /// `chat_handed_off`, если управление черновиком уже у другого экрана.
  Future<CompanionUploadGrant> createCompanionGrant(
    String chatId, {
    List<String>? chatIds,
    bool deposit = false,
  });

  /// Закрывает окно досрочно. Повторный вызов и уже истёкшее окно безопасны.
  Future<void> revokeCompanionGrant(String grantId);
}
