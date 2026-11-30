import 'dart:async';
import 'dart:convert';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';

/// Событие закрытия карточки. Нужно второму клиенту, чтобы убрать
/// устаревшую карточку и бейдж ожидания, даже если решение приняли в другом
/// окне.
sealed class InteractionResolution {
  const InteractionResolution({required this.chatId, this.origin});

  final String chatId;

  /// Кто, откуда и когда закрыл карточку.
  ///
  /// `null` — старый демон или внутреннее закрытие без источника. Интерфейс
  /// тогда ведёт себя как раньше и не рисует подпись устройства.
  final ActionOrigin? origin;
}

/// Подтверждение действия закрыто.
final class ApprovalResolved extends InteractionResolution {
  const ApprovalResolved({
    required super.chatId,
    required this.requestId,
    this.action,
    super.origin,
  });

  final String requestId;

  /// Что именно выбрали. `null` — старый сервер присылал только факт
  /// закрытия, и интерфейс не может отличить подтверждение от отказа.
  final ApprovalAction? action;
}

/// Вопрос агента получил ответ.
final class QuestionResolved extends InteractionResolution {
  const QuestionResolved({
    required super.chatId,
    required this.questionId,
    super.origin,
  });

  final String questionId;
}

/// Выбор по откату файлов сделан.
final class EditFileChangesResolved extends InteractionResolution {
  const EditFileChangesResolved({
    required super.chatId,
    required this.requestId,
    this.choice,
    super.origin,
  });

  final String requestId;

  /// Что выбрали в карточке файлов. `null` — старый сервер.
  final EditFileChangesChoice? choice;
}

/// Что пользователь выбрал в карточке подтверждения.
enum ApprovalAction { deny, allowOnce, allowTurn, allowChat }

/// Риск действия, которое просит подтверждения.
///
/// Уровень нужен серверу, а не интерфейсу: устройство с ограниченными правами
/// может подтвердить обычную запись, но опасное действие — только доверенное
/// представление. Клиент лишь показывает объяснение, а решение принимает
/// сервер по этому полю.
enum ApprovalRisk {
  /// Чтение, которое политика всё-таки попросила подтвердить: diff-просмотр
  /// или чтение чувствительного пути. Файлы не меняются.
  read,

  /// Создание или изменение файла и обычные настройки приложения. Ошибку
  /// можно откатить изменениями хода.
  write,

  /// Удаление, перенос, произвольная команда или внешний инструмент с
  /// неизвестным эффектом. Такое действие может уничтожить данные, поэтому
  /// его нельзя подтверждать с несопряжённого устройства.
  destructive;

  /// Уровень для старого клиента или сохранённой карточки без поля.
  ///
  /// Пишем `write`, а не `destructive`: обновление демона не должно внезапно
  /// запрещать подтверждение уже показанной карточки на телефоне. Новые
  /// карточки всегда приходят с явным уровнем.
  static ApprovalRisk parse(Object? value) => switch (value) {
    'read' => read,
    'destructive' => destructive,
    _ => write,
  };

  /// Уровень по имени инструмента для карточки, сохранённой до появления поля.
  ///
  /// Полный аргумент команды в старой карточке недоступен, поэтому
  /// `run_command` считается опасным целиком: лучше попросить доверенное
  /// устройство, чем пропустить destructive-approve.
  static ApprovalRisk forTool(String toolName) => switch (toolName) {
    'run_command' || 'delete_file' || 'move_path' => destructive,
    _ => write,
  };
}

/// Решение по карточке. [reason] заполняется только для отказа с пояснением.
final class ApprovalDecision {
  const ApprovalDecision.deny({this.reason}) : action = ApprovalAction.deny;

  const ApprovalDecision.allowOnce()
    : action = ApprovalAction.allowOnce,
      reason = null;

  const ApprovalDecision.allowTurn()
    : action = ApprovalAction.allowTurn,
      reason = null;

  const ApprovalDecision.allowChat()
    : action = ApprovalAction.allowChat,
      reason = null;

  final ApprovalAction action;
  final String? reason;

  bool get allowed => action != ApprovalAction.deny;
}

