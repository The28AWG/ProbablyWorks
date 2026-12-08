import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/outbox/pending_action.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_stream.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_column.dart';
import 'package:probably_works/features/models/presentation/model_runtime_labels.dart';
import 'package:probably_works/features/models/presentation/widgets/model_runtime_builder.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/turn/turn_file_kind.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

/// Док над композером: всё, что требует решения пользователя, и ошибки.
///
/// Подтверждения и вопросы живут здесь, а не в ленте: при прокрутке вверх агент не может
/// ждать ответа незаметно. Док пуст, когда решений не нужно, и не занимает место. Карточки
/// появляются, уходят и сдвигают соседей плавно: см. [_DockList].
///
/// Наблюдатель переданного чата может свернуть карточки в маленькие бейджи
/// внимания: решения принимает другой экран, а чату нужна вся высота. Новые
/// карточки в свёрнутом виде только увеличивают счётчик. Владельцу сворачивать
/// нечего — он и так должен видеть ожидающие решения.
class ChatAttentionDock extends StatefulWidget {
  const ChatAttentionDock({
    required this.state,
    this.stream,
    this.runtime,
    super.key,
  });

  final ChatState state;

  /// Текст ответа, рассуждение и живой вывод. Нужен только для баннера
  /// загрузки модели: пока текст не пошёл, док может показать прогресс.
  final ValueListenable<ChatStreamState>? stream;

  /// Источник runtime моделей. Null — док не следит за загрузкой (например,
  /// в изолированном тесте).
  final ModelRuntimeSource? runtime;

  @override
  State<ChatAttentionDock> createState() => _ChatAttentionDockState();
}

class _ChatAttentionDockState extends State<ChatAttentionDock> {
  /// Свёрнут ли док. Значение действует только у наблюдателя: у владельца
  /// карточки всегда развёрнуты.
  var _collapsed = true;

  @override
  void didUpdateWidget(covariant ChatAttentionDock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.state.readOnly == oldWidget.state.readOnly) return;
    // Передача или слежение только что включились: чат отдаём странице,
    // карточки — в бейджи. Управление вернулось: док снова развёрнут.
    _collapsed = widget.state.readOnly;
  }

  @override
  Widget build(BuildContext context) {
    final readOnly = widget.state.readOnly;
    final collapsed = readOnly && _collapsed;
    final source = widget.runtime;
    if (source == null) {
      return _DockStreamBody(
        state: widget.state,
        stream: widget.stream,
        collapsed: collapsed,
        onToggle: readOnly ? _toggle : null,
      );
    }
    return ModelRuntimeBuilder(
      source: source,
      builder: (context, runtime) => _DockStreamBody(
        state: widget.state,
        stream: widget.stream,
        runtime: runtime,
        collapsed: collapsed,
        onToggle: readOnly ? _toggle : null,
      ),
    );
  }

  void _toggle() => setState(() => _collapsed = !_collapsed);
}

/// Док, который перестраивается ещё и на текст ответа: пока текст пуст,
/// можно показать прогресс загрузки модели.
class _DockStreamBody extends StatelessWidget {
  const _DockStreamBody({
    required this.state,
    required this.stream,
    required this.collapsed,
    this.runtime,
    this.onToggle,
  });

  final ChatState state;
  final ValueListenable<ChatStreamState>? stream;
  final ModelRuntimeState? runtime;
  final bool collapsed;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final stream = this.stream;
    if (stream == null) {
      return _DockBody(
        state: state,
        runtime: runtime,
        collapsed: collapsed,
        streamTextEmpty: true,
        onToggle: onToggle,
      );
    }
    return ValueListenableBuilder<ChatStreamState>(
      valueListenable: stream,
      builder: (context, value, _) => _DockBody(
        state: state,
        runtime: runtime,
        collapsed: collapsed,
        streamTextEmpty: value.text.isEmpty,
        onToggle: onToggle,
      ),
    );
  }
}

/// Содержимое дока. Вынесено в отдельный виджет, чтобы runtime можно было
/// подписать точечно и не перестраивать ленту чата.
class _DockBody extends StatelessWidget {
  const _DockBody({
    required this.state,
    required this.streamTextEmpty,
    this.runtime,
    this.collapsed = false,
    this.onToggle,
  });

  final ChatState state;

  /// Текст ответа ещё пуст: можно показать прогресс загрузки модели.
  final bool streamTextEmpty;
  final ModelRuntimeState? runtime;

  /// Карточки свёрнуты в бейджи: список карточек не строится.
  final bool collapsed;

