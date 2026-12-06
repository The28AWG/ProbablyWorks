/// Голосовой пульт с телефона.
///
/// Экран намеренно узкий: он не открывает чат, не показывает ленту и не
/// отправляет сообщения. Пульт слушает одну фразу, разбирает закрытый набор
/// команд и отдаёт действие существующему API агента. Подтверждение карточки
/// всегда требует нажатия на экран, а продиктуванный текст попадает только в
/// черновик и синхронизируется с десктопом через `draftChanged`.
library;

import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/agent/presentation/agent_overview_presentation.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/voice/data/remote_voice_actions.dart';
import 'package:probably_works/features/voice/data/voice_speech.dart';
import 'package:probably_works/features/voice/presentation/bloc/voice_remote_cubit.dart';
import 'package:probably_works/features/voice/presentation/voice_capture.dart';
import 'package:probably_works/features/voice/presentation/voice_reply_text.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/agent_overview.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_client/pw_client.dart';

/// Почему пульт не открылся.
enum _VoiceProblem { noProfile, local, unsupported }

/// Голосовой пульт для удалённого профиля.
@RoutePage(deferredLoading: true)
class VoiceRemotePage extends StatefulWidget {
  const VoiceRemotePage({
    @PathParam('profileId') required this.profileId,
    super.key,
  });

  /// Профиль агента из адреса.
  final String profileId;

  @override
  State<VoiceRemotePage> createState() => _VoiceRemotePageState();
}

class _VoiceRemotePageState extends State<VoiceRemotePage> {
  RemoteAgentApi? _api;
  AgentProfile? _profile;
  VoiceRemoteCubit? _cubit;
  VoiceSpeech? _speech;
  ClientSettings? _settings;
  _VoiceProblem? _problem;

  /// Асинхронная подготовка закончена. До этого экран показывает загрузку.
  var _ready = false;

  /// Озвучивать ответы. Значение читается до создания кубита, чтобы первый
  /// ответ не прозвучал при выключенной настройке.
  var _speechEnabled = true;

