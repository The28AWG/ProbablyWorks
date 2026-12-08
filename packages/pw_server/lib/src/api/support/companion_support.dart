import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';

/// Окна «Добавить с телефона»: события и загруженные вложения.
extension CompanionApiKernel on ApiKernel {
  /// Сообщает рабочему экрану о событии окна загрузки.
  void kEmitCompanionEvent({
    required String name,
    required String chatId,
    required String targetSessionId,
    required Map<String, Object?> data,
  }) {
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseCompanionEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }

  /// Достаёт из хранилища байты вложений, загруженных с телефона.
  ///
  /// Десктоп получает в черновике только id и не скачивает байты через SSE.
  /// При отправке сервер подставляет содержимое и отдаёт агенту обычное
  /// вложение. Если файл уже истёк, ответ — ошибка, а не потерянный снимок.
  Future<List<AttachmentRef>> kResolveCompanionAttachments(
    List<AttachmentRef> attachments,
  ) async {
    final result = <AttachmentRef>[];
    for (final attachment in attachments) {
      final id = attachment.id;
      if (id == null || id.isEmpty) {
        result.add(attachment);
        continue;
      }
      if (attachment.mode == AttachmentMode.file && attachment.bytes != null) {
        result.add(attachment);
        continue;
      }
      if (attachment.mode == AttachmentMode.attach &&
          attachment.content != null) {
        result.add(attachment);
        continue;
      }
      final bytes = await kCompanionStore.read(id);
      if (bytes == null) {
        throw const AgentApiException(
          HttpStatus.conflict,
          'attachment_unavailable',
          'the uploaded attachment has expired; attach the file again',
        );
      }
      result.add(
        AttachmentRef(
          name: attachment.name,
          mode: attachment.mode,
          mimeType: attachment.mimeType,
          sizeBytes: bytes.length,
          content: attachment.mode == AttachmentMode.attach
              ? kDecodeCompanionText(bytes)
              : null,
          bytes: attachment.mode == AttachmentMode.file ? bytes : null,
        ),
      );
    }
    return result;
  }

  String kDecodeCompanionText(Uint8List bytes) {
    String? text;
    try {
      text = utf8.decode(bytes);
    } on FormatException {
      text = null;
    }
    if (text == null) {
      throw const AgentApiException(
        HttpStatus.unsupportedMediaType,
        'attachment_unavailable',
        'the uploaded text attachment is damaged',
      );
    }
    return text;
  }
}