  /// Переключение свёрнутого вида. Null — сворачивать нечего (владелец).
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = state.isAutoModel
        ? null
        : runtime?.modelOf(state.effectiveModelId);
    // Чат передан другому экрану или открыт как слежение: карточки видны, но
    // их решения меняют общий чат, поэтому действия заблокированы. Сервер
    // отклоняет их кодами `chat_handed_off` и `follow_mode_read_only`, но
    // показывать нажимаемую кнопку, которая не сработает, нечестно по
    // отношению к пользователю. Исключение — отказ: остановка разрешена любому
    // экрану, который показывает карточку.
    final readOnly = state.readOnly;
    // Массовое подтверждение не должно включать карточки, которые сервер
    // всё равно отклонит: без доверия или без возможности показать действия.
    final approvable = [
      for (final approval in state.approvals)
        if (!readOnly &&
            state.capabilities.approvalActions &&
            !(approval.requiresApprovalPolicy ||
                approval.requiresTrustedDevice))
          approval,
    ];
    final showLoad =
        state.isRunning &&
        streamTextEmpty &&
        model?.phase == ModelRuntimePhase.loading &&
        (model?.startedAt == null ||
            DateTime.now().toUtc().difference(model!.startedAt!) >
                const Duration(seconds: 1));
    // Предупреждения и ошибки остаются на месте даже в свёрнутом виде: это не
    // решения, а состояние, о котором наблюдатель должен знать сразу.
    final banners = <_DockItem>[
      if (showLoad && model != null)
        _DockItem(
          'model-loading',
          AppBanner(
            title: l10n.modelRuntimeBannerTitle,
            message: modelRuntimeBannerMessage(
              l10n,
              state.catalog.nameOf(state.effectiveModelId ?? ''),
              model,
            ),
            icon: Icons.memory,
            tone: AppTone.progress,
          ),
        ),
      if (state.failure != null && !state.failureIsModelMissing)
        _DockItem(
          'failure',
          AppBanner(
            message: l10n.commonError(
              TextClip.headTail(state.failure!, maxChars: 400),
            ),
            icon: Icons.error_outline,
            tone: AppTone.danger,
          ),
        ),
      if (state.failureNewChatOffline)
        _DockItem(
          'failure-new-chat-offline',
          AppBanner(
            message: l10n.chatOutboxNewChatOffline,
            icon: Icons.cloud_off_outlined,
            tone: AppTone.warning,
          ),
        ),
      if (state.draftConflict case final conflict?)
        _DockItem(
          'chat-conflict',
          AppBanner(
            title: switch (conflict.kind) {
              DraftConflictKind.messageEdits => l10n.chatEditConflictTitle,
              DraftConflictKind.draft when conflict.textMerged =>
                l10n.chatDraftPartsConflictTitle,
              DraftConflictKind.draft => l10n.chatConflictTitle,
            },
            message: switch (conflict.kind) {
              DraftConflictKind.messageEdits => l10n.chatEditConflictBody,
              DraftConflictKind.draft when conflict.textMerged =>
                l10n.chatDraftPartsConflictBody,
              DraftConflictKind.draft => l10n.chatConflictBody,
            },
            icon: Icons.sync_problem,
            tone: AppTone.warning,
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: readOnly
                      ? null
                      : () => context.read<ChatBloc>().add(
                          const ChatDraftConflictAcceptRemote(),
                        ),
                  child: Text(l10n.chatConflictAccept),
                ),
                const SizedBox(width: AppSpacing.xs),
                FilledButton(
                  onPressed: readOnly
                      ? null
                      : () => context.read<ChatBloc>().add(
                          const ChatDraftConflictKeepLocal(),
                        ),
                  child: Text(l10n.chatConflictKeep),
                ),
              ],
            ),
          ),
        ),
      if (state.modelProviderUnavailable)
        _DockItem(
          'provider-unavailable',
          AppBanner(
            message: l10n.chatModelProviderUnavailableBanner(
              state.catalog.providerOf(state.effectiveModelId ?? ''),
            ),
            icon: Icons.cloud_off_outlined,
            tone: AppTone.warning,
          ),
        ),
      if (state.modelProviderDisabled)
        _DockItem(
          'provider-disabled',
          AppBanner(
            message: l10n.chatModelProviderDisabledBanner(
              state.catalog.providerOf(state.effectiveModelId ?? ''),
            ),
            icon: Icons.pause_circle_outline,
            tone: AppTone.info,
          ),
        ),
      if (state.modelUnavailable || state.failureIsModelMissing)
        _DockItem(
          'model-unavailable',
          AppBanner(
            // У «Auto» нет одной модели, которую можно назвать: сообщение не
            // должно указывать на модель по умолчанию, которая не падала.
            message: state.isAutoModel
                ? l10n.chatAutoModelUnavailableBanner
                : l10n.chatModelUnavailableBanner(
                    state.catalog.nameOf(state.effectiveModelId ?? ''),
                  ),
            icon: Icons.warning_amber_outlined,
            tone: AppTone.warning,
          ),
        ),
      if (state.trustNeeded)
        _DockItem(
          'trust',
          AppBanner(
            title: l10n.trustTitle,
            message: l10n.trustBody,
            icon: Icons.shield_outlined,
            tone: AppTone.warning,
            action: FilledButton(
              onPressed: () =>
                  context.read<ChatBloc>().add(const ChatWorkspaceTrusted()),
              child: Text(l10n.trustAction),
            ),
          ),
        ),
      if (state.recovery case final recovery?)
        _DockItem(
          'turn-recovery',
          AppBanner(
            title: l10n.chatRecoveryTitle,
            message: [
              l10n.chatRecoveryBody,
              if (recovery.queueLength > 0)
                l10n.chatRecoveryPendingQueue(recovery.queueLength),
              if (recovery.pendingApprovals > 0)
                l10n.chatRecoveryPendingApprovals(recovery.pendingApprovals),
              if (recovery.pendingQuestions > 0)
                l10n.chatRecoveryPendingQuestions(recovery.pendingQuestions),
            ].join('\n'),
            icon: Icons.restore,
            tone: AppTone.warning,
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: readOnly
                      ? null
                      : () => context.read<ChatBloc>().add(
                          const ChatRecoveryDismissed(),
                        ),
                  child: Text(l10n.chatRecoveryDismiss),
                ),
                const SizedBox(width: AppSpacing.xs),
                FilledButton(
                  onPressed: readOnly
                      ? null
                      : () =>
                            context.read<ChatBloc>().add(const ChatContinued()),
                  child: Text(l10n.chatRecoveryContinue),
                ),
              ],
            ),
          ),
        ),
      if (state.pauseRequested)
        _DockItem(
          'pause-requested',
          AppBanner(
            message: l10n.chatPauseRequested,
            icon: Icons.pause_circle_outline,
            tone: AppTone.info,
          ),
        ),
      if (state.paused)
        _DockItem(
          'paused',
          AppBanner(
            message: l10n.chatPaused,
            icon: Icons.pause_circle_outline,
            tone: AppTone.info,
            action: FilledButton(
              onPressed: readOnly
                  ? null
                  : () => context.read<ChatBloc>().add(const ChatContinued()),
              child: Text(l10n.chatPauseResume),
            ),
          ),
        ),
      if (state.stepLimitReached)
        _DockItem(
          'step-limit',
          AppBanner(
            message: l10n.stepLimitReached,
            icon: Icons.pause_circle_outline,
            tone: AppTone.warning,
            action: FilledButton(
              onPressed: readOnly
                  ? null
                  : () => context.read<ChatBloc>().add(const ChatContinued()),
              child: Text(l10n.stepLimitContinue),
            ),
          ),
        ),
      if (state.budgetReached)
        _DockItem(
          'turn-budget',
          AppBanner(
            message: l10n.turnBudgetReached,
            icon: Icons.hourglass_bottom,
            tone: AppTone.warning,
            action: FilledButton(
              onPressed: readOnly
                  ? null
                  : () => context.read<ChatBloc>().add(const ChatContinued()),
              child: Text(l10n.stepLimitContinue),
            ),
          ),
        ),
      if (state.stalledReached)
        _DockItem(
          'progress-stalled',
          AppBanner(
            message: l10n.progressStalled,
            icon: Icons.repeat,
            tone: AppTone.warning,
            action: FilledButton(
              onPressed: readOnly
                  ? null
                  : () => context.read<ChatBloc>().add(const ChatContinued()),
              child: Text(l10n.stepLimitContinue),
            ),
          ),
        ),
    ];
    // Решения и очередь: в свёрнутом виде их заменяет полоса бейджей.
    final cards = <_DockItem>[
      // Подписи о действиях других устройств: карточка уже закрыта, и без
      // объяснения её исчезновение выглядело бы как гонка.
      for (final notice in state.actionNotices)
        _DockItem(
          'action:${notice.id}',
          AppBanner(
            message: _actionNoticeText(context, notice),
            icon: _actionNoticeIcon(notice.kind),
            tone: AppTone.info,
            action: IconButton(
              tooltip: l10n.commonClose,
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.close, size: 18),
              onPressed: () => context.read<ChatBloc>().add(
                ChatActionNoticeDismissed(notice.id),
              ),
            ),
          ),
        ),
      // Массовое подтверждение скрыто там, где устройство не показывает
      // действия или не может подтвердить опасную карточку: иначе кнопка
      // вела бы к отказу сервера.
      if (approvable.length > 1)
        _DockItem(
          'approvals-bulk',
          AppBanner(
            message: l10n.approvalBulkCount(approvable.length),
            icon: Icons.lock_clock_outlined,
            tone: AppTone.waiting,
            action: FilledButton(
              onPressed: readOnly
                  ? null
                  : () => _approveAll(context, approvable),
              child: Text(l10n.approvalAllowAllOnce),
            ),
          ),
        ),
      for (final approval in state.approvals)
        _DockItem(
          'approval:${approval.id}',
          _ApprovalCard(
            request: approval,
            capabilities: state.capabilities,
            readOnly: readOnly,
            conflict: state.interactionDraftConflicts[approval.id],
          ),
        ),
      for (final question in state.questions)
        _DockItem(
          'question:${question.id}',
          _QuestionCard(
            question: question,
            readOnly: readOnly,
            conflict: state.interactionDraftConflicts[question.id],
          ),
        ),
      for (final request in state.editFileChanges)
        _DockItem(
          'edit-files:${request.id}',
          _EditFileChangesCard(request: request, readOnly: readOnly),
        ),
      if (state.pendingActions.isNotEmpty)
        _DockItem('outbox', _PendingActionsCard(actions: state.pendingActions)),
      if (state.queue.isNotEmpty)
        _DockItem(
          'queue',
          _QueueCard(
            items: state.queue,
            readOnly: readOnly,
            currentDeviceKey: _currentDeviceKey(state),
          ),
        ),
    ];
    final items = [...banners, if (!collapsed) ...cards];
    final toggle = onToggle;
    // Полоса бейджей живёт только у наблюдателя: у владельца сворачивать
    // нечего, и карточки должны быть развёрнуты.
    final strip = collapsed && cards.isNotEmpty && toggle != null
        ? _CollapsedDock(
            approvals: state.approvals.length,
            questions: state.questions.length,
            fileChanges: state.editFileChanges.length,
            queue: state.queue.length,
            outbox: state.pendingActions.length,
            onExpand: toggle,
          )
        : null;
    // Док не размонтируем при пустом списке: `_DockList` сам анимирует уход
    // последней карточки, а пустой занимает нулевую высоту.
    return ChatColumn.fixed(
      context,
      Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Сворачивать есть что только при карточках: без них кнопка не
          // нужна, а предупреждения остаются на месте.
          if (toggle != null && !collapsed && cards.isNotEmpty)
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                onPressed: toggle,
                icon: const Icon(Icons.keyboard_arrow_down, size: 18),
                label: Text(l10n.chatDockCollapse),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 320),
            child: SingleChildScrollView(child: _DockList(items: items)),
          ),
          ?strip,
        ],
      ),
    );
  }

  /// Массовое подтверждение безопасно: каждое действие всё равно разрешается
  /// ровно один раз, без шаблона и без общего разрешения на инструмент.
  void _approveAll(BuildContext context, List<ApprovalRequest> approvals) {
    final bloc = context.read<ChatBloc>();
    for (final approval in approvals) {
      bloc.add(
        ChatApprovalAnswered(approval.id, const ApprovalDecision.allowOnce()),
      );
    }
  }

  /// Ключ текущего устройства для сравнения с origin действий.
  ///
  /// Пустая строка — снимок присутствия ещё не пришёл или это старый сервер:
  /// тогда очередь показывает подпись источника, не пытаясь угадать, своё ли
  /// это действие.
  String _currentDeviceKey(ChatState state) {
    final current = state.currentSession;
    if (current == null) return '';
    return current.clientId.isNotEmpty ? current.clientId : current.deviceId;
  }

  /// Подпись устройства в подсказке о чужом действии.
  String _actionNoticeText(BuildContext context, ChatActionNotice notice) {
    final l10n = AppLocalizations.of(context);
    final origin = notice.origin;
    final device = origin.deviceName.isNotEmpty
        ? origin.deviceName
        : l10n.chatActionAnotherDevice;
    final at = origin.at?.toLocal();
    final time = at == null
        ? '—'
        : MaterialLocalizations.of(context).formatTimeOfDay(
            TimeOfDay.fromDateTime(at),
            alwaysUse24HourFormat: true,
          );
    return switch (notice.kind) {
      ChatActionNoticeKind.approvalAllowed => l10n.chatActionApprovedOn(
        device,
        time,
      ),
      ChatActionNoticeKind.approvalDenied => l10n.chatActionDeniedOn(
        device,
        time,
      ),
      ChatActionNoticeKind.approvalDecided => l10n.chatActionDecidedOn(
        device,
        time,
      ),
      ChatActionNoticeKind.questionAnswered => l10n.chatActionAnsweredOn(
        device,
        time,
      ),
      ChatActionNoticeKind.filesChosen => l10n.chatActionFilesChosenOn(
        device,
        time,
      ),
      ChatActionNoticeKind.turnStopped => l10n.chatActionStoppedOn(
        device,
        time,
      ),
    };
  }

  IconData _actionNoticeIcon(ChatActionNoticeKind kind) => switch (kind) {
    ChatActionNoticeKind.approvalAllowed ||
    ChatActionNoticeKind.approvalDecided => Icons.check_circle_outline,
    ChatActionNoticeKind.approvalDenied => Icons.block,
    ChatActionNoticeKind.questionAnswered => Icons.question_answer_outlined,
    ChatActionNoticeKind.filesChosen => Icons.restore_page_outlined,
    ChatActionNoticeKind.turnStopped => Icons.stop_circle_outlined,
  };
}