  /// Последний озвученный ответ. Номер не сбрасывается при перестройке.
  var _spokenReplyId = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    final service = getIt<ProfileService>();
    final profile = service.byId(widget.profileId);
    if (profile == null) {
      _problem = _VoiceProblem.noProfile;
      return;
    }
    _profile = profile;
    if (profile.isLocal || profile.baseUri == null) {
      _problem = _VoiceProblem.local;
      return;
    }
    if (!getIt.isRegistered<MicrophoneRecorder>() ||
        !getIt.isRegistered<MicrophoneMonitor>()) {
      _problem = _VoiceProblem.unsupported;
      return;
    }
    _settings = getIt.isRegistered<ClientSettings>()
        ? getIt<ClientSettings>()
        : null;
    try {
      final stored = await _settings?.read(
        ClientSettingsKeys.voiceRemoteSpeech,
      );
      if (mounted) _speechEnabled = stored != 'false';
    } on Object catch (error, stack) {
      // Ошибка чтения настройки не должна оставлять пульт без микрофона:
      // озвучивание просто останется включённым по умолчанию.
      AppLog.root.warning('cannot read voice remote settings', error, stack);
    }
    if (!mounted) return;
    final api = service.createVoiceApi(profile);
    if (api == null) {
      _problem = _VoiceProblem.local;
      _rebuild();
      return;
    }
    _api = api;
    _speech = createVoiceSpeech();
    final dictation = DictationCubit(
      api,
      getIt<MicrophoneRecorder>(),
      getIt<MicrophoneMonitor>(),
      settings: _settings,
      raw: true,
    )..load();
    _cubit = VoiceRemoteCubit(
      status: api.status,
      statusChanges: api.statusChanges,
      overviewApi: api,
      actions: RemoteVoiceActions(api, api),
      capture: DictationVoiceCapture(dictation),
      reconnects: api.reconnects,
      resumes: api.resumes,
    );
    _rebuild();
  }

  /// Перестраивает экран после асинхронной подготовки.
  void _rebuild() {
    if (!mounted) return;
    setState(() => _ready = true);
  }

  @override
  void dispose() {
    final cubit = _cubit;
    final api = _api;
    final speech = _speech;
    if (cubit != null) unawaited(cubit.close());
    if (api != null) unawaited(getIt<ProfileService>().releaseVoiceApi(api));
    if (speech != null) unawaited(speech.dispose());
    super.dispose();
  }

  Future<void> _toggleSpeech() async {
    final enabled = !_speechEnabled;
    setState(() => _speechEnabled = enabled);
    if (!enabled) unawaited(_speech?.stop());
    await _settings?.write(
      ClientSettingsKeys.voiceRemoteSpeech,
      enabled ? null : 'false',
    );
  }

  /// Начинает запись, прервав текущий голосовой ответ.
  ///
  /// Иначе микрофон открывался бы во время речи телефона и мог записать
  /// собственный ответ вместо команды.
  Future<void> _startListening() async {
    await _speech?.stop();
    if (!mounted) return;
    await _cubit?.startListening();
  }

  void _onVoiceState(VoiceRemoteState state) {
    final reply = state.lastReply;
    if (reply == null || reply.id <= _spokenReplyId) return;
    _spokenReplyId = reply.id;
    final speech = _speech;
    if (!_speechEnabled || speech == null) return;
    final l10n = AppLocalizations.of(context);
    unawaited(
      speech.speak(
        voiceReplySpeech(l10n, reply),
        locale: Localizations.localeOf(context).toLanguageTag(),
      ),
    );
  }

  Future<void> _openWorkspace() async {
    final profile = _profile;
    if (profile == null) return;
    await context.router.root.replace(WorkspaceRoute(profileId: profile.id));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final cubit = _cubit;
    final problem = switch (_problem) {
      _VoiceProblem.noProfile => l10n.voiceRemoteUnavailable,
      _VoiceProblem.local => l10n.voiceRemoteUnavailable,
      _VoiceProblem.unsupported => l10n.voiceRemoteNotSupported,
      null => null,
    };
    return AppScaffold(
      appBar: AppBar(
        title: Text(
          l10n.voiceRemoteTitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          if (cubit != null)
            IconButton(
              tooltip: _speechEnabled
                  ? l10n.voiceRemoteSpeechOn
                  : l10n.voiceRemoteSpeechOff,
              icon: Icon(
                _speechEnabled ? Icons.volume_up_outlined : Icons.volume_off,
              ),
              onPressed: () => unawaited(_toggleSpeech()),
            ),
          if (_profile != null)
            IconButton(
              tooltip: l10n.voiceRemoteOpenWorkspace,
              icon: const Icon(Icons.space_dashboard_outlined),
              onPressed: () => unawaited(_openWorkspace()),
            ),
          if (cubit != null)
            BlocBuilder<VoiceRemoteCubit, VoiceRemoteState>(
              bloc: cubit,
              buildWhen: (previous, current) =>
                  previous.supported != current.supported,
              builder: (context, state) => state.supported
                  ? IconButton(
                      tooltip: l10n.commonRetry,
                      icon: const Icon(Icons.refresh),
                      onPressed: () => unawaited(cubit.refresh(force: true)),
                    )
                  : const SizedBox.shrink(),
            ),
        ],
      ),
      maxWidth: AppLayout.pageMaxWidth,
      body: problem != null
          ? AppEmptyState(
              icon: Icons.mic_off_outlined,
              title: l10n.voiceRemoteUnavailableTitle,
              message: problem,
            )
          : !_ready || cubit == null
          ? const Center(child: CircularProgressIndicator())
          : BlocProvider.value(
              value: cubit,
              child: BlocConsumer<VoiceRemoteCubit, VoiceRemoteState>(
                listenWhen: (previous, current) =>
                    previous.lastReply?.id != current.lastReply?.id,
                listener: (context, state) => _onVoiceState(state),
                builder: (context, state) =>
                    _VoiceBody(state: state, onStart: _startListening),
              ),
            ),
    );
  }
}

/// Содержимое пульта: состояние, микрофон, подтверждение, чаты и история.
class _VoiceBody extends StatelessWidget {
  const _VoiceBody({required this.state, required this.onStart});

