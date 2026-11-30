/// Действие пользователя, сохранённое на устройстве до появления связи.
///
/// Модель общая для сообщений, действий очереди и решений по карточкам.
/// Объект переживает перезапуск приложения: JSON-представление содержит всё,
/// что нужно для повторной идемпотентной отправки, включая байты вложений.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';

/// Что именно пользователь сделал, пока связи не было.
///
/// Набор намеренно узкий: сообщения и действия очереди безопасно повторить,
/// потому что сервер адресует их устойчивым id. Подтверждения проходят
/// повторную проверку карточки перед отправкой (см. `ChatOutbox.flush`).
enum PendingActionKind { message, queuePromote, queueRemove, approval }

/// Судьба отложенного действия.
enum PendingActionState {
  /// Ждёт связи и будет отправлено автоматически.
  pending,

  /// Сервер или проверка перед отправкой отменили действие. Причина видна
  /// пользователю, пока он не уберёт запись.
  cancelled,

  /// Отправка дошла до сервера, но он её отклонил. Повтор обычно бессмысленен:
  /// запись остаётся объяснением, пока пользователь её не уберёт.
  failed,
}

/// Почему действие не было отправлено.
///
/// Коды, а не готовый текст: запись переживает перезапуск и смену языка, а
/// подпись собирает интерфейс на текущей локали.
enum PendingCancelReason {
  /// Чат удалили, пока действие ждало связи.
  chatGone,

  /// Карточку подтверждения уже закрыли на другом экране.
  cardGone,

  /// Элемент очереди исчез: его отправили, отредактировали или убрали.
  queueItemGone,

  /// Управление чатом передано другому экрану, и сервер отклонит запись.
  handedOff,

  /// Доступ к агенту отозван или сессия больше недействительна.
  accessRevoked,

  /// Опасное подтверждение нельзя откладывать: к моменту связи карточка
  /// могла бы описывать уже другое действие.
  requiresNetwork,
}

/// Одно действие, сохранённое на устройстве до появления связи.
///
/// Объект неизменяемый: изменения (число попыток, отмена, ошибка) создают
/// копию через [progress]. Поля конкретного вида действия заполняются только
/// соответствующим конструктором; [fromJson] отвергает запись без них.
final class PendingAction {
  const PendingAction._({
    required this.id,
    required this.profileId,
    required this.chatId,
    required this.kind,
    required this.createdAt,
    required this.title,
    this.detail,
    this.state = PendingActionState.pending,
    this.attempts = 0,
    this.cancelReason,
    this.failure,
    this.text,
    this.sendNow = false,
    this.promptKind = QueuedPromptKind.steer,
    this.attachments = const [],
    this.mentions = const [],
    this.clientMessageId,
    this.itemId,
    this.approvalAction,
    this.approvalReason,
  });

  /// Сообщение в чат. [clientMessageId] делает повтор идемпотентным.
  factory PendingAction.message({
    required String id,
    required String profileId,
    required String chatId,
    required DateTime createdAt,
    required String text,
    required String clientMessageId,
    QueuedPromptKind promptKind = QueuedPromptKind.steer,
    List<AttachmentRef> attachments = const [],
    List<MentionRef> mentions = const [],
  }) => PendingAction._(
    id: id,
    profileId: profileId,
    chatId: chatId,
    kind: PendingActionKind.message,
    createdAt: createdAt,
    title: text,
    text: text,
    promptKind: promptKind,
    attachments: attachments,
    mentions: mentions,
    clientMessageId: clientMessageId,
  );

  /// «Отправить сейчас» для элемента очереди.
  factory PendingAction.queuePromote({
    required String id,
    required String profileId,
    required String chatId,
    required DateTime createdAt,
    required String itemId,
    required String text,
  }) => PendingAction._(
    id: id,
    profileId: profileId,
    chatId: chatId,
    kind: PendingActionKind.queuePromote,
    createdAt: createdAt,
    title: text,
    itemId: itemId,
  );

  /// «Убрать из очереди». Текст элемента попадает в подпись, чтобы после
  /// перезапуска было понятно, что именно не отправилось.
  factory PendingAction.queueRemove({
    required String id,
    required String profileId,
    required String chatId,
    required DateTime createdAt,
    required String itemId,
    required String text,
  }) => PendingAction._(
    id: id,
    profileId: profileId,
    chatId: chatId,
    kind: PendingActionKind.queueRemove,
    createdAt: createdAt,
    title: text,
    itemId: itemId,
  );

