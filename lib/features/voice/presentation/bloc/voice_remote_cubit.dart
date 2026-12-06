/// Состояние и команды голосового пульта с телефона.
library;

import 'dart:async';

import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/features/voice/domain/voice_command.dart';
import 'package:probably_works/features/voice/domain/voice_remote_actions.dart';
import 'package:probably_works/features/voice/presentation/voice_capture.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/logging/app_log.dart';

/// Что делает пульт прямо сейчас.
enum VoiceRemotePhase {
  /// Микрофон закрыт, можно начинать.
  idle,

  /// Запись запускается: проверяется модель и разрешение.
  starting,

  /// Идёт запись и распознавание.
  listening,

  /// Запись остановлена, распознаватель отдаёт итоговый текст.
  recognizing,

  /// Команда разобрана и выполняется на сервере.
  executing,
}

/// Вид ответа пульта.
enum VoiceReplyKind {
  status,
  help,
  unclear,
  missingWakeWord,
  offline,
  noChat,
  chooseChat,
  stopped,
  paused,
  resumed,
  approvalPending,
  approvalForbidden,
  approved,
  declined,
  noPendingApproval,
  ambiguousApproval,
  dictated,
  dictateEmpty,
  failed,
}

/// Один ответ пульта. Хранится в памяти экрана как короткая история.
final class VoiceRemoteReply extends Equatable {
  const VoiceRemoteReply({
    required this.id,
    required this.kind,
    required this.createdAt,
    this.transcript,
    this.chatTitle,
    this.detail,
    this.approval,
    this.topChat,
    this.running = 0,
    this.waiting = 0,
    this.queued = 0,
    this.captureProblem,
  });

  /// Монотонный id для озвучивания: один ответ произносится один раз.
  final int id;

  final VoiceReplyKind kind;
  final DateTime createdAt;

  /// Что услышал распознаватель. Null для ответов, не связанных с речью.
  final String? transcript;

  /// Название выбранного чата для текста ответа.
  final String? chatTitle;

  /// Пояснение: текст ошибки, команда или продиктованный фрагмент.
  final String? detail;

  /// Карточка, к которой относится ответ.
  final ApprovalRequest? approval;

  /// Чат, о котором был отчёт статуса.
  final AgentOverviewItem? topChat;

  /// Счётчики на момент ответа: история не должна меняться задним числом.
  final int running;
  final int waiting;
  final int queued;

  /// Причина, по которой запись не дала текста.
  final VoiceCaptureProblem? captureProblem;

  @override
  List<Object?> get props => [
    id,
    kind,
    createdAt,
    transcript,
    chatTitle,
    detail,
    approval,
    topChat,
    running,
    waiting,
    queued,
    captureProblem,
  ];
}

/// Состояние пульта.
final class VoiceRemoteState extends Equatable {
  const VoiceRemoteState({
    this.status = AgentStatus.connecting,
    this.overview = AgentOverview.empty,
    this.supported = true,
    this.loading = true,
    this.error,
    this.selectedChatId,
    this.phase = VoiceRemotePhase.idle,
    this.partialText = '',
    this.confirmation,
    this.replies = const [],
  });

  final AgentStatus status;
  final AgentOverview overview;

  /// Сервер поддерживает пульт агента. Старый демон его не отдаёт.
  final bool supported;

  final bool loading;

  /// Ошибка последнего чтения снимка. Пульт продолжает показывать последний.
  final String? error;

  /// Чат, к которому относятся команды. Null — пользователь ещё не выбрал,
  /// а активных чатов несколько.
  final String? selectedChatId;

  final VoiceRemotePhase phase;

  /// Промежуточный текст распознавания.
  final String partialText;

  /// Подтверждение, которое ждёт нажатия на экране.
  final ApprovalRequest? confirmation;

  /// Ответы пульта, старые сверху.
  final List<VoiceRemoteReply> replies;

  VoiceRemoteReply? get lastReply => replies.isEmpty ? null : replies.last;

  bool get listening =>
      phase == VoiceRemotePhase.listening || phase == VoiceRemotePhase.starting;

  bool get busy => phase != VoiceRemotePhase.idle;

  /// Чат, выбранный явно или единственный активный.
  AgentOverviewItem? get selectedChat {
    final id = selectedChatId;
    if (id == null) {
      return overview.items.length == 1 ? overview.items.single : null;
    }
    for (final item in overview.items) {
      if (item.chatId == id) return item;
    }
    return null;
  }