/// Запрос на подтверждение действия (run_command / write_file / edit_file / trust).
class ApprovalRequest {
  const ApprovalRequest({
    required this.id,
    required this.chatId,
    required this.toolName,
    required this.summary,
    required this.reason,
    this.diff,
    this.turnId,
    this.permissionKey,
    this.grantable = true,
    this.risk = ApprovalRisk.write,
    this.requiresTrustedDevice = false,
    this.requiresApprovalPolicy = false,
    this.answerDraft = InteractionDraft.empty,
  });

  final String id;
  final String chatId;
  final String toolName;

  /// Текст для карточки: команда или путь файла.
  final String summary;

  /// Почему нужен approve (Ask-правило).
  final String reason;

  /// Построчный diff для write/edit, если применимо.
  final String? diff;

  /// Пользовательское сообщение, в рамках которого действует разрешение «для хода».
  final String? turnId;

  /// Точный ключ разрешения: инструмент + то, что показано в карточке.
  final String? permissionKey;

  /// Можно ли выдать разрешение на ход или чат.
  final bool grantable;

  /// Риск действия. Сервер по нему решает, хватает ли прав у устройства.
  final ApprovalRisk risk;

  /// Подтверждение возможно только с сопряжённого устройства.
  ///
  /// Поле приходит от сервера, который уже знает доверие текущего
  /// представления. Старый сервер его не присылает, и тогда остаётся прежнее
  /// поведение: кнопки показывает манифест возможностей.
  final bool requiresTrustedDevice;

  /// Серверная политика подтверждений текущего устройства не разрешает это
  /// действие.
  ///
  /// В отличие от [requiresTrustedDevice], это не только destructive: политика
  /// `none` запрещает и безопасные подтверждения. Поле приходит от сервера,
  /// который уже знает сохранённую политику, а не из манифеста интерфейса.
  /// Старый сервер его не присылает, и тогда остаётся прежняя проверка по
  /// [requiresTrustedDevice].
  final bool requiresApprovalPolicy;

  /// Черновик причины отказа, общий для всех устройств.
  ///
  /// Причина необязательна, но пользователь может начать формулировать её на
  /// телефоне и закончить на десктопе. Пустой черновик означает, что отказ
  /// ещё не начинали писать.
  final InteractionDraft answerDraft;

  ApprovalRequest copyWith({
    String? id,
    String? chatId,
    String? toolName,
    String? summary,
    String? reason,
    String? diff,
    String? turnId,
    String? permissionKey,
    bool? grantable,
    ApprovalRisk? risk,
    bool? requiresTrustedDevice,
    bool? requiresApprovalPolicy,
    InteractionDraft? answerDraft,
  }) => ApprovalRequest(
    id: id ?? this.id,
    chatId: chatId ?? this.chatId,
    toolName: toolName ?? this.toolName,
    summary: summary ?? this.summary,
    reason: reason ?? this.reason,
    diff: diff ?? this.diff,
    turnId: turnId ?? this.turnId,
    permissionKey: permissionKey ?? this.permissionKey,
    grantable: grantable ?? this.grantable,
    risk: risk ?? this.risk,
    requiresTrustedDevice: requiresTrustedDevice ?? this.requiresTrustedDevice,
    requiresApprovalPolicy:
        requiresApprovalPolicy ?? this.requiresApprovalPolicy,
    answerDraft: answerDraft ?? this.answerDraft,
  );
}

/// Вид карточки, у которой есть синхронизируемый черновик ответа.
///
/// Черновик принадлежит самой карточке, а не чату: вопрос и подтверждение
/// живут независимо и могут быть открыты на разных экранах.
enum InteractionDraftKind { question, approval }

/// Кто последним изменил черновик карточки.
///
/// Поля нужны серверу, чтобы подписать черновик именем устройства и отличить
/// собственное изменение от чужого. [sessionId] не уходит клиентам: это
/// внутренний ключ представления, а не данные для интерфейса.
final class InteractionDraftAuthor {
  const InteractionDraftAuthor({
    this.sessionId = '',
    this.clientId = '',
    this.deviceName = '',
  });

  /// Черновик изменён без сессии: локальный режим или старый клиент.
  static const none = InteractionDraftAuthor();

  final String sessionId;
  final String clientId;
  final String deviceName;
}