  /// Решение по карточке подтверждения.
  factory PendingAction.approval({
    required String id,
    required String profileId,
    required String chatId,
    required DateTime createdAt,
    required String requestId,
    required ApprovalDecision decision,
    required String title,
    String? detail,
    PendingActionState state = PendingActionState.pending,
    PendingCancelReason? cancelReason,
  }) => PendingAction._(
    id: id,
    profileId: profileId,
    chatId: chatId,
    kind: PendingActionKind.approval,
    createdAt: createdAt,
    title: title,
    detail: detail,
    state: state,
    cancelReason: cancelReason,
    itemId: requestId,
    approvalAction: decision.action,
    approvalReason: decision.reason,
  );

  /// Восстанавливает запись из `ClientSettings`. null — поле отсутствует или
  /// запись повреждена; одна плохая запись не должна уносить остальные.
  static PendingAction? fromJson(Map<String, dynamic> json) {
    try {
      final kind = PendingActionKind.values.byName('${json['kind']}');
      final state = PendingActionState.values.byName(
        '${json['state'] ?? PendingActionState.pending.name}',
      );
      final cancelReason = json['cancelReason'] == null
          ? null
          : PendingCancelReason.values.byName('${json['cancelReason']}');
      final createdAt = DateTime.tryParse('${json['createdAt']}')?.toUtc();
      final id = '${json['id'] ?? ''}';
      final profileId = '${json['profileId'] ?? ''}';
      final chatId = '${json['chatId'] ?? ''}';
      final title = '${json['title'] ?? ''}';
      if (createdAt == null ||
          id.isEmpty ||
          profileId.isEmpty ||
          chatId.isEmpty) {
        return null;
      }
      final attachments = <AttachmentRef>[];
      for (final item in (json['attachments'] as List? ?? const [])) {
        if (item is Map) attachments.add(_attachmentFromJson(item));
      }
      final mentions = <MentionRef>[];
      for (final item in (json['mentions'] as List? ?? const [])) {
        if (item is Map) {
          mentions.add(MentionRef.fromJson(Map<String, dynamic>.from(item)));
        }
      }
      final approvalAction = json['approvalAction'] == null
          ? null
          : ApprovalAction.values.byName('${json['approvalAction']}');
      final clientMessageId = json['clientMessageId'] as String?;
      final itemId = json['itemId'] as String?;
      // Запись без ключевого поля не отправить идемпотентно: лучше пропустить
      // её, чем создать новое действие с другим id.
      if (kind == PendingActionKind.message &&
          (clientMessageId == null || clientMessageId.isEmpty)) {
        return null;
      }
      if (kind != PendingActionKind.message &&
          (itemId == null || itemId.isEmpty)) {
        return null;
      }
      return PendingAction._(
        id: id,
        profileId: profileId,
        chatId: chatId,
        kind: kind,
        createdAt: createdAt,
        title: title,
        detail: json['detail'] as String?,
        state: state,
        attempts: (json['attempts'] as num?)?.toInt() ?? 0,
        cancelReason: cancelReason,
        failure: json['failure'] as String?,
        text: json['text'] as String?,
        sendNow: json['sendNow'] == true,
        // Старая запись хранила только `sendNow`: это было вмешательство в
        // текущий ход, поэтому без нового поля выбираем steering.
        promptKind: json['promptKind'] == QueuedPromptKind.queue.name
            ? QueuedPromptKind.queue
            : QueuedPromptKind.steer,
        attachments: attachments,
        mentions: mentions,
        clientMessageId: clientMessageId,
        itemId: itemId,
        approvalAction: approvalAction,
        approvalReason: json['approvalReason'] as String?,
      );
    } on Object {
      // Неизвестный вид или битые поля: запись пропускается.
      return null;
    }
  }

  /// Устойчивый id действия на этом устройстве.
  final String id;

  /// Профиль агента, к которому относится действие.
  final String profileId;

  final String chatId;
  final PendingActionKind kind;
  final DateTime createdAt;

  /// Короткая подпись для карточки: текст сообщения, элемента очереди или
  /// название инструмента в подтверждении.
  final String title;

  /// Уточнение подписи: команда или путь из карточки подтверждения.
  final String? detail;

  final PendingActionState state;
  final int attempts;
  final PendingCancelReason? cancelReason;

  /// Текст ошибки сервера для [PendingActionState.failed].
  final String? failure;

  // --- сообщение -------------------------------------------------------------

  final String? text;

  /// Старое поле совместимости: `sendNow` означал немедленное вмешательство.
  /// Новые действия хранят намерение в [promptKind].
  final bool sendNow;

  /// Вмешаться в текущий ход или открыть следующий после связи.
  final QueuedPromptKind promptKind;