  VoiceRemoteState copyWith({
    AgentStatus? status,
    AgentOverview? overview,
    bool? supported,
    bool? loading,
    String? error,
    bool clearError = false,
    String? selectedChatId,
    bool clearSelectedChat = false,
    VoiceRemotePhase? phase,
    String? partialText,
    ApprovalRequest? confirmation,
    bool clearConfirmation = false,
    List<VoiceRemoteReply>? replies,
  }) => VoiceRemoteState(
    status: status ?? this.status,
    overview: overview ?? this.overview,
    supported: supported ?? this.supported,
    loading: loading ?? this.loading,
    error: clearError ? null : (error ?? this.error),
    selectedChatId: clearSelectedChat
        ? null
        : (selectedChatId ?? this.selectedChatId),
    phase: phase ?? this.phase,
    partialText: partialText ?? this.partialText,
    confirmation: clearConfirmation
        ? null
        : (confirmation ?? this.confirmation),
    replies: replies ?? this.replies,
  );

  @override
  List<Object?> get props => [
    status,
    overview,
    supported,
    loading,
    error,
    selectedChatId,
    phase,
    partialText,
    confirmation,
    replies,
  ];
}

/// Голосовой пульт: слушает, разбирает команду и выполняет её.
///
/// Пульт не является вторым чатом. Он не отправляет сообщения и не запускает
/// ходы: безопасные команды (статус, остановка, пауза, продолжение, отказ)
/// выполняются сразу, а подтверждение всегда требует нажатия на экране, даже
/// если распознавание уверено в слове «подтверди». Продиктованный текст
/// попадает только в черновик и синхронизируется с десктопом через
/// `draftChanged`.
final class VoiceRemoteCubit extends Cubit<VoiceRemoteState> {
  VoiceRemoteCubit({
    required AgentStatus status,
    required Stream<AgentStatus> statusChanges,
    required this.overviewApi,
    required this.actions,
    required this.capture,
    Stream<void>? reconnects,
    Stream<void>? resumes,
  }) : super(VoiceRemoteState(status: status)) {
    _captureSub = capture.events.listen(_onCapture);
    _overviewSub = overviewApi.agentOverviewChanges.listen(_onOverview);
    _statusSub = statusChanges.listen(_onStatus);
    // Снимок не журналируется для повтора: после обрыва или продолжения
    // потока его нужно перечитать, иначе пульт останется на старом списке
    // чатов и счётчиках решений.
    _reconnectSub = reconnects?.listen((_) {
      unawaited(refresh(force: true));
    });
    _resumeSub = resumes?.listen((_) {
      unawaited(refresh(force: true));
    });
    unawaited(refresh(force: true));
  }

  final AgentOverviewApi overviewApi;
  final VoiceRemoteActions actions;
  final VoiceCommandCapture capture;

  late final StreamSubscription<VoiceCaptureEvent> _captureSub;
  late final StreamSubscription<AgentOverview> _overviewSub;
  late final StreamSubscription<AgentStatus> _statusSub;
  StreamSubscription<void>? _reconnectSub;
  StreamSubscription<void>? _resumeSub;

  /// Сколько ответов пульт помнит. История — подсказка на экране, а не журнал
  /// действий: длинный список превратил бы узкую поверхность во второй чат.
  static const maxReplies = 20;

  /// Читает свежий снимок пульта.
  Future<void> refresh({bool force = false}) async {
    if (isClosed) return;
    if (state.overview.items.isEmpty && !state.loading) {
      emit(state.copyWith(loading: true, clearError: true));
    }
    final baseline = state.overview.revision;
    try {
      final snapshot = await overviewApi.agentOverview();
      if (isClosed) return;
      _onOverview(
        snapshot,
        force: force && state.overview.revision == baseline,
      );
    } on AgentApiException catch (error) {
      if (isClosed) return;
      if (error.status == 404 || error.code == 'not_supported') {
        emit(
          state.copyWith(
            overview: AgentOverview.empty,
            loading: false,
            supported: false,
            clearError: true,
            clearSelectedChat: true,
          ),
        );
        return;
      }
      emit(state.copyWith(loading: false, error: '$error'));
    } on Object catch (error) {
      if (isClosed) return;
      emit(state.copyWith(loading: false, error: '$error'));
    }
  }

