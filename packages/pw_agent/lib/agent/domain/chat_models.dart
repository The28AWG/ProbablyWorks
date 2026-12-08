import 'dart:convert';
import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/core/util/redactor.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';

/// Зарезервированный id модели чата «Auto».
///
/// Не является моделью провайдера: агент сам выбирает дешёвую или сильную
/// модель по сложности задачи. Хранится в [Chat.model] как обычная строка,
/// поэтому выбор синхронизируется между устройствами без изменения схемы.
const autoModelId = 'auto';

/// Выбрана ли в чате автоматическая модель.
bool isAutoModelId(String? id) => id == autoModelId;

enum PolicyMode { ask, yolo }

enum ChatTitleSource { none, generated, user }

enum MessageRole { user, assistant, tool, event }

/// attach — текстовый файл, его текст входит в сообщение; file — бинарный файл (PDF, изображение),
/// его байты уходят модели отдельной частью, только в первом запросе хода.
enum AttachmentMode { attach, file }

/// Вызов инструмента, который модель запросила в assistant-сообщении.
class ToolCallRef {
  const ToolCallRef({
    required this.id,
    required this.name,
    required this.arguments,
  });

  factory ToolCallRef.fromJson(Map<String, dynamic> json) => ToolCallRef(
    id: json['id'] as String,
    name: json['name'] as String,
    arguments: json['arguments'] as String,
  );

  final String id;
  final String name;
  final String arguments;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'arguments': arguments,
  };
}

/// Вложение пользователя. Путь на диске не хранится и не передаётся: модели уходит только содержимое.
/// Байты ([bytes]) живут в памяти; обычный [toJson] их не пишет, а снимок
/// журнала undo и отложенное действие сохраняют их отдельно, чтобы отмена или
/// перезапуск не потеряли файл.
class AttachmentRef {
  const AttachmentRef({
    required this.name,
    required this.mode,
    this.id,
    this.content,
    this.mimeType,
    this.sizeBytes = 0,
    this.bytes,
  });

  /// Старые записи с режимом `mention` (путь без содержимого) читаются как file без байтов.
  factory AttachmentRef.fromJson(Map<String, dynamic> json) => AttachmentRef(
    name: json['name'] as String,
    mode: json['mode'] == AttachmentMode.attach.name
        ? AttachmentMode.attach
        : AttachmentMode.file,
    id: json['id'] as String?,
    content: json['content'] as String?,
    mimeType: json['mimeType'] as String?,
    sizeBytes: json['sizeBytes'] as int? ?? 0,
  );

  /// Разбирает JSON, записанный [toPersistedJson].
  factory AttachmentRef.fromPersistedJson(Map<String, dynamic> json) {
    final attachment = AttachmentRef.fromJson(json);
    final encoded = json['bytes'];
    if (encoded is! String || encoded.isEmpty) return attachment;
    return AttachmentRef(
      name: attachment.name,
      mode: attachment.mode,
      // Вложение может нести и id, и байты: ссылку на серверное содержимое
      // не теряем.
      id: attachment.id,
      content: attachment.content,
      mimeType: attachment.mimeType,
      sizeBytes: attachment.sizeBytes,
      bytes: Uint8List.fromList(base64Decode(encoded)),
    );
  }

  final String name;
  final AttachmentMode mode;

  /// Идентификатор содержимого на сервере.
  ///
  /// Обычные вложения приходят вместе с байтами и id не имеют. Файл,
  /// загруженный с телефона, живёт в хранилище сервера: в черновике и
  /// сообщении остаётся только этот id, а байты подставляются при отправке.
  /// Черновик без id после перезапуска сервера указывает в никуда, поэтому
  /// отправка такого вложения отвечает ошибкой, а не теряет файл молча.
  final String? id;

  /// Текст файла (только для [AttachmentMode.attach]).
  final String? content;

  /// MIME-тип бинарного файла (только для [AttachmentMode.file]).
  final String? mimeType;
  final int sizeBytes;

  /// Содержимое бинарного файла в памяти. Не сохраняется в БД и черновиках.
  final Uint8List? bytes;

  /// Есть ли содержимое, которое можно отправить модели прямо сейчас.
  ///
  /// Ссылка на серверное содержимое считается достаточной: байты достанет
  /// сервер при отправке сообщения.
  bool get hasContent => switch (mode) {
    AttachmentMode.attach => content != null || id != null,
    AttachmentMode.file => bytes != null || id != null,
  };