  final List<AttachmentRef> attachments;
  final List<MentionRef> mentions;
  final String? clientMessageId;

  // --- очередь и карточки ----------------------------------------------------

  /// Устойчивый id элемента очереди или id карточки подтверждения.
  ///
  /// Ревизию очереди действие не хранит: перед отправкой она читается заново
  /// после перечитывания снимка чата, иначе сохранённое значение уже устарело
  /// бы и применилось к другому состоянию очереди.
  final String? itemId;

  // --- подтверждение ---------------------------------------------------------

  final ApprovalAction? approvalAction;
  final String? approvalReason;

  /// Очередь или карточку адресует один и тот же элемент. Новое намерение
  /// заменяет прежнее: «отправить сейчас», а затем «убрать» не должны
  /// выполниться в обратном порядке.
  String get dedupeKey => switch (kind) {
    PendingActionKind.message => 'message:$clientMessageId',
    PendingActionKind.queuePromote ||
    PendingActionKind.queueRemove => 'queue:$itemId',
    PendingActionKind.approval => 'approval:$itemId',
  };

  /// Копия с результатом очередной попытки.
  PendingAction progress({
    PendingActionState? state,
    int? attempts,
    PendingCancelReason? cancelReason,
    String? failure,
  }) => PendingAction._(
    id: id,
    profileId: profileId,
    chatId: chatId,
    kind: kind,
    createdAt: createdAt,
    title: title,
    detail: detail,
    state: state ?? this.state,
    attempts: attempts ?? this.attempts,
    cancelReason: cancelReason ?? this.cancelReason,
    failure: failure ?? this.failure,
    text: text,
    sendNow: sendNow,
    promptKind: promptKind,
    attachments: attachments,
    mentions: mentions,
    clientMessageId: clientMessageId,
    itemId: itemId,
    approvalAction: approvalAction,
    approvalReason: approvalReason,
  );

  /// Решение по карточке для брокера.
  ApprovalDecision get decision {
    final reason = approvalReason;
    return switch (approvalAction) {
      ApprovalAction.deny => ApprovalDecision.deny(reason: reason),
      ApprovalAction.allowTurn => const ApprovalDecision.allowTurn(),
      ApprovalAction.allowChat => const ApprovalDecision.allowChat(),
      ApprovalAction.allowOnce || null => const ApprovalDecision.allowOnce(),
    };
  }

  /// JSON-представление для `ClientSettings`.
  ///
  /// Пишутся только поля своего вида: чужие ключи после перезапуска всё равно
  /// не нужны, а лишние байты в хранилище устройства ни к чему.
  Map<String, Object?> toJson() => {
    'id': id,
    'profileId': profileId,
    'chatId': chatId,
    'kind': kind.name,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'title': title,
    'detail': detail,
    'state': state.name,
    'attempts': attempts,
    'cancelReason': cancelReason?.name,
    'failure': failure,
    if (kind == PendingActionKind.message) ...{
      'text': text,
      'sendNow': sendNow,
      'promptKind': promptKind.name,
      'attachments': [for (final item in attachments) _attachmentToJson(item)],
      'mentions': [for (final item in mentions) item.toJson()],
      'clientMessageId': clientMessageId,
    },
    if (kind == PendingActionKind.queuePromote ||
        kind == PendingActionKind.queueRemove) ...{
      'itemId': itemId,
    },
    if (kind == PendingActionKind.approval) ...{
      'itemId': itemId,
      'approvalAction': approvalAction?.name,
      'approvalReason': approvalReason,
    },
  };
}

/// Вложение вместе с байтами: обычный [AttachmentRef.toJson] их не сохраняет,
/// а отложенное сообщение после перезапуска должно остаться полным.
Map<String, Object?> _attachmentToJson(AttachmentRef attachment) => {
  ...attachment.toJson(),
  if (attachment.bytes != null) 'bytes': base64Encode(attachment.bytes!),
};

AttachmentRef _attachmentFromJson(Map<dynamic, dynamic> json) {
  final attachment = AttachmentRef.fromJson(Map<String, dynamic>.from(json));
  final encoded = json['bytes'];
  if (encoded is! String || encoded.isEmpty) return attachment;
  final bytes = base64Decode(encoded);
  return AttachmentRef(
    name: attachment.name,
    mode: attachment.mode,
    // Не теряем ссылку на серверное содержимое: вложение может нести и id,
    // и байты, а восстановленное действие должно остаться полным.
    id: attachment.id,
    content: attachment.content,
    mimeType: attachment.mimeType,
    sizeBytes: attachment.sizeBytes,
    bytes: Uint8List.fromList(bytes),
  );
}