  /// Начинает запись команды.
  ///
  /// Офлайн запись не открывается: звук распознаёт агент, а не телефон.
  /// Пульт честно говорит «нет связи» и не запоминает намерение на потом.
  Future<void> startListening() async {
    if (isClosed || state.busy) return;
    if (!state.supported) return;
    if (state.status != AgentStatus.online) {
      _reply(VoiceReplyKind.offline);
      return;
    }
    emit(state.copyWith(phase: VoiceRemotePhase.starting, partialText: ''));
    try {
      await capture.start();
    } on Object catch (error, stack) {
      AppLog.root.warning('voice remote cannot start capture', error, stack);
      _failCapture(VoiceCaptureProblem.failed, '$error');
    }
  }

  /// Останавливает запись и ждёт распознанный текст.
  Future<void> stopListening() async {
    if (isClosed ||
        (state.phase != VoiceRemotePhase.listening &&
            state.phase != VoiceRemotePhase.starting)) {
      return;
    }
    emit(state.copyWith(phase: VoiceRemotePhase.recognizing));
    try {
      await capture.finish();
    } on Object catch (error, stack) {
      AppLog.root.warning('voice remote cannot finish capture', error, stack);
      _failCapture(VoiceCaptureProblem.failed, '$error');
    }
  }

  /// Отменяет запись без выполнения команды.
  Future<void> cancelListening() async {
    if (isClosed || !state.listening) return;
    try {
      await capture.cancel();
    } on Object catch (error, stack) {
      AppLog.root.warning('voice remote cannot cancel capture', error, stack);
    }
    if (isClosed) return;
    emit(state.copyWith(phase: VoiceRemotePhase.idle, partialText: ''));
  }

  /// Выбирает чат для следующих команд.
  void selectChat(String chatId) {
    if (isClosed) return;
    final exists = state.overview.items.any((item) => item.chatId == chatId);
    if (!exists) return;
    emit(state.copyWith(selectedChatId: chatId, clearConfirmation: true));
  }

  /// Подтверждает карточку после нажатия на экране.
  Future<void> confirmApproval() async {
    final approval = state.confirmation;
    if (isClosed || approval == null || state.busy) return;
    if (state.status != AgentStatus.online) {
      _reply(VoiceReplyKind.offline);
      return;
    }
    if (approval.requiresTrustedDevice || approval.requiresApprovalPolicy) {
      _reply(
        VoiceReplyKind.approvalForbidden,
        approval: approval,
        chatTitle: _selectedTitle(),
      );
      return;
    }
    emit(state.copyWith(phase: VoiceRemotePhase.executing));
    try {
      await actions.approve(approval.id);
      if (isClosed) return;
      emit(
        state.copyWith(phase: VoiceRemotePhase.idle, clearConfirmation: true),
      );
      _reply(
        VoiceReplyKind.approved,
        approval: approval,
        detail: approval.summary,
        chatTitle: _selectedTitle(),
      );
    } on Object catch (error, stack) {
      AppLog.root.warning('voice remote cannot approve', error, stack);
      if (isClosed) return;
      emit(
        state.copyWith(phase: VoiceRemotePhase.idle, clearConfirmation: true),
      );
      _reply(VoiceReplyKind.failed, detail: '$error', approval: approval);
    }
  }

  /// Закрывает карточку подтверждения без действия.
  void cancelConfirmation() {
    if (isClosed) return;
    emit(state.copyWith(clearConfirmation: true));
  }

  void _onStatus(AgentStatus status) {
    if (isClosed) return;
    emit(state.copyWith(status: status));
    if (status == AgentStatus.online) {
      unawaited(refresh(force: true));
      return;
    }
    // Офлайн посреди записи: распознавание всё равно не дойдёт до агента.
    if (state.listening) unawaited(cancelListening());
  }

  void _onOverview(AgentOverview snapshot, {bool force = false}) {
    if (isClosed) return;
    if (!force && snapshot.revision < state.overview.revision) return;
    final ids = {for (final item in snapshot.items) item.chatId};
    var selected = state.selectedChatId;
    if (selected != null && !ids.contains(selected)) selected = null;
    if (selected == null && snapshot.items.length == 1) {
      selected = snapshot.items.single.chatId;
    }
    final confirmation = state.confirmation;
    // Карточку держим, только пока её чат остаётся в снимке. Иначе после
    // завершения хода на экране висела бы кнопка подтверждения уже закрытой
    // карточки. `selected == null` здесь не помогает: именно так выглядит
    // исчезнувший выбранный чат при нескольких оставшихся.
    final keepConfirmation =
        confirmation != null &&
        snapshot.items.any((item) => item.chatId == confirmation.chatId);
    emit(
      state.copyWith(
        overview: snapshot,
        loading: false,
        supported: true,
        clearError: true,
        selectedChatId: selected,
        clearSelectedChat: selected == null,
        clearConfirmation: !keepConfirmation,
      ),
    );
  }