/// Свёрнутый вид дока: маленькие бейджи внимания вместо карточек.
///
/// Наблюдателю решения недоступны, а место нужно чату. Бейджи держат счётчик
/// каждого вида ожидания, чтобы о новом запросе было видно сразу.
class _CollapsedDock extends StatelessWidget {
  const _CollapsedDock({
    required this.approvals,
    required this.questions,
    required this.fileChanges,
    required this.queue,
    required this.outbox,
    required this.onExpand,
  });

  final int approvals;
  final int questions;
  final int fileChanges;
  final int queue;

  /// Действия устройства, которые ещё не дошли до агента. Они важны и в
  /// свёрнутом виде: сообщение может уйти только когда связь вернётся.
  final int outbox;

  /// Показать карточки снова.
  final VoidCallback onExpand;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final badges = <Widget>[
      if (approvals > 0)
        _AttentionBadge(
          icon: Icons.lock_clock_outlined,
          count: approvals,
          tone: AppTone.waiting,
          tooltip: l10n.chatDockApprovals,
          onPressed: onExpand,
        ),
      if (questions > 0)
        _AttentionBadge(
          icon: Icons.help_outline,
          count: questions,
          tone: AppTone.waiting,
          tooltip: l10n.chatDockQuestions,
          onPressed: onExpand,
        ),
      if (fileChanges > 0)
        _AttentionBadge(
          icon: Icons.edit_note_outlined,
          count: fileChanges,
          tone: AppTone.waiting,
          tooltip: l10n.chatDockFiles,
          onPressed: onExpand,
        ),
      if (queue > 0)
        _AttentionBadge(
          icon: Icons.queue_outlined,
          count: queue,
          tone: AppTone.info,
          tooltip: l10n.chatDockQueue,
          onPressed: onExpand,
        ),
      if (outbox > 0)
        _AttentionBadge(
          icon: Icons.outbox_outlined,
          count: outbox,
          tone: AppTone.info,
          tooltip: l10n.chatOutboxDock,
          onPressed: onExpand,
        ),
    ];
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: AppSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              // Бейджи крупнее подписей метаданных: между ними нужен воздух.
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.sm,
              children: badges,
            ),
          ),
          IconButton(
            tooltip: l10n.chatDockExpand,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.keyboard_arrow_up, size: 18),
            onPressed: onExpand,
          ),
        ],
      ),
    );
  }
}