  Map<String, dynamic> toJson() => {
    'name': name,
    'mode': mode.name,
    'id': id,
    'content': content,
    'mimeType': mimeType,
    'sizeBytes': sizeBytes,
  };

  /// JSON для долговременного снимка: в отличие от [toJson], сохраняет байты.
  ///
  /// Отложенное действие и журнал undo должны вернуть файл целиком: у
  /// вложения с рабочего стола нет серверного `id`, и без байтов после
  /// перезапуска или отмены оно превратилось бы в пустую подпись.
  Map<String, Object?> toPersistedJson() => {
    ...toJson(),
    if (bytes != null) 'bytes': base64Encode(bytes!),
  };

  /// Копия с замаскированными секретами в тексте вложения (перед записью в БД и отправкой модели).
  /// Байты не маскируются и остаются в памяти.
  AttachmentRef redacted() => AttachmentRef(
    name: name,
    mode: mode,
    id: id,
    content: content == null ? null : Redactor.redact(content!),
    mimeType: mimeType,
    sizeBytes: sizeBytes,
    bytes: bytes,
  );
}

/// Что именно упомянуто в тексте сообщения.
enum MentionKind { file, directory }

/// Упоминание файла или каталога workspace.
///
/// В тексте сообщения лежит только последний сегмент пути (`@app.dart`), а
/// полный путь хранится здесь. Диапазон [start]-[end] (UTF-16) связывает
/// метаданные с токеном в тексте. Поэтому переименование или повторный выбор
/// файла не требуют угадывать путь по имени: источник истины — [path].
class MentionRef extends Equatable {
  const MentionRef({
    required this.kind,
    required this.path,
    required this.start,
    required this.end,
  });

  factory MentionRef.fromJson(Map<String, dynamic> json) => MentionRef(
    kind: MentionKind.values.asNameMap()['${json['kind']}'] ?? MentionKind.file,
    path: '${json['path'] ?? ''}',
    start: (json['start'] as num?)?.toInt() ?? -1,
    end: (json['end'] as num?)?.toInt() ?? -1,
  );

  final MentionKind kind;

  /// Путь относительно workspace без хвостового `/`.
  final String path;

  /// Смещение `@` в тексте сообщения.
  final int start;

  /// Смещение сразу после токена.
  final int end;

  MentionRef copyWith({
    MentionKind? kind,
    String? path,
    int? start,
    int? end,
  }) => MentionRef(
    kind: kind ?? this.kind,
    path: path ?? this.path,
    start: start ?? this.start,
    end: end ?? this.end,
  );

  Map<String, dynamic> toJson() => {
    'kind': kind.name,
    'path': path,
    'start': start,
    'end': end,
  };

  @override
  List<Object?> get props => [kind, path, start, end];
}

/// Черновик поля ввода чата: текст, вложения и упоминания, которые пользователь ещё не отправил.
class ChatDraft extends Equatable {
  const ChatDraft({
    this.text = '',
    this.attachments = const [],
    this.mentions = const [],
  });

  static const empty = ChatDraft();

  final String text;
  final List<AttachmentRef> attachments;
  final List<MentionRef> mentions;

  bool get isEmpty => text.isEmpty && attachments.isEmpty && mentions.isEmpty;

  @override
  List<Object?> get props => [text, attachments, mentions];
}

/// Черновики правки уже отправленных сообщений: id сообщения → текст и вложения.
///
/// Пустая строка и `{}` — правок нет. Байты бинарных файлов в JSON не пишутся, как у черновика
/// композера: после перезапуска такой файл нужно прикрепить заново.
String encodeMessageEdits(Map<String, ChatDraft> edits) => jsonEncode({
  for (final entry in edits.entries)
    entry.key: {
      'text': entry.value.text,
      'attachments': [
        for (final attachment in entry.value.attachments)
          attachment.redacted().toJson(),
      ],
      'mentions': [
        for (final mention in entry.value.mentions) mention.toJson(),
      ],
    },
});