/// Черновик ответа на карточку взаимодействия.
///
/// Пользователь может начать печатать на одном устройстве и закончить на
/// другом. Текст живёт рядом с карточкой, а [revision] защищает от затирания
/// чужой правки: запись с устаревшей ревизией отклоняется, как у черновика
/// композера.
final class InteractionDraft {
  const InteractionDraft({
    this.text = '',
    this.revision = 0,
    this.authorDeviceName = '',
    this.authorClientId = '',
    this.authorSessionId = '',
    this.own = false,
    this.updatedAt,
  });

  /// Пустой черновик: карточка ещё не редактировалась.
  static const empty = InteractionDraft();

  final String text;

  /// Версия черновика. Растёт при каждом сохранении.
  final int revision;

  /// Имя устройства, с которого пришла последняя правка.
  final String authorDeviceName;

  /// Стабильный id установки автора. Может быть пустым у старого клиента.
  final String authorClientId;

  /// Сессия автора. Заполняется на сервере и не сериализуется клиентам.
  final String authorSessionId;

  /// Черновик изменён текущим представлением.
  ///
  /// Признак вычисляет сервер для каждого SSE-соединения: одно и то же
  /// событие приходит всем окнам, а подпись «печатает …» нужна только там,
  /// где печатает кто-то другой.
  final bool own;

  /// Когда черновик изменился. `null` у пустого черновика.
  final DateTime? updatedAt;

  bool get isEmpty => text.isEmpty;

  InteractionDraft copyWith({
    String? text,
    int? revision,
    String? authorDeviceName,
    String? authorClientId,
    String? authorSessionId,
    bool? own,
    DateTime? updatedAt,
  }) => InteractionDraft(
    text: text ?? this.text,
    revision: revision ?? this.revision,
    authorDeviceName: authorDeviceName ?? this.authorDeviceName,
    authorClientId: authorClientId ?? this.authorClientId,
    authorSessionId: authorSessionId ?? this.authorSessionId,
    own: own ?? this.own,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

/// Черновик карточки изменился. Событие уходит всем открытым экранам чата,
/// чтобы поле ответа обновилось без отдельного запроса.
final class InteractionDraftChange {
  const InteractionDraftChange({
    required this.kind,
    required this.cardId,
    required this.chatId,
    required this.draft,
  });

  final InteractionDraftKind kind;
  final String cardId;
  final String chatId;
  final InteractionDraft draft;
}

/// Конфликт черновика ответа: локальный текст не совпадает с последней
/// серверной версией.
///
/// Хранится в состоянии экрана, а не в домене: пользователь сам решает,
/// оставить своё или взять чужое.
final class InteractionDraftConflict {
  const InteractionDraftConflict({
    required this.kind,
    required this.cardId,
    required this.local,
    required this.remote,
  });

  final InteractionDraftKind kind;
  final String cardId;
  final InteractionDraft local;

  /// Последняя версия, которую принял сервер.
  final InteractionDraft remote;
}

/// Результат сохранения черновика карточки.
sealed class InteractionDraftSaveResult {
  const InteractionDraftSaveResult();
}

/// Черновик сохранён; [draft] содержит новую ревизию и автора.
final class InteractionDraftSaved extends InteractionDraftSaveResult {
  const InteractionDraftSaved(this.draft);

  final InteractionDraft draft;
}

/// Карточку уже закрыли: сохранять нечего.
final class InteractionDraftMissing extends InteractionDraftSaveResult {
  const InteractionDraftMissing();
}

/// Ревизия устарела: другой экран успел изменить черновик.
final class InteractionDraftStale extends InteractionDraftSaveResult {
  const InteractionDraftStale(this.current);

  /// Актуальная версия на сервере.
  final InteractionDraft current;
}

/// Вопрос агента пользователю (ask_user).
class UserQuestion {
  const UserQuestion({
    required this.id,
    required this.chatId,
    required this.text,
    this.answerDraft = InteractionDraft.empty,
  });

  final String id;
  final String chatId;
  final String text;

  /// Черновик ответа, общий для всех устройств.
  final InteractionDraft answerDraft;

  UserQuestion copyWith({
    String? id,
    String? chatId,
    String? text,
    InteractionDraft? answerDraft,
  }) => UserQuestion(
    id: id ?? this.id,
    chatId: chatId ?? this.chatId,
    text: text ?? this.text,
    answerDraft: answerDraft ?? this.answerDraft,
  );
}

/// Текст карточки подтверждения, который нужно показать снова после перезапуска.
/// В базе лежит JSON в поле pendingCard запуска, пока его статус — waitingApproval.
class PendingCard {
  const PendingCard({
    required this.summary,
    required this.reason,
    this.diff,
    this.turnId,
    this.permissionKey,
    this.grantable = true,
    this.risk,
  });

  /// Команда или путь, как на карточке.
  final String summary;

  /// Почему нужно подтверждение.
  final String reason;

  /// Построчный diff для записи файла. Пустая строка не хранится.
  final String? diff;

  /// Ход и точный ключ нужны, чтобы после перезапуска работали области
  /// «для хода» и «для чата».
  final String? turnId;
  final String? permissionKey;
  final bool grantable;

  /// Риск действия. Хранится вместе с карточкой, чтобы после перезапуска
  /// сервер не потерял право решать, какое устройство может подтвердить.
  /// `null` — карточка сохранена до появления уровня: при открытии риск
  /// выводится из имени инструмента.
  final ApprovalRisk? risk;

  /// JSON для колонки `pending_card`.
  String encode() => jsonEncode({
    'summary': summary,
    'reason': reason,
    if (diff != null && diff!.isNotEmpty) 'diff': diff,
    if (turnId != null) 'turnId': turnId,
    if (permissionKey != null) 'permissionKey': permissionKey,
    if (!grantable) 'grantable': false,
    if (risk != null) 'risk': risk!.name,
  });

  /// Разбирает JSON карточки. Битый или пустой текст даёт null: карточку всё равно можно
  /// собрать из команды запуска, но без причины и diff.
  static PendingCard? tryDecode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      final summary = json['summary'];
      final reason = json['reason'];
      if (summary is! String || reason is! String) return null;
      final diff = json['diff'];
      final turnId = json['turnId'];
      final permissionKey = json['permissionKey'];
      final grantable = json['grantable'];
      return PendingCard(
        summary: summary,
        reason: reason,
        diff: diff is String && diff.isNotEmpty ? diff : null,
        turnId: turnId is String && turnId.isNotEmpty ? turnId : null,
        permissionKey: permissionKey is String && permissionKey.isNotEmpty
            ? permissionKey
            : null,
        grantable: grantable != false,
        risk: json['risk'] == null ? null : ApprovalRisk.parse(json['risk']),
      );
    } on FormatException {
      return null;
    }
  }
}