/// Бейдж ожидания: значок внимания и число карточек этого вида.
class _AttentionBadge extends StatelessWidget {
  const _AttentionBadge({
    required this.icon,
    required this.count,
    required this.tone,
    required this.tooltip,
    required this.onPressed,
  });

  /// Размер значка. От него считается воздух вокруг.
  static const _iconSize = 16.0;

  /// Высота пилюли: значок 16 и по 8 отступа сверху и снизу.
  static const _minHeight = _iconSize + AppSpacing.sm * 2;

  final IconData icon;
  final int count;
  final AppTone tone;
  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = toneColors(context, tone);
    final theme = Theme.of(context);
    return Tooltip(
      message: tooltip,
      child: TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          foregroundColor: colors.foreground,
          backgroundColor: colors.background,
          // Без compact: плотность вычитает отступы из кнопки, и значок
          // упирался бы в края пилюли. Размер задают padding и minimumSize.
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          // Высота фиксирована, чтобы значок всегда стоял с воздухом вокруг
          // даже если тема или плотность поменяют отступы кнопки.
          minimumSize: const Size(0, _minHeight),
          // Бейджу нужен воздух вокруг значка, а не вокруг подписи: отступы
          // сверху и снизу делают пилюлю читаемой как отдельный элемент.
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.sm,
          ),
          shape: RoundedRectangleBorder(borderRadius: AppRadius.smAll),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: _iconSize, color: colors.foreground),
            const SizedBox(width: AppSpacing.xs),
            Text(
              '$count',
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.foreground,
                height: 1.2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Элемент дока с идентификатором: по нему список понимает, что карточка новая, а что ушла.
class _DockItem {
  const _DockItem(this.id, this.child);

  final String id;
  final Widget child;
}

/// Список карточек дока. Новая карточка выезжает по высоте и проявляется, ушедшая сворачивается
/// и гаснет, соседи плавно смещаются. Элементы идентифицируются по id, поэтому состояние
/// карточек (например, поле ответа на вопрос) сохраняется при перестройке.
class _DockList extends StatefulWidget {
  const _DockList({required this.items});

  final List<_DockItem> items;

  @override
  State<_DockList> createState() => _DockListState();
}

class _DockListState extends State<_DockList> with TickerProviderStateMixin {
  final _entries = <_DockEntry>[];

  @override
  void initState() {
    super.initState();
    for (final item in widget.items) {
      final entry = _DockEntry(item.id, item.child, this)..controller.value = 1;
      _entries.add(entry);
      _track(entry);
    }
  }

  @override
  void didUpdateWidget(covariant _DockList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final incoming = {for (final item in widget.items) item.id: item};
    for (final entry in _entries) {
      final item = incoming[entry.id];
      if (item == null) {
        if (!entry.leaving) {
          entry.leaving = true;
          entry.controller.reverse();
        }
        continue;
      }
      // Свежий child нужен всегда: в нём актуальные данные карточки.
      entry.child = item.child;
      if (entry.leaving) {
        entry.leaving = false;
        entry.controller.forward();
      }
    }
    for (var i = 0; i < widget.items.length; i++) {
      final item = widget.items[i];
      if (_entries.any((e) => e.id == item.id)) continue;
      final entry = _DockEntry(item.id, item.child, this)..controller.forward();
      _entries.insert(i < _entries.length ? i : _entries.length, entry);
      _track(entry);
    }
  }

  /// Убирает карточку, когда она полностью свернулась. Контроллер освобождаем после кадра,
  /// чтобы не освободить его во время собственного уведомления.
  void _track(_DockEntry entry) {
    entry.controller.addStatusListener((status) {
      if (status != AnimationStatus.dismissed || !entry.leaving) return;
      if (!mounted) return;
      setState(() => _entries.remove(entry));
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => entry.controller.dispose(),
      );
    });
  }

  @override
  void dispose() {
    for (final entry in _entries) {
      entry.controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      for (final entry in _entries)
        KeyedSubtree(
          key: ValueKey(entry.id),
          child: SizeTransition(
            sizeFactor: entry.animation,
            alignment: Alignment.topCenter,
            child: FadeTransition(
              opacity: entry.animation,
              child: Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: entry.child,
              ),
            ),
          ),
        ),
    ],
  );
}

