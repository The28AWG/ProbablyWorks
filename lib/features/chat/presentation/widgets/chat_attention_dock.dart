import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_column.dart';
import 'package:probably_works/features/models/presentation/model_runtime_labels.dart';
import 'package:probably_works/features/models/presentation/widgets/model_runtime_builder.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/agent/turn/turn_file_kind.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

/// Док над композером: всё, что требует решения пользователя, и ошибки.
///
/// Подтверждения и вопросы живут здесь, а не в ленте: при прокрутке вверх агент не может
/// ждать ответа незаметно. Док пуст, когда решений не нужно, и не занимает место. Карточки
/// появляются, уходят и сдвигают соседей плавно: см. [_DockList].
class ChatAttentionDock extends StatelessWidget {
  const ChatAttentionDock({required this.state, this.runtime, super.key});

  final ChatState state;

  /// Источник runtime моделей. Null — док не следит за загрузкой (например,
  /// в изолированном тесте).
  final ModelRuntimeSource? runtime;

  @override
  Widget build(BuildContext context) {
    final source = runtime;
    if (source == null) return _DockBody(state: state);
    return ModelRuntimeBuilder(
      source: source,
      builder: (context, runtime) => _DockBody(state: state, runtime: runtime),
    );
  }
}

/// Содержимое дока. Вынесено в отдельный виджет, чтобы runtime можно было
/// подписать точечно и не перестраивать ленту чата.
class _DockBody extends StatelessWidget {
  const _DockBody({required this.state, this.runtime});