/// Читает [encodeMessageEdits]. Повреждённая запись читается как пустая карта, а не как ошибка:
/// чат должен открываться, даже если черновик правки не разобрать.
Map<String, ChatDraft> decodeMessageEdits(String raw) {
  if (raw.isEmpty || raw == '{}') return const {};
  final decoded = jsonDecode(raw);
  if (decoded is! Map) return const {};
  final result = <String, ChatDraft>{};
  for (final entry in decoded.entries) {
    final value = entry.value;
    if (value is! Map) continue;
    final text = value['text'];
    final attachments = <AttachmentRef>[];
    final rawAttachments = value['attachments'];
    if (rawAttachments is List) {
      for (final item in rawAttachments) {
        if (item is Map<String, dynamic>) {
          attachments.add(AttachmentRef.fromJson(item));
        } else if (item is Map) {
          attachments.add(
            AttachmentRef.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final mentions = <MentionRef>[];
    final rawMentions = value['mentions'];
    if (rawMentions is List) {
      for (final item in rawMentions) {
        if (item is Map<String, dynamic>) {
          mentions.add(MentionRef.fromJson(item));
        } else if (item is Map) {
          mentions.add(MentionRef.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    result['${entry.key}'] = ChatDraft(
      text: text is String ? text : '',
      attachments: attachments,
      mentions: mentions,
    );
  }
  return result;
}

/// Роль чата: обычный пользовательский, скрытый чат субагента или боковая
/// ветка от сообщения.
///
/// [side] не попадает в основной список и не создаёт непрочитанного: это
/// вспомогательный разговор, который пользователь открывает из сообщения и
/// закрывает, когда получил ответ.
enum ChatKind { main, subagent, side }

class Chat {
  const Chat({
    required this.id,
    required this.hostId,
    required this.title,
    required this.createdAt,
    required this.updatedAt,
    this.kind = ChatKind.main,
    this.parentChatId,
    this.rootChatId,
    this.depth = 0,
    this.originMessageId,
    this.projectId,
    this.titleSource = ChatTitleSource.none,
    this.model,
    this.reasoning = ReasoningPreference.inherit,
    this.policyMode = PolicyMode.ask,
    this.workspace,
    this.lastPromptTokens,
    this.lastCompletionTokens,
    this.contextLength,
    this.compactionSummary,
    this.compactedUntilSeq = 0,
    this.currentRevisionId,
    this.draft = ChatDraft.empty,
    this.messageEdits = const {},
    this.draftRevision = 0,
    this.draftCrdtRevision = 0,
    this.draftCrdt,
    this.messageEditsRevision = 0,
    this.revision = 0,
    this.lastReadSeq = 0,
    this.readRevision = 0,
    this.lastMessageSeq = 0,
    this.unreadCount = 0,
  });

  final String id;
  final String hostId;
  final ChatKind kind;

  /// Непосредственный родитель для скрытого чата субагента или боковой ветки.
  final String? parentChatId;

  /// Самый верхний пользовательский чат. Для обычного чата null, у ветки —
  /// чат, из которого она начата.
  final String? rootChatId;

  /// Глубина вложенности субагента или ветки; у обычного чата 0.
  final int depth;

  /// Сообщение исходного чата, от которого начата боковая ветка.
  ///
  /// Для [ChatKind.side] задан всегда; у остальных чатов null. По нему
  /// интерфейс возвращает пользователя к месту, из которого открыли ветку.
  final String? originMessageId;

  bool get isSubagent => kind == ChatKind.subagent;

  bool get isSideChat => kind == ChatKind.side;

  /// Проект чата. Null, пока папка не выбрана и хост не задаёт свою:
  /// неявный домашний каталог общим проектом не становится.
  final String? projectId;
  final String title;
  final ChatTitleSource titleSource;
  final String? model;

  /// Уровень рассуждений чата. [ReasoningPreference.inherit] — следовать
  /// настройке по умолчанию из Settings.
  final ReasoningPreference reasoning;
  final PolicyMode policyMode;
  final String? workspace;
  final int? lastPromptTokens;
  final int? lastCompletionTokens;
  final int? contextLength;
  final String? compactionSummary;
  final int compactedUntilSeq;
  final String? currentRevisionId;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// Черновик, сохранённый вместе с чатом. Записывается отдельно от остальных полей (см. ChatRepository.saveDraft).
  final ChatDraft draft;

  /// Неотправленные правки сообщений этого чата. Живут отдельно от черновика композера:
  /// пузырь показывает этот текст и окрашен, пока правку не отправят.
  final Map<String, ChatDraft> messageEdits;

  /// Версия черновика композера. Растёт при каждом сохранении.
  final int draftRevision;

  /// Версия CRDT-состояния текста черновика.
  ///
  /// Отдельная от [draftRevision]: слияние символов и обновление вложений
  /// происходят разными путями. Полный снимок чата несёт само состояние в
  /// [draftCrdt]; список чатов — только ревизию, чтобы не раздувать ответ.
  final int draftCrdtRevision;

  /// CRDT-состояние текста. Null — backend не прислал его: например, список
  /// чатов или старый сервер. Тогда текст берётся из [draft].
  final DraftCrdtState? draftCrdt;

  /// Версия неотправленных правок сообщений. Отдельная от черновика:
  /// правки и набор в поле ввода не должны конфликтовать без причины.
  final int messageEditsRevision;

  /// Версия метаданных чата (заголовок, модель, политика, workspace).
  /// Нужна для точечного PATCH без затирания чужих изменений.
  final int revision;

  /// Общий курсор прочтения: последний `seq`, который пользователь видел
  /// до конца. Максимум по устройствам; двигается только вперёд.
  final int lastReadSeq;

  /// Ревизия курсора прочтения. Нужна для порядка событий `chatReadChanged`;
  /// в отличие от [lastReadSeq], растёт даже при перечитывании без сдвига.
  final int readRevision;

  /// Номер последнего сообщения чата. Сервер отдаёт его вместе с курсом,
  /// чтобы клиент не считал unread по неполной ленте.
  final int lastMessageSeq;

  /// Сколько сообщений агента и служебных строк появилось после
  /// [lastReadSeq]. Собственные сообщения пользователя сюда не входят.
  final int unreadCount;

  /// Есть ли что читать после последнего открытия чата.
  bool get hasUnread => unreadCount > 0;

  Chat copyWith({
    String? id,
    String? hostId,
    ChatKind? kind,
    String? parentChatId,
    String? rootChatId,
    int? depth,
    String? originMessageId,
    String? projectId,
    bool clearProjectId = false,
    String? title,
    ChatTitleSource? titleSource,
    String? model,
    ReasoningPreference? reasoning,
    PolicyMode? policyMode,
    String? workspace,
    bool clearWorkspace = false,
    int? lastPromptTokens,
    int? lastCompletionTokens,
    int? contextLength,
    bool clearContextLength = false,
    String? compactionSummary,
    bool clearCompactionSummary = false,
    int? compactedUntilSeq,
    String? currentRevisionId,
    DateTime? createdAt,
    DateTime? updatedAt,
    ChatDraft? draft,
    Map<String, ChatDraft>? messageEdits,
    int? draftRevision,
    int? draftCrdtRevision,
    DraftCrdtState? draftCrdt,
    int? messageEditsRevision,
    int? revision,
    int? lastReadSeq,
    int? readRevision,
    int? lastMessageSeq,
    int? unreadCount,
  }) => Chat(
    id: id ?? this.id,
    hostId: hostId ?? this.hostId,
    kind: kind ?? this.kind,
    parentChatId: parentChatId ?? this.parentChatId,
    rootChatId: rootChatId ?? this.rootChatId,
    depth: depth ?? this.depth,
    originMessageId: originMessageId ?? this.originMessageId,
    projectId: clearProjectId ? null : (projectId ?? this.projectId),
    title: title ?? this.title,
    titleSource: titleSource ?? this.titleSource,
    model: model ?? this.model,
    reasoning: reasoning ?? this.reasoning,
    policyMode: policyMode ?? this.policyMode,
    workspace: clearWorkspace ? null : (workspace ?? this.workspace),
    lastPromptTokens: lastPromptTokens ?? this.lastPromptTokens,
    lastCompletionTokens: lastCompletionTokens ?? this.lastCompletionTokens,
    contextLength: clearContextLength
        ? null
        : (contextLength ?? this.contextLength),
    compactionSummary: clearCompactionSummary
        ? null
        : (compactionSummary ?? this.compactionSummary),
    compactedUntilSeq: compactedUntilSeq ?? this.compactedUntilSeq,
    currentRevisionId: currentRevisionId ?? this.currentRevisionId,
    createdAt: createdAt ?? this.createdAt,
    updatedAt: updatedAt ?? DateTime.now(),
    draft: draft ?? this.draft,
    messageEdits: messageEdits ?? this.messageEdits,
    draftRevision: draftRevision ?? this.draftRevision,
    draftCrdtRevision: draftCrdtRevision ?? this.draftCrdtRevision,
    draftCrdt: draftCrdt ?? this.draftCrdt,
    messageEditsRevision: messageEditsRevision ?? this.messageEditsRevision,
    revision: revision ?? this.revision,
    lastReadSeq: lastReadSeq ?? this.lastReadSeq,
    readRevision: readRevision ?? this.readRevision,
    lastMessageSeq: lastMessageSeq ?? this.lastMessageSeq,
    unreadCount: unreadCount ?? this.unreadCount,
  );
}

class ChatMessage {
  const ChatMessage({
    required this.id,
    required this.chatId,
    required this.seq,
    required this.role,
    required this.createdAt,
    this.text = '',
    this.reasoning = '',
    this.toolCalls = const [],
    this.toolCallId,
    this.attachments = const [],
    this.mentions = const [],
    this.clientMessageId,
    this.openedRevisionId,
    this.sealedBeforeRevisionId,
  });

  factory ChatMessage.decode({
    required String id,
    required String chatId,
    required int seq,
    required String role,
    required String payload,
    required DateTime createdAt,
    String? clientMessageId,
    String? openedRevisionId,
    String? sealedBeforeRevisionId,
  }) {
    final map = jsonDecode(payload) as Map<String, dynamic>;
    return ChatMessage(
      id: id,
      chatId: chatId,
      seq: seq,
      role: MessageRole.values.byName(role),
      createdAt: createdAt,
      clientMessageId: clientMessageId,
      text: map['text'] as String? ?? '',
      reasoning: map['reasoning'] as String? ?? '',
      toolCalls: [
        for (final c in (map['toolCalls'] as List? ?? const []))
          ToolCallRef.fromJson(c as Map<String, dynamic>),
      ],
      toolCallId: map['toolCallId'] as String?,
      attachments: [
        for (final a in (map['attachments'] as List? ?? const []))
          AttachmentRef.fromJson(a as Map<String, dynamic>),
      ],
      mentions: [
        for (final m in (map['mentions'] as List? ?? const []))
          MentionRef.fromJson(m as Map<String, dynamic>),
      ],
      openedRevisionId: openedRevisionId,
      sealedBeforeRevisionId: sealedBeforeRevisionId,
    );
  }

  final String id;
  final String chatId;
  final int seq;
  final MessageRole role;
  final String text;

  /// Рассуждения модели перед этим шагом. Показываются в журнале шагов, модели не отправляются.
  final String reasoning;
  final List<ToolCallRef> toolCalls;
  final String? toolCallId;
  final List<AttachmentRef> attachments;

  /// Упоминания файлов и каталогов workspace. Диапазоны указывают на [text].
  final List<MentionRef> mentions;

  /// Идентификатор отправки от клиента. Повтор с тем же значением не создаёт
  /// дубль сообщения после потерянного ответа.
  final String? clientMessageId;
  final DateTime createdAt;
  final String? openedRevisionId;
  final String? sealedBeforeRevisionId;

  ChatMessage copyWith({
    String? id,
    String? chatId,
    int? seq,
    MessageRole? role,
    String? text,
    String? reasoning,
    List<ToolCallRef>? toolCalls,
    String? toolCallId,
    List<AttachmentRef>? attachments,
    List<MentionRef>? mentions,
    DateTime? createdAt,
    String? clientMessageId,
    String? openedRevisionId,
    String? sealedBeforeRevisionId,
  }) => ChatMessage(
    id: id ?? this.id,
    chatId: chatId ?? this.chatId,
    seq: seq ?? this.seq,
    role: role ?? this.role,
    createdAt: createdAt ?? this.createdAt,
    clientMessageId: clientMessageId ?? this.clientMessageId,
    text: text ?? this.text,
    reasoning: reasoning ?? this.reasoning,
    toolCalls: toolCalls ?? this.toolCalls,
    toolCallId: toolCallId ?? this.toolCallId,
    attachments: attachments ?? this.attachments,
    mentions: mentions ?? this.mentions,
    openedRevisionId: openedRevisionId ?? this.openedRevisionId,
    sealedBeforeRevisionId:
        sealedBeforeRevisionId ?? this.sealedBeforeRevisionId,
  );

  /// Полезная нагрузка для колонки `payload` (JSON).
  String encodePayload() => jsonEncode({
    'text': text,
    'reasoning': reasoning,
    'toolCalls': [for (final c in toolCalls) c.toJson()],
    'toolCallId': toolCallId,
    'attachments': [for (final a in attachments) a.toJson()],
    'mentions': [for (final m in mentions) m.toJson()],
  });
}

/// Состояние запуска инструмента, а не его результата.
///
/// [done] значит, что вызов состоялся и завершился. Успешным ли был результат,
/// решает [ToolRun.resultError]. [failed] — сбой самого вызова: инструмент не
/// удалось запустить или довести до результата из-за ошибки в коде, ограничения
/// процесса или потерянной связи. Ошибка инструмента сюда не попадает.
enum ToolRunStatus {
  running,
  waitingApproval,
  waitingUser,
  done,
  failed,
  timedOut,
  interrupted,
  denied,
  connectionLost,
  spawnFailed,
  backgroundRunning,
}

/// Запись о выполнении инструмента: аудит, карточка в ленте и связь с логом.
class ToolRun {
  const ToolRun({
    required this.id,
    required this.chatId,
    required this.messageId,
    required this.toolName,
    required this.argsJson,
    required this.status,
    required this.startedAt,
    this.command,
    this.background = false,
    this.pid,
    this.exitCode,
    this.timedOut = false,
    this.resultError = false,
    this.logPath,
    this.outputText,
    this.outputTruncated = false,
    this.resultPreview,
    this.finishedAt,
    this.toolCallId,
    this.pendingCard,
    this.control,
  });

  final String id;
  final String chatId;
  final String messageId;
  final String toolName;
  final String argsJson;
  final String? command;
  final bool background;
  final int? pid;
  final ToolRunStatus status;
  final int? exitCode;
  final bool timedOut;

  /// Инструмент выполнился, но вернул ошибку: ненулевой код выхода, неверные
  /// аргументы или ошибка операции. Это нормальный результат, который агент
  /// обрабатывает; для интерфейса это не сбой вызова.
  final bool resultError;

  final String? logPath;
  final String? outputText;
  final bool outputTruncated;
  final String? resultPreview;
  final DateTime startedAt;
  final DateTime? finishedAt;

  /// Id вызова в сообщении ассистента. У старых строк пусто: тогда ход сопоставляет вызов по имени и аргументам.
  final String? toolCallId;

  /// JSON карточки подтверждения, пока пользователь не ответил. После ответа очищается.
  final String? pendingCard;

  /// Текущий lease терминала запуска.
  ///
  /// Не хранится в БД: это ephemeral-состояние живого процесса. `null` у
  /// локального встроенного запуска означает «терминал доступен этому окну»;
  /// удалённый сервер присылает снимок даже для свободного ресурса.
  final RunControlState? control;

  bool get isActive =>
      status == ToolRunStatus.running ||
      status == ToolRunStatus.backgroundRunning ||
      status == ToolRunStatus.waitingApproval ||
      status == ToolRunStatus.waitingUser;

  ToolRun copyWith({
    String? id,
    String? chatId,
    String? messageId,
    String? toolName,
    String? argsJson,
    String? command,
    bool? background,
    ToolRunStatus? status,
    int? pid,
    int? exitCode,
    bool? timedOut,
    bool? resultError,
    String? logPath,
    bool clearLogPath = false,
    String? outputText,
    bool? outputTruncated,
    String? resultPreview,
    DateTime? startedAt,
    DateTime? finishedAt,
    String? toolCallId,
    String? pendingCard,
    bool clearPendingCard = false,
    RunControlState? control,
    bool clearControl = false,
  }) => ToolRun(
    id: id ?? this.id,
    chatId: chatId ?? this.chatId,
    messageId: messageId ?? this.messageId,
    toolName: toolName ?? this.toolName,
    argsJson: argsJson ?? this.argsJson,
    command: command ?? this.command,
    background: background ?? this.background,
    pid: pid ?? this.pid,
    status: status ?? this.status,
    exitCode: exitCode ?? this.exitCode,
    timedOut: timedOut ?? this.timedOut,
    resultError: resultError ?? this.resultError,
    logPath: clearLogPath ? null : (logPath ?? this.logPath),
    outputText: outputText ?? this.outputText,
    outputTruncated: outputTruncated ?? this.outputTruncated,
    resultPreview: resultPreview ?? this.resultPreview,
    startedAt: startedAt ?? this.startedAt,
    finishedAt: finishedAt ?? this.finishedAt,
    toolCallId: toolCallId ?? this.toolCallId,
    pendingCard: clearPendingCard ? null : (pendingCard ?? this.pendingCard),
    control: clearControl ? null : (control ?? this.control),
  );
}