/// Состояние одной карточки списка: контроллер появления и ухода и признак ухода.
class _DockEntry {
  _DockEntry(this.id, this.child, TickerProvider vsync)
    : controller = AnimationController(
        vsync: vsync,
        duration: AppDurations.fast,
      ) {
    animation = CurvedAnimation(
      parent: controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  final String id;
  Widget child;
  final AnimationController controller;
  late final Animation<double> animation;
  var leaving = false;
}

class _ApprovalCard extends StatelessWidget {
  const _ApprovalCard({
    required this.request,
    required this.capabilities,
    required this.readOnly,
    this.conflict,
  });

  final ApprovalRequest request;

  /// Возможности текущего устройства: какие поверхности карточка может
  /// показать. Решение всё равно проверяется сервером.
  final DeviceCapabilities capabilities;

  /// Чат передан другому экрану: подтверждение отправляет владелец. Отказ
  /// остаётся доступен — остановить опасное действие можно с любого экрана.
  final bool readOnly;

  /// Причина отказа разошлась с серверной: выбор показывается в диалоге.
  final InteractionDraftConflict? conflict;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bloc = context.read<ChatBloc>();
    final diff = request.diff;
    // Доверие проверяет сервер: поле приходит уже с учётом текущего
    // представления. Манифест отвечает только за то, умеет ли экран
    // показывать действия. Отказ доступен и без доверия: остановить опасное
    // действие можно с любого устройства.
    final canShowActions = capabilities.approvalActions;
    final blockedByPolicy = canShowActions && request.requiresApprovalPolicy;
    // Старый сервер не знает политику и присылает только это поле: подсказка
    // должна вести к сопряжению, а не к настройке, которой там нет.
    final blockedByTrust =
        canShowActions &&
        !request.requiresApprovalPolicy &&
        request.requiresTrustedDevice;
    final canDecide = canShowActions && !blockedByPolicy && !blockedByTrust;
    final destructive = request.risk == ApprovalRisk.destructive;
    return ActionCard(
      title: l10n.approvalTitle,
      icon: Icons.lock_clock_outlined,
      tone: AppTone.waiting,
      actions: [
        if (canShowActions)
          TextButton(
            // Отказ — остановка, а не изменение: он не зависит от владельца
            // чата и работает с любого экрана, как и на сервере.
            onPressed: () => _deny(context, bloc, request),
            child: Text(l10n.approvalDeny),
          ),
        if (canDecide) ...[
          if (request.grantable) ...[
            TextButton(
              onPressed: readOnly
                  ? null
                  : () => bloc.add(
                      ChatApprovalAnswered(
                        request.id,
                        const ApprovalDecision.allowTurn(),
                      ),
                    ),
              child: Text(l10n.approvalAllowTurn),
            ),
            TextButton(
              onPressed: readOnly
                  ? null
                  : () => bloc.add(
                      ChatApprovalAnswered(
                        request.id,
                        const ApprovalDecision.allowChat(),
                      ),
                    ),
              child: Text(l10n.approvalAllowChat),
            ),
          ],
          FilledButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatApprovalAnswered(
                      request.id,
                      const ApprovalDecision.allowOnce(),
                    ),
                  ),
            child: Text(l10n.approvalApprove),
          ),
        ],
      ],
      children: [
        if (destructive)
          Text(
            l10n.approvalRiskDestructive,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: toneColors(context, AppTone.danger).foreground,
            ),
          ),
        Text(request.reason, style: Theme.of(context).textTheme.bodyMedium),
        if (request.answerDraft.authorDeviceName.isNotEmpty &&
            !request.answerDraft.own &&
            !request.answerDraft.isEmpty)
          Text(
            l10n.interactionDraftAuthor(request.answerDraft.authorDeviceName),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: toneColors(context, AppTone.info).foreground),
          ),
        CodeBlock(text: request.summary, maxHeight: 160),
        if (conflict case final conflict?)
          _InteractionDraftConflictBanner(
            conflict: conflict,
            readOnly: readOnly,
          ),
        if (!canDecide)
          Text(
            blockedByPolicy
                ? l10n.approvalPolicyForbidden
                : blockedByTrust
                ? l10n.approvalTrustedDeviceRequired
                : l10n.approvalDeviceUnsupported,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: toneColors(
                context,
                blockedByPolicy || blockedByTrust
                    ? AppTone.warning
                    : AppTone.info,
              ).foreground,
            ),
          ),
        if (capabilities.diffView && diff != null && diff.isNotEmpty)
          DiffView(diff: diff),
      ],
    );
  }

  Future<void> _deny(
    BuildContext context,
    ChatBloc bloc,
    ApprovalRequest request,
  ) async {
    final reason = await showDialog<String>(
      context: context,
      // Диалог открывается в overlay навигатора, то есть выше провайдера
      // страницы. Провайдер передаётся явно, иначе диалог не видел бы блок.
      builder: (_) => BlocProvider<ChatBloc>.value(
        value: bloc,
        child: _DenyReasonDialog(request: request),
      ),
    );
    if (reason == null) return;
    final text = reason.trim();
    bloc.add(
      ChatApprovalAnswered(
        request.id,
        ApprovalDecision.deny(reason: text.isEmpty ? null : text),
      ),
    );
  }
}

