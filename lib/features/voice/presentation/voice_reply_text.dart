/// Тексты ответов голосового пульта.
///
/// Один и тот же ответ показывается на экране и произносится. Функция без
/// `spoken` годится для экрана: она сохраняет подробности ошибки. Для речи
/// подробности убираются, чтобы телефон не читал технический текст и лишний
/// раз не повторял продиктованное.
library;

import 'package:probably_works/features/agent/presentation/agent_overview_presentation.dart';
import 'package:probably_works/features/voice/presentation/bloc/voice_remote_cubit.dart';
import 'package:probably_works/features/voice/presentation/voice_capture.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';

/// Название чата для ответа. Пустой заголовок — «Новый чат».
String voiceChatTitle(AppLocalizations l10n, String? title) {
  final value = title?.trim() ?? '';
  return value.isEmpty ? l10n.chatsNew : value;
}

/// Текст ответа для экрана.
String voiceReplyText(AppLocalizations l10n, VoiceRemoteReply reply) =>
    _replyText(l10n, reply, spoken: false);

/// Текст ответа для синтеза речи.
String voiceReplySpeech(AppLocalizations l10n, VoiceRemoteReply reply) =>
    _replyText(l10n, reply, spoken: true);

String _replyText(
  AppLocalizations l10n,
  VoiceRemoteReply reply, {
  required bool spoken,
}) => switch (reply.kind) {
  VoiceReplyKind.status => _statusText(l10n, reply),
  VoiceReplyKind.help => l10n.voiceRemoteReplyHelp,
  VoiceReplyKind.unclear => l10n.voiceRemoteReplyUnclear,
  VoiceReplyKind.missingWakeWord => l10n.voiceRemoteReplyMissingWake,
  VoiceReplyKind.offline => l10n.voiceRemoteReplyOffline,
  VoiceReplyKind.noChat => l10n.voiceRemoteReplyNoChat,
  VoiceReplyKind.chooseChat => l10n.voiceRemoteReplyChooseChat,
  VoiceReplyKind.stopped => l10n.voiceRemoteReplyStopped(
    voiceChatTitle(l10n, reply.chatTitle),
  ),
  VoiceReplyKind.paused => l10n.voiceRemoteReplyPaused(
    voiceChatTitle(l10n, reply.chatTitle),
  ),
  VoiceReplyKind.resumed => l10n.voiceRemoteReplyResumed(
    voiceChatTitle(l10n, reply.chatTitle),
  ),
  VoiceReplyKind.approvalPending => l10n.voiceRemoteReplyApprovalPending,
  VoiceReplyKind.approvalForbidden => l10n.voiceRemoteReplyApprovalForbidden,
  VoiceReplyKind.approved =>
    spoken
        ? l10n.voiceRemoteReplyApprovedShort
        : _decisionText(
            l10n,
            approved: true,
            summary: reply.approval?.summary ?? reply.detail,
          ),
  VoiceReplyKind.declined =>
    spoken
        ? l10n.voiceRemoteReplyDeclinedShort
        : _decisionText(
            l10n,
            approved: false,
            summary: reply.approval?.summary ?? reply.detail,
          ),
  VoiceReplyKind.noPendingApproval => l10n.voiceRemoteReplyNoPending(
    voiceChatTitle(l10n, reply.chatTitle),
  ),
  VoiceReplyKind.ambiguousApproval => l10n.voiceRemoteReplyAmbiguousApproval,
  VoiceReplyKind.dictated =>
    spoken
        ? l10n.voiceRemoteReplyDictated(voiceChatTitle(l10n, reply.chatTitle))
        : _dictatedText(l10n, reply),
  VoiceReplyKind.dictateEmpty => l10n.voiceRemoteReplyDictateEmpty,
  VoiceReplyKind.failed => _failedText(l10n, reply, spoken: spoken),
};

String _statusText(AppLocalizations l10n, VoiceRemoteReply reply) {
  final parts = <String>[
    if (reply.running > 0) l10n.agentSummaryRunning(reply.running),
    if (reply.waiting > 0) l10n.agentSummaryWaiting(reply.waiting),
    if (reply.queued > 0) l10n.agentSummaryQueued(reply.queued),
  ];
  final top = reply.topChat;
  if (top != null) {
    parts.add(
      l10n.voiceRemoteStatusLine(
        voiceChatTitle(l10n, top.title),
        agentOverviewActivityText(l10n, top),
      ),
    );
  }
  return parts.isEmpty ? l10n.voiceRemoteStatusEmpty : parts.join(' ');
}

String _decisionText(
  AppLocalizations l10n, {
  required bool approved,
  required String? summary,
}) {
  final text = summary?.trim() ?? '';
  if (text.isEmpty) {
    return approved
        ? l10n.voiceRemoteReplyApprovedShort
        : l10n.voiceRemoteReplyDeclinedShort;
  }
  return approved
      ? l10n.voiceRemoteReplyApproved(text)
      : l10n.voiceRemoteReplyDeclined(text);
}

String _dictatedText(AppLocalizations l10n, VoiceRemoteReply reply) {
  final base = l10n.voiceRemoteReplyDictated(
    voiceChatTitle(l10n, reply.chatTitle),
  );
  final text = reply.detail?.trim();
  if (text == null || text.isEmpty) return base;
  return '$base\n${l10n.voiceRemoteDictatedPreview(text)}';
}

String _failedText(
  AppLocalizations l10n,
  VoiceRemoteReply reply, {
  required bool spoken,
}) {
  final problem = reply.captureProblem;
  if (problem != null) return voiceCaptureProblemText(l10n, problem);
  if (spoken) return l10n.voiceRemoteReplyFailedSpeech;
  final detail = reply.detail?.trim();
  if (detail == null || detail.isEmpty) {
    return l10n.voiceRemoteReplyFailedSpeech;
  }
  return l10n.voiceRemoteReplyFailed(detail);
}

/// Текст ошибки записи. Переиспользует сообщения диктовки, чтобы пульт и
/// композер объясняли одно и то же одинаково.
String voiceCaptureProblemText(
  AppLocalizations l10n,
  VoiceCaptureProblem problem,
) => switch (problem) {
  VoiceCaptureProblem.permission => l10n.dictationPermissionDenied,
  VoiceCaptureProblem.microphone => l10n.dictationMicrophoneMissing,
  VoiceCaptureProblem.model => l10n.dictationModelMissing,
  VoiceCaptureProblem.unsupported => l10n.dictationUnsupported,
  VoiceCaptureProblem.empty => l10n.dictationEmptySpeech,
  VoiceCaptureProblem.failed => l10n.voiceRemoteReplyFailedSpeech,
};

/// Подпись риска карточки.
String voiceApprovalRiskText(AppLocalizations l10n, ApprovalRisk risk) =>
    switch (risk) {
      ApprovalRisk.read => l10n.voiceRemoteApprovalRiskRead,
      ApprovalRisk.write => l10n.voiceRemoteApprovalRiskWrite,
      ApprovalRisk.destructive => l10n.approvalRiskDestructive,
    };