/// Единая точка ожидания решений пользователя. Агент ждёт [requestApproval]/[askUser];
/// UI отвечает через [resolveApproval]/[answer]. Stop отменяет все ожидания чата.
///
/// Сами карты живут только в памяти процесса. Долгая отметка «ответа ещё не было» —
/// статус ToolRun `waitingUser` / `waitingApproval`. Пока он такой, открытие чата
/// регистрирует карточку здесь заново. Отказ, ответ и остановка хода меняют статус,
/// и карточка больше не появляется.
@singleton
class InteractionBroker {
  final _approvalRequests = StreamController<ApprovalRequest>.broadcast();
  final _questions = StreamController<UserQuestion>.broadcast();
  final _editFileChangesRequests =
      StreamController<EditFileChangesRequest>.broadcast();
  final _resolutions = StreamController<InteractionResolution>.broadcast();
  final _draftChanges = StreamController<InteractionDraftChange>.broadcast();
  final Map<String, Completer<ApprovalDecision>> _approvals = {};
  final Map<String, Completer<String?>> _answers = {};
  final Map<String, Completer<EditFileChangesChoice>> _editFileChanges = {};
  final Map<String, ApprovalRequest> _pendingApprovals = {};
  final Map<String, UserQuestion> _pendingQuestions = {};
  final Map<String, EditFileChangesRequest> _pendingEditFileChanges = {};

  /// Ключи действий, уже применивших ответ к вопросу. Повторная доставка
  /// действия из уведомления несёт тот же [answerId] и не должна будить агента
  /// второй раз, даже если карточка уже удалена из очереди.
  ///
  /// Значение — набор ключей одного вопроса: дубликатом считается совпадение
  /// ключа, а не самого id вопроса. Запись живёт до `askUser` с тем же id:
  /// карточку могли показать снова после перезапуска или открытия чата, и
  /// новый ответ не должен блокироваться старым.
  final Map<String, Set<String>> _answeredActions = {};