  final VoiceRemoteState state;

  /// Запуск записи, который сначала останавливает озвучивание ответа.
  final Future<void> Function() onStart;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    if (!state.supported) {
      return AppEmptyState(
        icon: Icons.mic_off_outlined,
        title: l10n.voiceRemoteUnavailableTitle,
        message: l10n.voiceRemoteNotSupported,
      );
    }
    if (state.loading &&
        state.overview.items.isEmpty &&
        state.replies.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    final cubit = context.read<VoiceRemoteCubit>();
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.lg,
        AppSpacing.xl,
        AppSpacing.xxl,
      ),
      children: [
        if (state.status == AgentStatus.offline) ...[
          AppBanner(
            title: l10n.backendOfflineTitle,
            message: l10n.voiceRemoteReplyOffline,
            icon: Icons.cloud_off_outlined,
            tone: AppTone.warning,
            margin: EdgeInsets.zero,
          ),
          const SizedBox(height: AppSpacing.md),
        ],
        if (state.error != null) ...[
          AppBanner(
            message: l10n.agentError,
            icon: Icons.error_outline,
            tone: AppTone.danger,
            margin: EdgeInsets.zero,
            action: TextButton(
              onPressed: () => unawaited(cubit.refresh(force: true)),
              child: Text(l10n.commonRetry),
            ),
          ),
          const SizedBox(height: AppSpacing.md),
        ],
        _StatusCard(state: state),
        const SizedBox(height: AppSpacing.md),
        _MicrophoneCard(state: state, cubit: cubit, onStart: onStart),
        if (state.confirmation case final approval?) ...[
          const SizedBox(height: AppSpacing.md),
          _ApprovalConfirmation(
            approval: approval,
            forbidden:
                approval.requiresTrustedDevice ||
                approval.requiresApprovalPolicy,
            onConfirm: () => unawaited(cubit.confirmApproval()),
            onCancel: cubit.cancelConfirmation,
          ),
        ],
        const SizedBox(height: AppSpacing.lg),
        _ChatsSection(state: state, cubit: cubit),
        const SizedBox(height: AppSpacing.lg),
        _HistorySection(state: state),
        const SizedBox(height: AppSpacing.lg),
        const _CommandsSection(),
      ],
    );
  }
}

/// Живые счётчики и выбранный чат.
class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.state});

  final VoiceRemoteState state;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final item = state.selectedChat;
    final multiple = state.overview.items.length > 1;
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.voiceRemoteStatusTitle, style: theme.textTheme.titleMedium),
          const SizedBox(height: AppSpacing.sm),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              if (state.overview.runningCount > 0)
                StatusChip(
                  label: l10n.agentSummaryRunning(state.overview.runningCount),
                  tone: AppTone.progress,
                  pulse: true,
                ),
              if (state.overview.waitingCount > 0)
                StatusChip(
                  label: l10n.agentSummaryWaiting(state.overview.waitingCount),
                  tone: AppTone.waiting,
                ),
              if (state.overview.queuedCount > 0)
                StatusChip(
                  label: l10n.agentSummaryQueued(state.overview.queuedCount),
                  tone: AppTone.neutral,
                ),
              if (state.overview.items.isEmpty)
                StatusChip(
                  label: l10n.voiceRemoteStatusEmpty,
                  tone: AppTone.success,
                ),
              if (multiple && state.selectedChatId == null && item == null)
                StatusChip(
                  label: l10n.voiceRemoteChooseChat,
                  tone: AppTone.warning,
                ),
            ],
          ),
          if (item != null) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              l10n.voiceRemoteStatusLine(
                voiceChatTitle(l10n, item.title),
                agentOverviewActivityText(l10n, item),
              ),
              style: theme.textTheme.bodyMedium,
            ),
          ],
        ],
      ),
    );
  }
}

/// Большой микрофон и текущая фаза.
class _MicrophoneCard extends StatelessWidget {
  const _MicrophoneCard({
    required this.state,
    required this.cubit,
    required this.onStart,
  });

