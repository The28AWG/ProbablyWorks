import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/agent/attachments/attachment_loader_base.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/companion_upload.dart';
import 'package:pw_server/src/api/support/chat_support.dart';
import 'package:pw_server/src/api/support/companion_support.dart';
import 'package:pw_server/src/api/support/handoff_support.dart';

/// Загрузка с телефона: окно, файлы и дописывание черновика.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class CompanionRoutes {
  CompanionRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Открывает окно «Добавить с телефона».
  ///
  /// Секрет и короткий код возвращаются один раз: в реестре лежит только хеш.
  /// Телефон получает узкое разрешение дополнить выбранные черновики, а не
  /// доступ к API. Поэтому окно не заменяет ни Bearer-токен, ни сопряжение
  /// устройства. В режиме `deposit` рабочий экран передаёт список чатов,
  /// которые телефону разрешено видеть и дополнять.
  Future<void> startCompanionGrant(HttpRequest request) async {
    final session = kernel.kRequireHandoffSession(request);
    final body = await kernel.kBody(request);
    final chatId = kernel.kString(body, 'chatId');
    kernel.kRequireChatOwner(request, chatId);
    final chat = await kernel.kBackend.chat(chatId);
    if (chat == null) {
      throw AgentApiException(
        HttpStatus.notFound,
        'chat_not_found',
        'chat $chatId not found',
      );
    }
    final allowText = body['allowText'] != false;
    final allowAttachments = body['allowAttachments'] != false;
    if (!allowText && !allowAttachments) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_companion_scope',
        'the upload link must allow text or attachments',
      );
    }
    final deposit = body['deposit'] == true || body['mode'] == 'deposit';
    final targets = deposit
        ? await _companionTargets(request, primaryId: chatId, body: body)
        : <CompanionUploadChat>[
            CompanionUploadChat(id: chat.id, title: chat.title),
          ];
    final limits = await kernel.kChatApi?.limits() ?? AppLimits.defaults;
    final started = kernel.kCompanionUploads.start(
      chatId: targets.first.id,
      chatTitle: targets.first.title,
      sessionId: session.id,
      maxBytes: limits.attachmentMaxBytes,
      maxAttachments: limits.attachmentsPerMessage,
      allowText: allowText,
      allowAttachments: allowAttachments,
      mode: deposit ? CompanionUploadMode.deposit : CompanionUploadMode.draft,
      targets: targets,
      initialAttachments: chat.draft.attachments.length,
    );
    final window = started.window;
    // Старые загрузки не должны занимать диск вечно: окно — естественная
    // точка, где о них вспомнили.
    kernel.kCompanionStore.sweep();
    kernel.kJson(request.response, HttpStatus.ok, {
      ..._companionJson(window),
      'secret': started.secret,
      'path': '/companion',
      'baseUrl': kernel.companionBaseUrl,
    });
  }

  /// Закрывает окно загрузки. Идемпотентно: уже истёкшее окно не ошибка.
  Future<void> revokeCompanionGrant(HttpRequest request, String id) {
    final session = kernel.kRequireHandoffSession(request);
    final window = kernel.kCompanionUploads.revoke(id, session.id);
    if (window != null) {
      kernel.kEmitCompanionEvent(
        name: 'companionGrantClosed',
        chatId: window.chatId,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': window.chatId,
          'reason': 'revoked',
        },
      );
    }
    kernel.kJson(request.response, HttpStatus.noContent, {});
    return Future<void>.value();
  }

  /// Публичные маршруты страницы компаньона.
  Future<void> routeCompanion(HttpRequest request, List<String> rest) async {
    if (rest.length != 1 || request.method != 'POST') {
      throw const AgentApiException(
        HttpStatus.notFound,
        'not_found',
        'unknown companion endpoint',
      );
    }
    switch (rest.first) {
      case 'claim':
        return _claimCompanionGrant(request);
      case 'upload':
        return _companionUpload(request);
      case 'text':
        return _companionText(request);
      case 'deposit':
        return _companionDeposit(request);
      case 'complete':
        return _companionComplete(request);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown companion endpoint',
    );
  }

  /// Проверяет секрет из QR и отдаёт параметры окна странице телефона.
  Future<void> _claimCompanionGrant(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidCompanionGrant();
    }
    final window = kernel.kCompanionUploads.find(secret);
    if (window == null) throw _invalidCompanionGrant();
    kernel.kJson(request.response, HttpStatus.ok, _companionJson(window));
  }

  /// Принимает файл с телефона и дописывает его во вложения черновика.
  Future<void> _companionUpload(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowAttachments) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_attachments_disabled',
        'this link does not allow attachments',
      );
    }
    final body = await kernel.kBody(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = kernel.kOptionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    final previous = window.recentUploads[receiptKey];
    if (previous != null) {
      final chat = await kernel.kRequireChatApi().chatStore.chat(target.id);
      kernel.kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'attachmentId': previous,
        'chatId': target.id,
        'revision': chat?.draftRevision,
        'attachmentsLeft': window.attachmentsLeft,
      });
      return;
    }
    if (window.attachmentsLeft <= 0) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_limit_reached',
        'no more attachments can be added to this draft',
      );
    }
    final rawName = body['name'];
    final name = rawName is String
        ? _safeCompanionName(rawName)
        : 'attachment-${window.attachmentsUsed + 1}';
    final rawBytes = body['bytes'];
    if (rawBytes is! String || rawBytes.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_attachment',
        'bytes must be a non-empty base64 string',
      );
    }
    Uint8List? decoded;
    try {
      decoded = Uint8List.fromList(base64Decode(rawBytes));
    } on FormatException {
      decoded = null;
    }
    if (decoded == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_attachment',
        'bytes must be valid base64',
      );
    }
    final bytes = decoded;
    if (bytes.length > window.maxBytes) {
      throw AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'attachment_too_large',
        'file must not be larger than ${window.maxBytes} bytes',
      );
    }
    final classified = classifyAttachmentBytes(name, bytes);
    final rawMime = body['mimeType'];
    final mime = rawMime is String && rawMime.isNotEmpty ? rawMime : null;
    final attachmentRef =
        classified.ref ??
        (mime != null && binaryMimeTypes.containsValue(mime)
            ? AttachmentRef(
                name: name,
                mode: AttachmentMode.file,
                mimeType: mime,
                sizeBytes: bytes.length,
              )
            : null);
    if (attachmentRef == null) {
      throw const AgentApiException(
        HttpStatus.unsupportedMediaType,
        'attachment_unsupported',
        'this file type is not supported',
      );
    }
    final attachmentId = await kernel.kCompanionStore.put(bytes);
    final attachment = AttachmentRef(
      id: attachmentId,
      name: attachmentRef.name,
      mode: attachmentRef.mode,
      mimeType: attachmentRef.mimeType,
      sizeBytes: bytes.length,
    );
    try {
      final mutation = await _appendDraftAttachment(
        target.id,
        attachment,
        maxAttachments: window.maxAttachments,
      );
      window.attachmentsUsed++;
      window.rememberUpload(clientUploadId, attachmentId, chatId: target.id);
      kernel
        ..kEmitCompanionEvent(
          name: 'companionUploadReceived',
          chatId: target.id,
          targetSessionId: window.createdBySessionId,
          data: {
            'grantId': window.id,
            'chatId': target.id,
            'kind': 'attachment',
            'name': attachment.name,
            'sizeBytes': attachment.sizeBytes,
            'revision': mutation.revision,
            'attachmentsLeft': window.attachmentsLeft,
          },
        )
        ..kJson(request.response, HttpStatus.ok, {
          'ok': true,
          'attachmentId': attachmentId,
          'chatId': target.id,
          'name': attachment.name,
          'sizeBytes': attachment.sizeBytes,
          'revision': mutation.revision,
          'attachmentsLeft': window.attachmentsLeft,
        });
    } on Object {
      // Черновик не принял вложение: файл не должен остаться сиротой.
      await kernel.kCompanionStore.delete(attachmentId);
      rethrow;
    }
  }

  /// Принимает надиктованный или набранный текст и дописывает его в черновик.
  Future<void> _companionText(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowText) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_text_disabled',
        'this link does not allow text',
      );
    }
    final body = await kernel.kBody(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = kernel.kOptionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    if (window.recentUploads.containsKey(receiptKey)) {
      final chat = await kernel.kRequireChatApi().chatStore.chat(target.id);
      kernel.kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'chatId': target.id,
        'revision': chat?.draftRevision,
      });
      return;
    }
    final raw = body['text'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_text',
        'text must be a non-empty string',
      );
    }
    // Текст не маскируем: пользователь должен видеть в черновике то, что
    // продиктовал. Секреты вырезает Redactor при сборке контекста модели.
    final text = raw.trim();
    if (text.length > ApiKernel.kCompanionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'companion_text_too_large',
        'text is too long',
      );
    }
    if (window.textChars + text.length > ApiKernel.kCompanionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_text_limit_reached',
        'the link cannot accept more text',
      );
    }
    final mutation = await _appendDraftText(target.id, text);
    window
      ..textChars += text.length
      ..rememberUpload(clientUploadId, 'text', chatId: target.id);
    kernel
      ..kEmitCompanionEvent(
        name: 'companionUploadReceived',
        chatId: target.id,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': target.id,
          'kind': 'text',
          'chars': text.length,
          'revision': mutation.revision,
        },
      )
      ..kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'chatId': target.id,
        'revision': mutation.revision,
        'textChars': window.textChars,
      });
  }

  /// Принимает контекст с телефона и кладёт его цитатой в выбранный чат.
  ///
  /// Тип (`text`, `url`, `selection`) нужен телефону и событиям, но в черновик
  /// попадает одна и та же цитата: пользователь видит её до отправки и может
  /// отредактировать. Ответ идемпотентен по паре «чат + clientUploadId».
  Future<void> _companionDeposit(HttpRequest request) async {
    final window = _requireCompanionWindow(request);
    if (!window.allowText) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_text_disabled',
        'this link does not allow text',
      );
    }
    final body = await kernel.kBody(request);
    final target = _requireCompanionTarget(window, body);
    final clientUploadId = kernel.kOptionalString(body, 'clientUploadId') ?? '';
    final receiptKey = CompanionUploadWindow.receiptKey(
      target.id,
      clientUploadId,
    );
    if (window.recentUploads.containsKey(receiptKey)) {
      final chat = await kernel.kRequireChatApi().chatStore.chat(target.id);
      kernel.kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'duplicate': true,
        'chatId': target.id,
        'revision': chat?.draftRevision,
      });
      return;
    }
    final raw = body['text'];
    if (raw is! String || raw.trim().isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'empty_text',
        'text must be a non-empty string',
      );
    }
    // Тип не влияет на содержимое черновика, но проверяется: неизвестное
    // значение означает ошибку страницы, а не новый вид контекста.
    final kind = kernel.kOptionalString(body, 'kind') ?? 'text';
    if (kind != 'text' && kind != 'url' && kind != 'selection') {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_deposit_kind',
        'kind must be text, url or selection',
      );
    }
    final text = raw.trim();
    if (text.length > ApiKernel.kCompanionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.requestEntityTooLarge,
        'companion_text_too_large',
        'text is too long',
      );
    }
    if (window.textChars + text.length > ApiKernel.kCompanionMaxTextChars) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_text_limit_reached',
        'the link cannot accept more text',
      );
    }
    final mutation = await _appendDraftDeposit(target.id, text);
    window
      ..textChars += text.length
      ..rememberUpload(clientUploadId, 'deposit', chatId: target.id);
    kernel
      ..kEmitCompanionEvent(
        name: 'companionUploadReceived',
        chatId: target.id,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': target.id,
          'kind': kind,
          'chars': text.length,
          'revision': mutation.revision,
        },
      )
      ..kJson(request.response, HttpStatus.ok, {
        'ok': true,
        'chatId': target.id,
        'kind': kind,
        'revision': mutation.revision,
        'textChars': window.textChars,
      });
  }

  /// Закрывает окно со страницы телефона после добавления материала.
  Future<void> _companionComplete(HttpRequest request) async {
    final body = await kernel.kBody(request);
    final secret = body['secret'];
    if (secret is! String || secret.trim().isEmpty) {
      throw _invalidCompanionGrant();
    }
    final window = kernel.kCompanionUploads.complete(secret);
    if (window == null) throw _invalidCompanionGrant();
    kernel
      ..kEmitCompanionEvent(
        name: 'companionGrantClosed',
        chatId: window.chatId,
        targetSessionId: window.createdBySessionId,
        data: {
          'grantId': window.id,
          'chatId': window.chatId,
          'reason': 'completed',
        },
      )
      ..kJson(request.response, HttpStatus.ok, const {'ok': true});
  }

  /// Окно, на которое указывает заголовок `X-Companion-Grant`.
  CompanionUploadWindow _requireCompanionWindow(HttpRequest request) {
    final secret = request.headers.value('x-companion-grant');
    final window = secret == null
        ? null
        : kernel.kCompanionUploads.find(secret);
    if (window == null) throw _invalidCompanionGrant();
    return window;
  }

  /// Один и тот же ответ для неизвестного, истёкшего и закрытого окна.
  AgentApiException _invalidCompanionGrant() => const AgentApiException(
    HttpStatus.forbidden,
    'companion_grant_invalid',
    'the upload link is invalid or has expired',
  );

  /// Разрешает чат из тела запроса телефона.
  ///
  /// Телефон не может подставить произвольный id: цель должна быть в списке
  /// окна. Дополнительно проверяется передача управления: если чат уже ушёл
  /// другому экрану, окно не пишет в него за спиной владельца.
  CompanionUploadChat _requireCompanionTarget(
    CompanionUploadWindow window,
    Map<String, dynamic> body,
  ) {
    final requested = kernel.kOptionalString(body, 'chatId');
    final chatId = requested ?? window.defaultTarget?.id;
    if (chatId == null) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_no_target',
        'the upload link has no chats left',
      );
    }
    final target = window.targets
        .where((candidate) => candidate.id == chatId)
        .firstOrNull;
    if (target == null) {
      throw const AgentApiException(
        HttpStatus.forbidden,
        'companion_chat_not_allowed',
        'this chat is not allowed by the upload link',
      );
    }
    final owner = kernel.kHandoffs.ownerOf(chatId);
    if (owner != null && owner.ownerSessionId != window.createdBySessionId) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'chat_handed_off',
        'the chat is controlled by another screen',
      );
    }
    return target;
  }

  /// Собирает и проверяет список чатов для окна deposit.
  ///
  /// Основной чат всегда первый: ссылка, открытая из конкретного чата, должна
  /// по умолчанию писать в него. Повторы и пустые id отбрасываются.
  Future<List<CompanionUploadChat>> _companionTargets(
    HttpRequest request, {
    required String primaryId,
    required Map<String, dynamic> body,
  }) async {
    final raw = body['chatIds'];
    final ids = <String>[];
    if (raw == null) {
      ids.add(primaryId);
    } else if (raw is List) {
      for (final item in raw) {
        if (item is! String) {
          throw const AgentApiException(
            HttpStatus.badRequest,
            'bad_field',
            'chatIds must contain strings',
          );
        }
        final id = item.trim();
        if (id.isNotEmpty) ids.add(id);
      }
    } else {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'chatIds must be a list of strings',
      );
    }
    // Основной чат не теряется, даже если клиент прислал только соседей.
    ids
      ..remove(primaryId)
      ..insert(0, primaryId);
    final unique = <String>[];
    for (final id in ids) {
      if (!unique.contains(id)) unique.add(id);
    }
    if (unique.length > ApiKernel.kCompanionMaxTargets) {
      throw AgentApiException(
        HttpStatus.badRequest,
        'too_many_companion_targets',
        'an upload link can target at most $ApiKernel.kCompanionMaxTargets chats',
      );
    }
    final targets = <CompanionUploadChat>[];
    for (final id in unique) {
      kernel.kRequireChatOwner(request, id);
      final chat = await kernel.kBackend.chat(id);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $id not found',
        );
      }
      // Скрытые чаты субагентов и боковые ветки не входят в основной список:
      // окно с телефона не должно открывать к ним запись.
      if (chat.kind != ChatKind.main) {
        throw AgentApiException(
          HttpStatus.badRequest,
          'companion_target_not_main',
          'chat $id is not a main chat',
        );
      }
      targets.add(CompanionUploadChat(id: chat.id, title: chat.title));
    }
    return targets;
  }

  /// Дописывает вложение в текущий черновик, повторяя чтение при конфликте.
  Future<SseCompanionDraftMutation> _appendDraftAttachment(
    String chatId,
    AttachmentRef attachment, {
    required int maxAttachments,
  }) => _mutateCompanionDraft(chatId, (draft) {
    if (draft.attachments.length >= maxAttachments) {
      throw const AgentApiException(
        HttpStatus.conflict,
        'companion_limit_reached',
        'no more attachments can be added to this draft',
      );
    }
    return ChatDraft(
      text: draft.text,
      attachments: [...draft.attachments, attachment],
      mentions: draft.mentions,
    );
  });

  /// Дописывает текст в черновик, не затирая то, что уже набрано на десктопе.
  Future<SseCompanionDraftMutation> _appendDraftText(
    String chatId,
    String text,
  ) => _mutateCompanionDraft(chatId, (draft) {
    final separator = draft.text.isEmpty || draft.text.endsWith('\n')
        ? ''
        : '\n';
    return ChatDraft(
      text: '${draft.text}$separator$text',
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
  });

  /// Дописывает контекст с телефона цитатой.
  ///
  /// Цитата видна в композере и остаётся черновиком: пользователь проверяет её
  /// и отправляет сам. Так контекст не попадает в модель без просмотра, а
  /// многострочный текст не смешивается с набранным на десктопе.
  Future<SseCompanionDraftMutation> _appendDraftDeposit(
    String chatId,
    String text,
  ) => _mutateCompanionDraft(chatId, (draft) {
    final quote = [for (final line in text.split('\n')) '> $line'].join('\n');
    // Цитата должна начинаться с начала строки. Если черновик уже кончается
    // переводом строки, добавляем только пустую строку, а не два перевода.
    final separator = draft.text.isEmpty
        ? ''
        : draft.text.endsWith('\n')
        ? '\n'
        : '\n\n';
    return ChatDraft(
      text: '${draft.text}$separator$quote',
      attachments: draft.attachments,
      mentions: draft.mentions,
    );
  });

  /// Изменяет черновик с ожидаемой ревизией.
  ///
  /// Несколько фото могут прийти подряд: второе чтение после конфликта
  /// увидит первое. Ограничение попыток не даёт живому набору текста на
  /// десктопе крутить бесконечный цикл — тогда телефон получает понятный
  /// `draft_conflict`.
  Future<SseCompanionDraftMutation> _mutateCompanionDraft(
    String chatId,
    ChatDraft Function(ChatDraft draft) mutate,
  ) async {
    final store = kernel.kRequireChatApi().chatStore;
    for (var attempt = 0; attempt < 3; attempt++) {
      final chat = await store.chat(chatId);
      if (chat == null) {
        throw AgentApiException(
          HttpStatus.notFound,
          'chat_not_found',
          'chat $chatId not found',
        );
      }
      final next = mutate(chat.draft);
      try {
        final revision = await store.saveDraft(
          chatId,
          next,
          expectedRevision: chat.draftRevision,
        );
        kernel.kPublishDraft(chatId, revision);
        unawaited(kernel.kPublishCurrentCrdt(chatId, draftRevision: revision));
        return SseCompanionDraftMutation(
          revision: revision,
          attachments: next.attachments.length,
        );
      } on AgentApiException catch (error) {
        if (error.code != 'draft_conflict' || attempt == 2) rethrow;
      }
    }
    throw const AgentApiException(
      HttpStatus.conflict,
      'draft_conflict',
      'the draft is changing on another screen',
    );
  }

  /// Ограничивает имя файла и убирает управляющие символы.
  static String _safeCompanionName(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'[\u0000-\u001f\u007f]'), '').trim();
    final name = cleaned.isEmpty ? 'attachment' : cleaned;
    return name.length <= 200
        ? name
        : String.fromCharCodes(name.codeUnits.take(200));
  }

  /// JSON окна. Секрет сюда не входит: его добавляет только создание.
  Map<String, Object?> _companionJson(CompanionUploadWindow window) => {
    'grantId': window.id,
    'chatId': window.defaultTarget?.id ?? window.chatId,
    'chatTitle': window.defaultTarget?.title ?? window.chatTitle,
    'mode': window.mode.name,
    'chats': [for (final target in window.targets) target.toJson()],
    'code': window.code,
    'createdAt': window.createdAt.toUtc().toIso8601String(),
    'expiresAt': window.expiresAt.toUtc().toIso8601String(),
    // Остаток срока считает сервер: телефон может прийти с расхождением
    // часов, а страница должна показать реальное окно.
    'expiresInMs': max(
      0,
      window.expiresAt.difference(kernel.kCompanionUploads.now).inMilliseconds,
    ),
    'maxBytes': window.maxBytes,
    'maxAttachments': window.maxAttachments,
    'attachmentsLeft': window.attachmentsLeft,
    'allowText': window.allowText,
    'allowAttachments': window.allowAttachments,
    'textChars': window.textChars,
    'textCharsLeft': max(
      0,
      ApiKernel.kCompanionMaxTextChars - window.textChars,
    ),
  };
}