  final ChatState state;
  final ModelRuntimeState? runtime;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final model = runtime?.modelOf(state.effectiveModelId);
    // Массовое подтверждение не должно включать карточки, которые сервер
    // всё равно отклонит: без доверия или без возможности показать действия.
    final approvable = [
      for (final approval in state.approvals)
        if (state.capabilities.approvalActions &&
            !approval.requiresTrustedDevice)
          approval,
    ];
    final showLoad =
        state.isRunning &&
        state.streamText.isEmpty &&
        model?.phase == ModelRuntimePhase.loading &&
        (model?.startedAt == null ||
            DateTime.now().toUtc().difference(model!.startedAt!) >
                const Duration(seconds: 1));
    final items = <_DockItem>[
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
      if (state.draftConflict != null)
        _DockItem(
          'chat-conflict',
          AppBanner(
            title: l10n.chatConflictTitle,
            message: l10n.chatConflictBody,
            icon: Icons.sync_problem,
            tone: AppTone.warning,
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextButton(
                  onPressed: () => context.read<ChatBloc>().add(
                    const ChatDraftConflictAcceptRemote(),
                  ),
                  child: Text(l10n.chatConflictAccept),
                ),
                const SizedBox(width: AppSpacing.xs),
                FilledButton(
                  onPressed: () => context.read<ChatBloc>().add(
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
            message: l10n.chatModelUnavailableBanner(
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
      if (state.stepLimitReached)
        _DockItem(
          'step-limit',
          AppBanner(
            message: l10n.stepLimitReached,
            icon: Icons.pause_circle_outline,
            tone: AppTone.warning,
            action: FilledButton(
              onPressed: () =>
                  context.read<ChatBloc>().add(const ChatContinued()),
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
              onPressed: () =>
                  context.read<ChatBloc>().add(const ChatContinued()),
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
              onPressed: () =>
                  context.read<ChatBloc>().add(const ChatContinued()),
              child: Text(l10n.stepLimitContinue),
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
              onPressed: () => _approveAll(context, approvable),
              child: Text(l10n.approvalAllowAllOnce),
            ),
          ),
        ),
      for (final approval in state.approvals)
        _DockItem(
          'approval:${approval.id}',
          _ApprovalCard(request: approval, capabilities: state.capabilities),
        ),
      for (final question in state.questions)
        _DockItem('question:${question.id}', _QuestionCard(question: question)),
      for (final request in state.editFileChanges)
        _DockItem(
          'edit-files:${request.id}',
          _EditFileChangesCard(request: request),
        ),
      if (state.queue.isNotEmpty)
        _DockItem('queue', _QueueCard(items: state.queue)),
    ];
    return ChatColumn.fixed(
      context,
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 320),
        child: SingleChildScrollView(child: _DockList(items: items)),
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
  const _ApprovalCard({required this.request, required this.capabilities});

  final ApprovalRequest request;

  /// Возможности текущего устройства: какие поверхности карточка может
  /// показать. Решение всё равно проверяется сервером.
  final DeviceCapabilities capabilities;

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
    final blockedByTrust = canShowActions && request.requiresTrustedDevice;
    final canDecide = canShowActions && !request.requiresTrustedDevice;
    final destructive = request.risk == ApprovalRisk.destructive;
    return ActionCard(
      title: l10n.approvalTitle,
      icon: Icons.lock_clock_outlined,
      tone: AppTone.waiting,
      actions: [
        if (canShowActions)
          TextButton(
            onPressed: () => _deny(context, bloc, request),
            child: Text(l10n.approvalDeny),
          ),
        if (canDecide) ...[
          if (request.grantable) ...[
            TextButton(
              onPressed: () => bloc.add(
                ChatApprovalAnswered(
                  request.id,
                  const ApprovalDecision.allowTurn(),
                ),
              ),
              child: Text(l10n.approvalAllowTurn),
            ),
            TextButton(
              onPressed: () => bloc.add(
                ChatApprovalAnswered(
                  request.id,
                  const ApprovalDecision.allowChat(),
                ),
              ),
              child: Text(l10n.approvalAllowChat),
            ),
          ],
          FilledButton(
            onPressed: () => bloc.add(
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
        CodeBlock(text: request.summary, maxHeight: 160),
        if (!canDecide)
          Text(
            blockedByTrust
                ? l10n.approvalTrustedDeviceRequired
                : l10n.approvalDeviceUnsupported,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: toneColors(
                context,
                blockedByTrust ? AppTone.warning : AppTone.info,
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
    final l10n = AppLocalizations.of(context);
    final reason = await ConfirmDialog.prompt(
      context,
      title: l10n.approvalDenyReasonTitle,
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.approvalDeny,
      hint: l10n.approvalDenyReasonHint,
      minLines: 2,
      maxLines: 4,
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

String _editFileKindLabel(AppLocalizations l10n, TurnFileKind kind) =>
    switch (kind) {
      TurnFileKind.created => l10n.editFileChangesKindCreated,
      TurnFileKind.modified => l10n.editFileChangesKindModified,
      TurnFileKind.deleted => l10n.editFileChangesKindDeleted,
    };

class _EditFileChangesCard extends StatelessWidget {
  const _EditFileChangesCard({required this.request});

  final EditFileChangesRequest request;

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
          onPressed: () => bloc.add(
            ChatEditFileChangesAnswered(
              request.id,
              EditFileChangesChoice.cancel,
            ),
          ),
          child: Text(l10n.commonCancel),
        ),
        if (hasFiles) ...[
          TextButton(
            onPressed: () => bloc.add(
              ChatEditFileChangesAnswered(
                request.id,
                EditFileChangesChoice.continueWithoutRollback,
              ),
            ),
            child: Text(l10n.editFileChangesKeep),
          ),
          FilledButton(
            onPressed: () => bloc.add(
              ChatEditFileChangesAnswered(
                request.id,
                EditFileChangesChoice.rollbackAndContinue,
              ),
            ),
            child: Text(l10n.editFileChangesRestore),
          ),
        ] else
          FilledButton(
            onPressed: () => bloc.add(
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

class _QuestionCard extends StatefulWidget {
  const _QuestionCard({required this.question});

  final UserQuestion question;

  @override
  State<_QuestionCard> createState() => _QuestionCardState();
}

class _QuestionCardState extends State<_QuestionCard> {
  final _answer = TextEditingController();

  @override
  void dispose() {
    _answer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ActionCard(
      title: l10n.questionTitle,
      icon: Icons.help_outline,
      tone: AppTone.waiting,
      actions: [
        FilledButton(onPressed: _submit, child: Text(l10n.questionSubmit)),
      ],
      children: [
        Text(
          widget.question.text,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        AppTextField(
          controller: _answer,
          hint: l10n.questionAnswerHint,
          autofocus: true,
          onSubmitted: (_) => _submit(),
        ),
      ],
    );
  }

  void _submit() {
    final text = _answer.text.trim();
    if (text.isEmpty) return;
    context.read<ChatBloc>().add(
      ChatQuestionAnswered(widget.question.id, text),
    );
  }
}

class _QueueCard extends StatelessWidget {
  const _QueueCard({required this.items});

  final List<QueuedPrompt> items;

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
                child: Text(
                  items[i].text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              IconButton(
                tooltip: l10n.queueSendNow,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.bolt, size: 18),
                onPressed: () => bloc.add(ChatQueueSendNow(items[i].id)),
              ),
              IconButton(
                tooltip: l10n.queueEdit,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.edit_outlined, size: 18),
                onPressed: () => bloc.add(ChatQueueEdited(items[i].id)),
              ),
              IconButton(
                tooltip: l10n.queueRemove,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close, size: 18),
                onPressed: () => bloc.add(ChatQueueRemoved(items[i].id)),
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