  final VoiceRemoteState state;
  final VoiceRemoteCubit cubit;

  /// Запуск записи через страницу: она останавливает текущий голосовой ответ.
  final Future<void> Function() onStart;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final phase = state.phase;
    final online = state.status == AgentStatus.online;
    final progress =
        phase == VoiceRemotePhase.starting ||
        phase == VoiceRemotePhase.recognizing ||
        phase == VoiceRemotePhase.executing;
    final canStop =
        phase == VoiceRemotePhase.listening ||
        phase == VoiceRemotePhase.starting;
    final canCancel =
        phase == VoiceRemotePhase.listening ||
        phase == VoiceRemotePhase.starting;
    final label = switch (phase) {
      VoiceRemotePhase.idle =>
        online ? l10n.voiceRemoteTapToSpeak : l10n.voiceRemoteReplyOffline,
      VoiceRemotePhase.starting ||
      VoiceRemotePhase.listening => l10n.voiceRemoteListening,
      VoiceRemotePhase.recognizing => l10n.voiceRemoteRecognizing,
      VoiceRemotePhase.executing => l10n.voiceRemoteExecuting,
    };
    return AppCard(
      accent: phase == VoiceRemotePhase.listening
          ? theme.colorScheme.primary
          : null,
      child: Column(
        children: [
          IconButton.filled(
            tooltip: canStop ? l10n.voiceRemoteStop : l10n.voiceRemoteStart,
            onPressed: progress
                ? null
                : phase == VoiceRemotePhase.idle
                ? (online ? () => unawaited(onStart()) : null)
                : canStop
                ? () => unawaited(cubit.stopListening())
                : null,
            iconSize: AppSpacing.xxl,
            style: IconButton.styleFrom(
              minimumSize: Size.square(AppSpacing.xxl * 3),
              shape: const CircleBorder(),
            ),
            icon: progress
                ? const SizedBox.square(
                    dimension: AppSpacing.xl,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Icon(canStop ? Icons.stop_rounded : Icons.mic_none_rounded),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            label,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyLarge,
          ),
          if (state.partialText.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(
              state.partialText,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
          ],
          if (canCancel) ...[
            const SizedBox(height: AppSpacing.sm),
            TextButton.icon(
              onPressed: () => unawaited(cubit.cancelListening()),
              icon: const Icon(Icons.close, size: 18),
              label: Text(l10n.voiceRemoteCancel),
            ),
          ],
        ],
      ),
    );
  }
}

/// Подтверждение карточки после нажатия на экране.
class _ApprovalConfirmation extends StatelessWidget {
  const _ApprovalConfirmation({
    required this.approval,
    required this.forbidden,
    required this.onConfirm,
    required this.onCancel,
  });

  final ApprovalRequest approval;
  final bool forbidden;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final destructive = approval.risk == ApprovalRisk.destructive;
    final tone = destructive ? AppTone.danger : AppTone.waiting;
    final scheme = theme.colorScheme;
    return ActionCard(
      title: l10n.voiceRemoteApprovalTitle,
      icon: Icons.fact_check_outlined,
      tone: tone,
      actions: [
        TextButton(onPressed: onCancel, child: Text(l10n.commonCancel)),
        FilledButton(
          onPressed: forbidden ? null : onConfirm,
          style: destructive
              ? FilledButton.styleFrom(
                  backgroundColor: scheme.error,
                  foregroundColor: scheme.onError,
                )
              : null,
          child: Text(l10n.voiceRemoteApprovalConfirm),
        ),
      ],
      children: [
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            StatusChip(
              label: voiceApprovalRiskText(l10n, approval.risk),
              tone: tone,
            ),
            MetaChip(
              icon: Icons.build_outlined,
              label: l10n.voiceRemoteApprovalTool(approval.toolName),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.sm),
        Text(
          approval.summary,
          style: theme.textTheme.bodyMedium?.copyWith(
            fontFamily: AppTheme.monoFamily,
          ),
        ),
        if (approval.reason.trim().isNotEmpty) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            l10n.voiceRemoteApprovalReason(approval.reason),
            style: theme.textTheme.bodySmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
        if (forbidden) ...[
          const SizedBox(height: AppSpacing.sm),
          Text(
            l10n.voiceRemoteApprovalForbidden,
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
          ),
        ],
      ],
    );
  }
}