  void _onCapture(VoiceCaptureEvent event) {
    if (isClosed) return;
    switch (event) {
      case VoiceCaptureStarted():
        emit(
          state.copyWith(phase: VoiceRemotePhase.listening, partialText: ''),
        );
      case VoiceCapturePartial(:final text):
        emit(state.copyWith(partialText: text));
      case VoiceCaptureFinished(:final text):
        if (state.phase != VoiceRemotePhase.recognizing) {
          emit(state.copyWith(phase: VoiceRemotePhase.recognizing));
        }
        unawaited(_handleTranscript(text));
      case VoiceCaptureFailed(:final problem, :final detail):
        _failCapture(problem, detail);
    }
  }

  void _failCapture(VoiceCaptureProblem problem, String? detail) {
    if (isClosed) return;
    emit(state.copyWith(phase: VoiceRemotePhase.idle, partialText: ''));
    _reply(
      problem == VoiceCaptureProblem.empty
          ? VoiceReplyKind.unclear
          : VoiceReplyKind.failed,
      captureProblem: problem,
      detail: detail,
    );
  }

  Future<void> _handleTranscript(String transcript) async {
    final text = transcript.trim();
    if (text.isEmpty) {
      _finishWith(
        const VoiceCommandResult.problem(VoiceCommandProblem.empty),
        transcript: text,
      );
      return;
    }
    final result = parseVoiceCommand(text);
    final command = result.command;
    AppLog.root.fine(
      'voice command ${command?.kind.name ?? result.problem?.name}',
    );
    if (command == null) {
      _finishWith(result, transcript: text);
      return;
    }
    switch (command.kind) {
      case VoiceCommandKind.help:
        _reply(VoiceReplyKind.help, transcript: text);
      case VoiceCommandKind.status:
        // Фоновая команда продолжает работать, когда ход уже завершился.
        // Считаем по фазе строки, а не только по `running`: иначе статус
        // сказал бы «агент свободен» при живом инструменте.
        final running = state.overview.items
            .where((item) => item.phase == AgentOverviewPhase.running)
            .length;
        _reply(
          state.status == AgentStatus.online
              ? VoiceReplyKind.status
              : VoiceReplyKind.offline,
          transcript: text,
          topChat:
              state.selectedChat ??
              (state.overview.items.isEmpty
                  ? null
                  : state.overview.items.first),
          running: running,
          waiting: state.overview.waitingCount,
          queued: state.overview.queuedCount,
        );
      case VoiceCommandKind.stop ||
          VoiceCommandKind.pause ||
          VoiceCommandKind.resume ||
          VoiceCommandKind.approve ||
          VoiceCommandKind.decline ||
          VoiceCommandKind.dictate:
        await _runCommand(command, transcript: text);
    }
  }

  /// Завершает разбор без выполнения действия.
  void _finishWith(VoiceCommandResult result, {required String transcript}) {
    final kind = switch (result.problem) {
      VoiceCommandProblem.missingWakeWord => VoiceReplyKind.missingWakeWord,
      VoiceCommandProblem.empty ||
      VoiceCommandProblem.unknown => VoiceReplyKind.unclear,
      null => VoiceReplyKind.unclear,
    };
    _reply(kind, transcript: transcript);
  }

  Future<void> _runCommand(
    VoiceCommand command, {
    required String transcript,
  }) async {
    if (state.status != AgentStatus.online) {
      _reply(VoiceReplyKind.offline, transcript: transcript);
      return;
    }
    final item = state.selectedChat;
    if (item == null) {
      final multiple = state.overview.items.length > 1;
      _reply(
        multiple ? VoiceReplyKind.chooseChat : VoiceReplyKind.noChat,
        transcript: transcript,
      );
      return;
    }
    emit(state.copyWith(phase: VoiceRemotePhase.executing));
    try {
      switch (command.kind) {
        case VoiceCommandKind.stop:
          await actions.stop(item.chatId);
          _complete(VoiceReplyKind.stopped, transcript: transcript, item: item);
        case VoiceCommandKind.pause:
          await actions.pause(item.chatId);
          _complete(VoiceReplyKind.paused, transcript: transcript, item: item);
        case VoiceCommandKind.resume:
          await actions.resume(item.chatId);
          _complete(VoiceReplyKind.resumed, transcript: transcript, item: item);
        case VoiceCommandKind.dictate:
          final dictated = command.text?.trim() ?? '';
          if (dictated.isEmpty) {
            _complete(
              VoiceReplyKind.dictateEmpty,
              transcript: transcript,
              item: item,
            );
            return;
          }
          await actions.appendDraft(item.chatId, dictated);
          _complete(
            VoiceReplyKind.dictated,
            transcript: transcript,
            item: item,
            detail: dictated,
          );
        case VoiceCommandKind.approve:
          await _prepareApproval(item, transcript: transcript, decline: false);
        case VoiceCommandKind.decline:
          await _prepareApproval(item, transcript: transcript, decline: true);
        case VoiceCommandKind.help || VoiceCommandKind.status:
          // Эти команды не доходят сюда: _handleTranscript отвечает сразу.
          _complete(VoiceReplyKind.help, transcript: transcript, item: item);
      }
    } on Object catch (error, stack) {
      AppLog.root.warning('voice command failed', error, stack);
      if (isClosed) return;
      emit(state.copyWith(phase: VoiceRemotePhase.idle));
      _reply(
        VoiceReplyKind.failed,
        transcript: transcript,
        chatTitle: item.title,
        detail: '$error',
      );
    }
  }