  /// Сколько вопросов помнить для защиты от повторов.
  static const _maxAnsweredQuestions = 256;

  /// Разрешения «для хода» и «для чата». Ключ — точная пара инструмента и
  /// текста карточки; широких шаблонов здесь нет.
  final Map<String, Set<String>> _turnGrants = {};
  final Map<String, Set<String>> _chatGrants = {};

  Stream<ApprovalRequest> get approvalRequests => _approvalRequests.stream;

  Stream<UserQuestion> get questions => _questions.stream;

  Stream<EditFileChangesRequest> get editFileChangesRequests =>
      _editFileChangesRequests.stream;

  /// Закрытые карточки: подтверждения, вопросы и выбор откатов файлов.
  Stream<InteractionResolution> get resolutions => _resolutions.stream;

  /// Черновики ответов на карточки: текст изменился на одном из устройств.
  Stream<InteractionDraftChange> get draftChanges => _draftChanges.stream;

  /// Чаты, в которых есть хотя бы одна неотвеченная карточка.
  Set<String> get waitingChatIds => {
    for (final request in _pendingApprovals.values) request.chatId,
    for (final question in _pendingQuestions.values) question.chatId,
    for (final request in _pendingEditFileChanges.values) request.chatId,
  };

  /// Все неотвеченные подтверждения. Нужны сводке внимания: ей нужен не один
  /// чат, а полный снимок ожидающих решений.
  List<ApprovalRequest> get allPendingApprovals =>
      List.unmodifiable(_pendingApprovals.values);

  List<ApprovalRequest> pendingApprovals(String chatId) => [
    for (final r in _pendingApprovals.values)
      if (r.chatId == chatId) r,
  ];

  /// Неотвеченное подтверждение по id или `null`, если карточка уже закрыта.
  ///
  /// Нужен серверу в момент решения: он проверяет риск по исходной карточке,
  /// а не по полю из запроса клиента, которое можно подделать.
  ApprovalRequest? pendingApproval(String id) => _pendingApprovals[id];

  /// Все неотвеченные вопросы агента.
  List<UserQuestion> get allPendingQuestions =>
      List.unmodifiable(_pendingQuestions.values);

  /// Все необработанные запросы отката файлов.
  List<EditFileChangesRequest> get allPendingEditFileChanges =>
      List.unmodifiable(_pendingEditFileChanges.values);

  List<UserQuestion> pendingQuestions(String chatId) => [
    for (final q in _pendingQuestions.values)
      if (q.chatId == chatId) q,
  ];

  /// Неотвеченный вопрос по id или `null`, если карточка уже закрыта.
  ///
  /// Сервер берёт по нему чат ответа: id вопроса не содержит чата, а тело
  /// запроса могла прислать старая сборка.
  UserQuestion? pendingQuestion(String id) => _pendingQuestions[id];

  List<EditFileChangesRequest> pendingEditFileChanges(String chatId) => [
    for (final request in _pendingEditFileChanges.values)
      if (request.chatId == chatId) request,
  ];

  /// Необработанный выбор отката файлов по id или `null`.
  ///
  /// Нужен серверу по той же причине, что и [pendingQuestion].
  EditFileChangesRequest? pendingEditFileChangesRequest(String id) =>
      _pendingEditFileChanges[id];

  Future<ApprovalDecision> requestApproval(ApprovalRequest request) {
    final completer = Completer<ApprovalDecision>();
    _approvals[request.id] = completer;
    // Карточку могли показать снова после перезапуска: черновик причины
    // отказа принадлежит карточке, и повторная регистрация не должна его
    // стирать.
    final previous = _pendingApprovals[request.id];
    _pendingApprovals[request.id] = previous == null
        ? request
        : request.copyWith(answerDraft: previous.answerDraft);
    _approvalRequests.add(_pendingApprovals[request.id]!);
    return completer.future;
  }