/// Диалог причины отказа с синхронизированным черновиком.
///
/// Обычный [ConfirmDialog.prompt] не подходит: он возвращает текст только по
/// подтверждению, а черновик должен уходить на сервер, пока пользователь
/// печатает. Поэтому диалог сам слушает состояние блока и обновляет поле,
/// когда причина изменилась на другом устройстве.
class _DenyReasonDialog extends StatefulWidget {
  const _DenyReasonDialog({required this.request});

  final ApprovalRequest request;

  @override
  State<_DenyReasonDialog> createState() => _DenyReasonDialogState();
}

class _DenyReasonDialogState extends State<_DenyReasonDialog> {
  late final TextEditingController _reason = TextEditingController(
    text: widget.request.answerDraft.text,
  );
  StreamSubscription<ChatState>? _sub;
  InteractionDraftConflict? _conflict;

  /// Чат передан другому экрану: выбор версии черновика здесь не отправить.
  ///
  /// Сам отказ разрешён с любого экрана, поэтому поле остаётся доступным —
  /// запрещены только действия, которые пишут черновик на сервер.
  var _readOnly = false;

  @override
  void initState() {
    super.initState();
    _sub = context.read<ChatBloc>().stream.listen(_onState);
  }

  @override
  void dispose() {
    _sub?.cancel();
    _reason.dispose();
    super.dispose();
  }

  void _onState(ChatState state) {
    if (!mounted) return;
    ApprovalRequest? request;
    for (final item in state.approvals) {
      if (item.id == widget.request.id) {
        request = item;
        break;
      }
    }
    if (request == null) return;
    final conflict = state.interactionDraftConflicts[widget.request.id];
    final draft = request.answerDraft;
    setState(() {
      _conflict = conflict;
      _readOnly = state.readOnly;
    });
    // Пока пользователь сам печатает, его текст не перезаписывается. Если
    // конфликта нет, значит последняя правка пришла с сервера и её нужно
    // показать.
    if (conflict == null && draft.text != _reason.text) {
      _reason.value = TextEditingValue(
        text: draft.text,
        selection: TextSelection.collapsed(offset: draft.text.length),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bloc = context.read<ChatBloc>();
    return AlertDialog(
      title: Text(l10n.approvalDenyReasonTitle),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_conflict case final conflict?)
            _InteractionDraftConflictBanner(
              conflict: conflict,
              readOnly: _readOnly,
            ),
          AppTextField(
            controller: _reason,
            hint: l10n.approvalDenyReasonHint,
            autofocus: true,
            minLines: 2,
            maxLines: 4,
            onChanged: (text) => bloc.add(
              ChatInteractionDraftEdited(
                InteractionDraftKind.approval,
                widget.request.id,
                text,
              ),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _reason.text),
          child: Text(l10n.approvalDeny),
        ),
      ],
    );
  }
}

String _editFileKindLabel(AppLocalizations l10n, TurnFileKind kind) =>
    switch (kind) {
      TurnFileKind.created => l10n.editFileChangesKindCreated,
      TurnFileKind.modified => l10n.editFileChangesKindModified,
      TurnFileKind.deleted => l10n.editFileChangesKindDeleted,
    };

class _EditFileChangesCard extends StatelessWidget {
  const _EditFileChangesCard({required this.request, required this.readOnly});

  final EditFileChangesRequest request;