  Future<void> _prepareApproval(
    AgentOverviewItem item, {
    required String transcript,
    required bool decline,
  }) async {
    final approvals = await actions.pendingApprovals(item.chatId);
    if (approvals.isEmpty) {
      _complete(
        VoiceReplyKind.noPendingApproval,
        transcript: transcript,
        item: item,
      );
      return;
    }
    // Отказ не требует экрана: остановить предложенное действие можно всегда.
    if (decline) {
      if (approvals.length > 1) {
        _complete(
          VoiceReplyKind.ambiguousApproval,
          transcript: transcript,
          item: item,
        );
        return;
      }
      final approval = approvals.single;
      await actions.decline(approval.id);
      _complete(
        VoiceReplyKind.declined,
        transcript: transcript,
        item: item,
        approval: approval,
        detail: approval.summary,
      );
      return;
    }
    if (approvals.length > 1) {
      _complete(
        VoiceReplyKind.ambiguousApproval,
        transcript: transcript,
        item: item,
      );
      return;
    }
    final approval = approvals.single;
    // Голос только поднимает карточку. Само подтверждение — нажатие на
    // экране: распознавание не должно становиться скрытым approve.
    emit(state.copyWith(phase: VoiceRemotePhase.idle, confirmation: approval));
    _reply(
      approval.requiresTrustedDevice || approval.requiresApprovalPolicy
          ? VoiceReplyKind.approvalForbidden
          : VoiceReplyKind.approvalPending,
      transcript: transcript,
      approval: approval,
      chatTitle: item.title,
    );
  }

  void _complete(
    VoiceReplyKind kind, {
    required String transcript,
    required AgentOverviewItem item,
    String? detail,
    ApprovalRequest? approval,
  }) {
    if (isClosed) return;
    emit(state.copyWith(phase: VoiceRemotePhase.idle, partialText: ''));
    _reply(
      kind,
      transcript: transcript,
      chatTitle: item.title,
      detail: detail,
      approval: approval,
      running: state.overview.runningCount,
      waiting: state.overview.waitingCount,
      queued: state.overview.queuedCount,
    );
  }

  String? _selectedTitle() => state.selectedChat?.title;

  void _reply(
    VoiceReplyKind kind, {
    String? transcript,
    String? chatTitle,
    String? detail,
    ApprovalRequest? approval,
    AgentOverviewItem? topChat,
    int running = 0,
    int waiting = 0,
    int queued = 0,
    VoiceCaptureProblem? captureProblem,
  }) {
    if (isClosed) return;
    final id = (state.replies.isEmpty ? 0 : state.replies.last.id) + 1;
    final reply = VoiceRemoteReply(
      id: id,
      kind: kind,
      createdAt: DateTime.now(),
      transcript: transcript,
      chatTitle: chatTitle,
      detail: detail,
      approval: approval,
      topChat: topChat,
      running: running,
      waiting: waiting,
      queued: queued,
      captureProblem: captureProblem,
    );
    final replies = [...state.replies, reply];
    if (replies.length > maxReplies) {
      replies.removeRange(0, replies.length - maxReplies);
    }
    emit(
      state.copyWith(
        replies: replies,
        phase: VoiceRemotePhase.idle,
        partialText: '',
      ),
    );
  }

  @override
  Future<void> close() async {
    await _captureSub.cancel();
    await _overviewSub.cancel();
    await _statusSub.cancel();
    await _reconnectSub?.cancel();
    await _resumeSub?.cancel();
    await capture.dispose();
    return super.close();
  }
}