  /// Сохраняет черновик ответа на вопрос.
  ///
  /// [expectedRevision] — версия, на которой основан текст. Устаревшая
  /// ревизия возвращает [InteractionDraftStale], чтобы экран показал
  /// конфликт, а не затёр чужую правку. Закрытая карточка — не ошибка
  /// синхронизации: пользователь мог ответить в другом окне, пока это
  /// печатало.
  InteractionDraftSaveResult saveQuestionDraft(
    String questionId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) {
    final question = _pendingQuestions[questionId];
    if (question == null) return const InteractionDraftMissing();
    if (expectedRevision != null &&
        expectedRevision != question.answerDraft.revision) {
      return InteractionDraftStale(question.answerDraft);
    }
    final draft = _nextDraft(question.answerDraft, text, author);
    _pendingQuestions[questionId] = question.copyWith(answerDraft: draft);
    _draftChanges.add(
      InteractionDraftChange(
        kind: InteractionDraftKind.question,
        cardId: questionId,
        chatId: question.chatId,
        draft: draft,
      ),
    );
    return InteractionDraftSaved(draft);
  }

  /// Сохраняет черновик причины отказа. Правила те же, что у вопроса.
  InteractionDraftSaveResult saveApprovalDraft(
    String requestId,
    String text, {
    int? expectedRevision,
    InteractionDraftAuthor author = InteractionDraftAuthor.none,
  }) {
    final request = _pendingApprovals[requestId];
    if (request == null) return const InteractionDraftMissing();
    if (expectedRevision != null &&
        expectedRevision != request.answerDraft.revision) {
      return InteractionDraftStale(request.answerDraft);
    }
    final draft = _nextDraft(request.answerDraft, text, author);
    _pendingApprovals[requestId] = request.copyWith(answerDraft: draft);
    _draftChanges.add(
      InteractionDraftChange(
        kind: InteractionDraftKind.approval,
        cardId: requestId,
        chatId: request.chatId,
        draft: draft,
      ),
    );
    return InteractionDraftSaved(draft);
  }

  /// Следующая версия черновика. Автор меняется вместе с текстом, ревизия
  /// растёт всегда — даже при повторном сохранении того же текста с другого
  /// устройства, иначе порядок событий на клиентах разошёлся бы.
  InteractionDraft _nextDraft(
    InteractionDraft current,
    String text,
    InteractionDraftAuthor author,
  ) => InteractionDraft(
    text: text,
    revision: current.revision + 1,
    authorDeviceName: author.deviceName,
    authorClientId: author.clientId,
    authorSessionId: author.sessionId,
    updatedAt: DateTime.now().toUtc(),
  );

  /// Записывает решение и, если разрешение выдано на ход или чат, запоминает
  /// точный ключ. Широких разрешений нет: изменившаяся команда спросит снова.
  ///
  /// [origin] попадает в событие закрытия: соседние экраны видят, с какого
  /// устройства приняли решение. Это подпись, а не проверка прав — доступ
  /// проверяет сервер до вызова брокера.
  void resolveApproval(
    String requestId,
    ApprovalDecision decision, {
    ActionOrigin? origin,
  }) {
    final request = _pendingApprovals.remove(requestId);
    final completer = _approvals.remove(requestId);
    if (decision.allowed && request != null && request.grantable) {
      final key = request.permissionKey;
      if (key != null && key.isNotEmpty) {
        if (decision.action == ApprovalAction.allowTurn &&
            request.turnId != null) {
          _turnGrants.putIfAbsent(request.turnId!, () => {}).add(key);
        } else if (decision.action == ApprovalAction.allowChat) {
          _chatGrants.putIfAbsent(request.chatId, () => {}).add(key);
        }
      }
    }
    if (completer != null && !completer.isCompleted) {
      completer.complete(decision);
    }
    if (request != null) {
      _resolutions.add(
        ApprovalResolved(
          chatId: request.chatId,
          requestId: requestId,
          action: decision.action,
          origin: origin,
        ),
      );
    }
  }

  /// Есть ли уже разрешение на этот точный ключ в ходе или чате.
  bool hasGrant({
    required String chatId,
    required String? turnId,
    required String key,
  }) {
    if (turnId != null && (_turnGrants[turnId]?.contains(key) ?? false)) {
      return true;
    }
    return _chatGrants[chatId]?.contains(key) ?? false;
  }

  /// Сбрасывает разрешения чата при удалении и разрешения хода при правке.
  void clearChatGrants(String chatId) => _chatGrants.remove(chatId);

  void clearTurnGrants(String turnId) => _turnGrants.remove(turnId);