  /// Чат передан другому экрану: выбор меняет общий чат, поэтому действия
  /// заблокированы до возврата управления.
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bloc = context.read<ChatBloc>();
    final scheme = Theme.of(context).colorScheme;
    // Файлов может не быть: тогда карточка существует только ради напоминаний,
    // которые исчезнут вместе с сообщениями. Восстанавливать нечего, поэтому
    // вместо «вернуть/оставить» остаётся одно действие — продолжить.
    final hasFiles = request.files.isNotEmpty;
    final tasks = request.scheduledTasks;
    final fileLines = [
      for (final file in request.files)
        '${_editFileKindLabel(l10n, file.kind)}  ${file.path}',
    ].join('\n');
    return ActionCard(
      title: hasFiles
          ? l10n.editFileChangesTitle
          : l10n.historyRewindTasksTitle,
      icon: hasFiles ? Icons.edit_note_outlined : Icons.schedule_outlined,
      tone: AppTone.warning,
      actions: [
        TextButton(
          onPressed: readOnly
              ? null
              : () => bloc.add(
                  ChatEditFileChangesAnswered(
                    request.id,
                    EditFileChangesChoice.cancel,
                  ),
                ),
          child: Text(l10n.commonCancel),
        ),
        if (hasFiles) ...[
          TextButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatEditFileChangesAnswered(
                      request.id,
                      EditFileChangesChoice.continueWithoutRollback,
                    ),
                  ),
            child: Text(l10n.editFileChangesKeep),
          ),
          FilledButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatEditFileChangesAnswered(
                      request.id,
                      EditFileChangesChoice.rollbackAndContinue,
                    ),
                  ),
            child: Text(l10n.editFileChangesRestore),
          ),
        ] else
          FilledButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatEditFileChangesAnswered(
                      request.id,
                      EditFileChangesChoice.continueWithoutRollback,
                    ),
                  ),
            child: Text(l10n.historyRewindTasksContinue),
          ),
      ],
      children: [
        Text(
          hasFiles
              ? l10n.editFileChangesBody
              : l10n.historyRewindTasksBody(tasks),
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        if (hasFiles && tasks > 0)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(
              l10n.historyRewindTasksWarning(tasks),
              style: TextStyle(color: scheme.error, fontSize: 12),
            ),
          ),
        if (request.shellMayHaveChangedFiles)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(
              l10n.editFileChangesShellWarning,
              style: TextStyle(color: scheme.error, fontSize: 12),
            ),
          ),
        if (fileLines.isNotEmpty) CodeBlock(text: fileLines, maxHeight: 160),
      ],
    );
  }
}

/// Баннер конфликта черновика ответа.
///
/// Своё и чужое не сливаются: пользователь выбирает один вариант, как и у
/// черновика композера. Текст карточки до выбора не меняется.
class _InteractionDraftConflictBanner extends StatelessWidget {
  const _InteractionDraftConflictBanner({
    required this.conflict,
    required this.readOnly,
  });

  final InteractionDraftConflict conflict;
  final bool readOnly;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bloc = context.read<ChatBloc>();
    return AppBanner(
      title: l10n.interactionDraftConflictTitle,
      message: l10n.interactionDraftConflictBody,
      icon: Icons.sync_problem,
      tone: AppTone.warning,
      action: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatInteractionDraftAcceptRemote(
                      conflict.kind,
                      conflict.cardId,
                    ),
                  ),
            child: Text(l10n.chatConflictAccept),
          ),
          FilledButton(
            onPressed: readOnly
                ? null
                : () => bloc.add(
                    ChatInteractionDraftKeepLocal(
                      conflict.kind,
                      conflict.cardId,
                    ),
                  ),
            child: Text(l10n.chatConflictKeep),
          ),
        ],
      ),
    );
  }
}

class _QuestionCard extends StatefulWidget {
  const _QuestionCard({
    required this.question,
    required this.readOnly,
    this.conflict,
  });

  final UserQuestion question;

  /// Чат передан другому экрану: ответ продолжит ход на владельце, поэтому
  /// поле и кнопка недоступны.
  final bool readOnly;

  /// Локальный и серверный текст разошлись: пользователь выбирает вариант.
  final InteractionDraftConflict? conflict;