/// Список активных чатов с выбором адресата команд.
class _ChatsSection extends StatelessWidget {
  const _ChatsSection({required this.state, required this.cubit});

  final VoiceRemoteState state;
  final VoiceRemoteCubit cubit;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final items = state.overview.items;
    final selected = state.selectedChat?.chatId;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l10n.voiceRemoteChatsTitle, style: theme.textTheme.titleMedium),
        const SizedBox(height: AppSpacing.sm),
        if (items.isEmpty)
          Text(
            l10n.voiceRemoteChatsEmpty,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else
          for (final item in items)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _ChatRow(
                key: ValueKey(item.chatId),
                item: item,
                selected: item.chatId == selected,
                onTap: () => cubit.selectChat(item.chatId),
              ),
            ),
      ],
    );
  }
}

class _ChatRow extends StatelessWidget {
  const _ChatRow({
    required this.item,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final AgentOverviewItem item;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final tone = agentOverviewTone(item);
    return AppCard(
      onTap: onTap,
      accent: selected ? theme.colorScheme.primary : null,
      child: Row(
        children: [
          Icon(
            selected
                ? Icons.radio_button_checked
                : Icons.radio_button_unchecked,
            size: 20,
            color: selected
                ? theme.colorScheme.primary
                : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: AppSpacing.xs),
          StatusDot(
            tone: tone,
            pulse: item.phase == AgentOverviewPhase.running,
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  voiceChatTitle(l10n, item.title),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall,
                ),
                Text(
                  agentOverviewActivityText(l10n, item),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          StatusChip(label: agentOverviewPhaseLabel(l10n, item), tone: tone),
        ],
      ),
    );
  }
}

/// Короткая история ответов пульта.
class _HistorySection extends StatelessWidget {
  const _HistorySection({required this.state});

  final VoiceRemoteState state;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final replies = state.replies.reversed.toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(l10n.voiceRemoteHistoryTitle, style: theme.textTheme.titleMedium),
        const SizedBox(height: AppSpacing.sm),
        if (replies.isEmpty)
          Text(
            l10n.voiceRemoteHistoryEmpty,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else
          for (final reply in replies)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: _ReplyCard(key: ValueKey(reply.id), reply: reply),
            ),
      ],
    );
  }
}

class _ReplyCard extends StatelessWidget {
  const _ReplyCard({required this.reply, super.key});

  final VoiceRemoteReply reply;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final tone = _toneOf(reply.kind);
    final transcript = reply.transcript?.trim() ?? '';
    return AppCard(
      accent: toneColors(context, tone).foreground,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (transcript.isNotEmpty) ...[
            Text(
              l10n.voiceRemoteHeard(transcript),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
          Text(voiceReplyText(l10n, reply), style: theme.textTheme.bodyMedium),
        ],
      ),
    );
  }

  static AppTone _toneOf(VoiceReplyKind kind) => switch (kind) {
    VoiceReplyKind.failed || VoiceReplyKind.offline => AppTone.danger,
    VoiceReplyKind.approvalPending ||
    VoiceReplyKind.approvalForbidden ||
    VoiceReplyKind.ambiguousApproval ||
    VoiceReplyKind.chooseChat => AppTone.waiting,
    VoiceReplyKind.stopped ||
    VoiceReplyKind.paused ||
    VoiceReplyKind.resumed ||
    VoiceReplyKind.approved ||
    VoiceReplyKind.declined ||
    VoiceReplyKind.dictated => AppTone.success,
    _ => AppTone.neutral,
  };
}

/// Примеры команд и напоминание о ведущем слове.
class _CommandsSection extends StatelessWidget {
  const _CommandsSection();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return AppCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.voiceRemoteCommandsTitle,
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(l10n.voiceRemoteExamples, style: theme.textTheme.bodyMedium),
          const SizedBox(height: AppSpacing.xs),
          Text(
            l10n.voiceRemoteWakeHint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