  Future<String?> askUser(String chatId, String id, String text) {
    // Вопрос могли показать снова после перезапуска или повторного открытия
    // чата: старые ключи действий на тот же run id больше не должны
    // блокировать новый ответ.
    _answeredActions.remove(id);
    final completer = Completer<String?>();
    // Повторное открытие карточки не должно стирать уже набранный ответ:
    // черновик принадлежит карточке, а не конкретному показу.
    final previous = _pendingQuestions[id];
    final question = UserQuestion(
      id: id,
      chatId: chatId,
      text: text,
      answerDraft: previous?.answerDraft ?? InteractionDraft.empty,
    );
    _answers[id] = completer;
    _pendingQuestions[id] = question;
    _questions.add(question);
    return completer.future;
  }

  /// Отвечает на вопрос. Повторная доставка того же действия ничего не делает.
  ///
  /// [answerId] — ключ идемпотентности действия из уведомления. Повтор с тем
  /// же ключом не создаёт второй ответ и не будит агента второй раз; ключ
  /// хранится, чтобы повторная доставка оставалась безопасной и после того,
  /// как карточка исчезла из очереди. Ответ без ключа от повторного действия
  /// не отличить: его отсекает отсутствие вопроса в очереди.
  ///
  /// [origin] — с какого устройства пришёл ответ; попадает в событие
  /// [QuestionResolved], чтобы остальные окна объяснили закрытие карточки.
  void answer(
    String questionId,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) {
    final answered = _answeredActions[questionId];
    // Ключ проверяется до очереди: повторная доставка уже применённого
    // действия не должна отвечать на вопрос повторно.
    if (answered != null && (answerId == null || answered.contains(answerId))) {
      return;
    }
    final question = _pendingQuestions.remove(questionId);
    final completer = _answers.remove(questionId);
    if (completer != null && !completer.isCompleted) completer.complete(text);
    if (question != null) {
      if (answerId != null) _rememberAnsweredAction(questionId, answerId);
      _resolutions.add(
        QuestionResolved(
          chatId: question.chatId,
          questionId: questionId,
          origin: origin,
        ),
      );
    }
  }

  /// Запоминает ключ уже применённого действия, ограничивая память.
  ///
  /// Окно повторов невелико: действие из уведомления доставляется один раз,
  /// максимум с короткой задержкой. Держать историю за весь срок жизни демона
  /// незачем, иначе она росла бы вместе с числом вопросов.
  void _rememberAnsweredAction(String questionId, String answerId) {
    (_answeredActions[questionId] ??= <String>{}).add(answerId);
    while (_answeredActions.length > _maxAnsweredQuestions) {
      _answeredActions.remove(_answeredActions.keys.first);
    }
  }

  /// Спросить, откатывать ли файлы перед правкой или укорочением истории.
  Future<EditFileChangesChoice> requestEditFileChanges(
    EditFileChangesRequest request,
  ) {
    final completer = Completer<EditFileChangesChoice>();
    _editFileChanges[request.id] = completer;
    _pendingEditFileChanges[request.id] = request;
    _editFileChangesRequests.add(request);
    return completer.future;
  }

  void resolveEditFileChanges(
    String requestId,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) {
    final request = _pendingEditFileChanges.remove(requestId);
    final completer = _editFileChanges.remove(requestId);
    if (completer != null && !completer.isCompleted) completer.complete(choice);
    if (request != null) {
      _resolutions.add(
        EditFileChangesResolved(
          chatId: request.chatId,
          requestId: requestId,
          choice: choice,
          origin: origin,
        ),
      );
    }
  }

  /// Stop: все ожидания чата получают отказ/пустой ответ, чтобы цикл агента завершился.
  ///
  /// [origin] — устройство, с которого нажали Stop. Оно же подписывает
  /// закрытие всех карточек чата: для соседнего экрана это одно действие, а
  /// не несколько независимых решений.
  void cancelChat(String chatId, {ActionOrigin? origin}) {
    for (final request in pendingApprovals(chatId)) {
      resolveApproval(
        request.id,
        const ApprovalDecision.deny(),
        origin: origin,
      );
    }
    for (final question in pendingQuestions(chatId)) {
      answer(question.id, null, origin: origin);
    }
    for (final request in pendingEditFileChanges(chatId)) {
      resolveEditFileChanges(
        request.id,
        EditFileChangesChoice.cancel,
        origin: origin,
      );
    }
  }
}