  @override
  State<_QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<_QuestionCard> {
  late final _answer = TextEditingController(
    text: widget.question.answerDraft.text,
  );

  @override
  void didUpdateWidget(covariant _QuestionCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    final draft = widget.question.answerDraft;
    final previous = oldWidget.question.answerDraft;
    // Поле переписывается только когда текст пришёл извне: собственная
    // правка уже есть в контроллере, а её сброс увёл бы курсор в конец.
    if (draft.text != _answer.text && draft.text != previous.text) {
      _answer.value = TextEditingValue(
        text: draft.text,
        selection: TextSelection.collapsed(offset: draft.text.length),
      );
    }
  }

  @override
  void dispose() {
    _answer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final readOnly = widget.readOnly;
    final draft = widget.question.answerDraft;
    return ActionCard(
      title: l10n.questionTitle,
      icon: Icons.help_outline,
      tone: AppTone.waiting,
      actions: [
        FilledButton(
          onPressed: readOnly ? null : _submit,
          child: Text(l10n.questionSubmit),
        ),
      ],
      children: [
        Text(
          widget.question.text,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        if (draft.authorDeviceName.isNotEmpty && !draft.own && !draft.isEmpty)
          Text(
            l10n.interactionDraftAuthor(draft.authorDeviceName),
            style: Theme.of(context).textTheme.bodySmall
                ?.copyWith(color: toneColors(context, AppTone.info).foreground),
          ),
        AppTextField(
          controller: _answer,
          hint: l10n.questionAnswerHint,
          autofocus: !readOnly && draft.isEmpty,
          enabled: !readOnly,
          onChanged: readOnly
              ? null
              : (text) => context.read<ChatBloc>().add(
                  ChatInteractionDraftEdited(
                    InteractionDraftKind.question,
                    widget.question.id,
                    text,
                  ),
                ),
          onSubmitted: (_) => _submit(),
        ),
        if (widget.conflict case final conflict?)
          _InteractionDraftConflictBanner(
            conflict: conflict,
            readOnly: readOnly,
          ),
      ],
    );
  }

  void _submit() {
    if (widget.readOnly) return;
    final text = _answer.text.trim();
    if (text.isEmpty) return;
    context.read<ChatBloc>().add(
      ChatQuestionAnswered(widget.question.id, text),
    );
  }
}

/// Действия устройства, которые ждут связи или не были отправлены.
///
/// Карточка не исчезает сама после отмены: пока пользователь не увидел
/// объяснение, «сообщение пропало» неотличимо от сбоя. Убрать запись можно
/// кнопкой, а ожидающее действие — ещё и отменить до отправки.
class _PendingActionsCard extends StatelessWidget {
  const _PendingActionsCard({required this.actions});

  final List<PendingAction> actions;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final bloc = context.read<ChatBloc>();
    final hasProblem = actions.any(
      (action) => action.state != PendingActionState.pending,
    );
    final rows = <_DockItem>[
      for (final action in actions)
        _DockItem(
          action.id,
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.only(top: 2),
                child: Icon(
                  _pendingIcon(action),
                  size: 18,
                  color: hasProblem
                      ? theme.colorScheme.error
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _pendingKindLabel(l10n, action),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    if (action.title.isNotEmpty)
                      Text(
                        action.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    if (action.detail != null && action.detail!.isNotEmpty)
                      Text(
                        action.detail!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    Text(
                      _pendingStateLabel(l10n, action),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: action.state == PendingActionState.pending
                            ? theme.colorScheme.onSurfaceVariant
                            : theme.colorScheme.error,
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                tooltip: action.state == PendingActionState.pending
                    ? l10n.chatOutboxCancel
                    : l10n.chatOutboxDismiss,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: () =>
                    bloc.add(ChatPendingActionCancelled(action.id)),
              ),
            ],
          ),
        ),
    ];
    return ActionCard(
      title: l10n.chatOutboxTitle(actions.length),
      icon: Icons.outbox_outlined,
      tone: hasProblem ? AppTone.warning : AppTone.info,
      children: [_DockList(items: rows)],
    );
  }

  static IconData _pendingIcon(PendingAction action) => switch (action.kind) {
    PendingActionKind.message => Icons.chat_bubble_outline,
    PendingActionKind.queuePromote => Icons.bolt,
    PendingActionKind.queueRemove => Icons.playlist_remove,
    PendingActionKind.approval =>
      action.approvalAction == ApprovalAction.deny
          ? Icons.block
          : Icons.lock_open_outlined,
  };

  static String _pendingKindLabel(
    AppLocalizations l10n,
    PendingAction action,
  ) => switch (action.kind) {
    PendingActionKind.message => l10n.chatOutboxKindMessage,
    PendingActionKind.queuePromote => l10n.chatOutboxKindQueueSendNow,
    PendingActionKind.queueRemove => l10n.chatOutboxKindQueueRemove,
    PendingActionKind.approval =>
      action.approvalAction == ApprovalAction.deny
          ? l10n.chatOutboxKindApprovalDeny
          : l10n.chatOutboxKindApprovalAllow,
  };

  static String _pendingStateLabel(
    AppLocalizations l10n,
    PendingAction action,
  ) => switch (action.state) {
    PendingActionState.pending => l10n.chatOutboxWaiting,
    PendingActionState.cancelled => l10n.chatOutboxCancelled(
      _pendingReason(l10n, action.cancelReason),
    ),
    PendingActionState.failed => l10n.chatOutboxFailed(
      TextClip.headTail(action.failure ?? '', maxChars: 200),
    ),
  };

  static String _pendingReason(
    AppLocalizations l10n,
    PendingCancelReason? reason,
  ) => switch (reason) {
    PendingCancelReason.chatGone => l10n.chatOutboxReasonChatGone,
    PendingCancelReason.cardGone => l10n.chatOutboxReasonCardGone,
    PendingCancelReason.queueItemGone => l10n.chatOutboxReasonQueueItemGone,
    PendingCancelReason.handedOff => l10n.chatOutboxReasonHandedOff,
    PendingCancelReason.accessRevoked => l10n.chatOutboxReasonAccessRevoked,
    PendingCancelReason.requiresNetwork ||
    null => l10n.chatOutboxReasonRequiresNetwork,
  };
}

class _QueueCard extends StatelessWidget {
  const _QueueCard({
    required this.items,
    required this.readOnly,
    required this.currentDeviceKey,
  });

  final List<QueuedPrompt> items;

  /// Чат передан другому экрану: очередь видна, но менять её отсюда нельзя.
  final bool readOnly;

  /// Ключ устройства этого экрана. По нему подпись «добавлено с …» не
  /// показывается для собственных сообщений.
  final String currentDeviceKey;

  /// Подпись источника элемента очереди.
  ///
  /// Показывается только для пользовательского промпта с именем чужого
  /// устройства: событие агента и старый сервер без origin не должны получать
  /// выдуманную подпись.
  String? _originLabel(AppLocalizations l10n, QueuedPrompt item) {
    final origin = item.origin;
    if (origin == null || !origin.isUser || origin.deviceName.isEmpty) {
      return null;
    }
    if (currentDeviceKey.isNotEmpty && origin.deviceKey == currentDeviceKey) {
      return null;
    }
    return l10n.queueAddedFrom(origin.deviceName);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final bloc = context.read<ChatBloc>();
    // Ключ строки — устойчивый id элемента, а не текст и позиция: два
    // одинаковых промпта не перезапускают анимацию друг друга, а действие
    // из другого окна не попадёт в соседний элемент.
    final rows = <_DockItem>[
      for (var i = 0; i < items.length; i++)
        _DockItem(
          items[i].id.isEmpty ? '${items[i].text}#$i' : items[i].id,
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      items[i].text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (!items[i].isEvent)
                      Text(
                        items[i].kind == QueuedPromptKind.steer
                            ? l10n.queueKindSteer
                            : l10n.queueKindQueue,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.primary,
                        ),
                      ),
                    if (_originLabel(l10n, items[i]) case final origin?)
                      Text(
                        origin,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
              IconButton(
                tooltip: l10n.queueSendNow,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.bolt, size: 18),
                onPressed: readOnly
                    ? null
                    : () => bloc.add(ChatQueueSendNow(items[i].id)),
              ),
              IconButton(
                tooltip: l10n.queueEdit,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: readOnly
                    ? null
                    : () => bloc.add(ChatQueueEdited(items[i].id)),
              ),
              IconButton(
                tooltip: l10n.queueRemove,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: readOnly
                    ? null
                    : () => bloc.add(ChatQueueRemoved(items[i].id)),
              ),
            ],
          ),
        ),
    ];
    return ActionCard(
      title: l10n.queueTitle(items.length),
      icon: Icons.queue_outlined,
      tone: AppTone.info,
      children: [_DockList(items: rows)],
    );
  }
}
