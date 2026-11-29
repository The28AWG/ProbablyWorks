import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/workspace_summary.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Баннер подтверждения handoff в оболочке рабочей области.
///
/// Виджет живёт рядом с дайджестом и виден на всех вкладках: запрос может
/// прийти, пока пользователь смотрит настройки или входящие. Подтверждение —
/// часть транзакции, поэтому без него чат не открывается и управление не
/// переходит.
class HandoffRequestHost extends StatefulWidget {
  const HandoffRequestHost({super.key});

  @override
  State<HandoffRequestHost> createState() => _HandoffRequestHostState();
}

class _HandoffRequestHostState extends State<HandoffRequestHost> {
  /// Идёт запрос подтверждения или отказа: повторное нажатие не нужно.
  var _handling = false;

  /// Ошибка последней попытки остаётся внутри баннера и позволяет повторить.
  String? _error;

  /// Запрос, для которого показана ошибка: при смене запроса она неактуальна.
  String? _errorFor;

  Future<void> _accept(
    ChatListCubit cubit,
    ClientHandoffRequestView request,
  ) async {
    if (_handling) return;
    setState(() {
      _handling = true;
      _error = null;
    });
    final accepted = await cubit.acceptHandoff(request.id);
    if (!mounted) return;
    setState(() {
      _handling = false;
      if (!accepted) {
        _error = AppLocalizations.of(context).chatHandoffAcceptFailed;
        _errorFor = request.id;
      }
    });
    if (!accepted) return;
    // Открываем после подтверждения: сервер уже считает этот экран
    // владельцем чата, и обычный маршрут подхватит подписку и снимок хода.
    // Workspace-запрос несёт не только чат: набор открытых чатов и активный
    // раздел восстанавливаются до перехода.
    final workspace = request.workspace;
    if (workspace != null) {
      context.read<WorkspaceChatsCubit>().restore(workspace);
      openWorkspace(context, workspace);
    } else {
      openChat(context, request.chatId);
    }
  }

  Future<void> _decline(
    ChatListCubit cubit,
    ClientHandoffRequestView request,
  ) async {
    if (_handling) return;
    setState(() {
      _handling = true;
      _error = null;
    });
    final declined = await cubit.declineHandoff(request.id);
    if (!mounted) return;
    setState(() {
      _handling = false;
      // Отказ не удался: баннер остаётся, текст объясняет, что действие не
      // прошло, а не что чат не открылся.
      if (!declined) {
        _error = AppLocalizations.of(context).chatHandoffDeclineFailed;
        _errorFor = request.id;
      }
    });
  }

  @override
  Widget build(BuildContext context) =>
      BlocBuilder<ChatListCubit, ChatListState>(
        buildWhen: (previous, current) =>
            previous.incomingHandoff?.id != current.incomingHandoff?.id,
        builder: (context, state) {
          final request = state.incomingHandoff;
          if (request == null) return const SizedBox.shrink();
          final l10n = AppLocalizations.of(context);
          final cubit = context.read<ChatListCubit>();
          final error = _errorFor == request.id ? _error : null;
          final workspace = request.workspace;
          final heading = workspace != null
              ? l10n.workspaceHandoffRequestTitle
              : l10n.chatHandoffRequestTitle;
          final chatTitle = request.chatTitle.isEmpty
              ? l10n.chatsNew
              : request.chatTitle;
          final device = request.fromDeviceName.isEmpty
              ? l10n.chatPresenceUnknownDevice
              : request.fromDeviceName;
          final message = workspace != null
              ? l10n.workspaceHandoffRequestMessage(
                  workspaceSummary(l10n, workspace),
                  device,
                )
              : l10n.chatHandoffRequestMessage(chatTitle, device);
          return Padding(
            padding: const EdgeInsetsDirectional.only(
              start: AppSpacing.lg,
              top: AppSpacing.sm,
              end: AppSpacing.lg,
            ),
            child: AppCard(
              accent: Theme.of(context).colorScheme.primary,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        workspace != null
                            ? Icons.workspaces_outline
                            : Icons.swap_horiz,
                        size: 20,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              heading,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              message,
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (error != null) ...[
                    const SizedBox(height: AppSpacing.sm),
                    AppBanner(
                      margin: EdgeInsets.zero,
                      tone: AppTone.danger,
                      icon: Icons.error_outline,
                      message: error,
                    ),
                  ],
                  const SizedBox(height: AppSpacing.sm),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Wrap(
                      spacing: AppSpacing.xs,
                      runSpacing: AppSpacing.xs,
                      children: [
                        TextButton(
                          onPressed: _handling
                              ? null
                              : () => unawaited(_decline(cubit, request)),
                          child: Text(l10n.chatHandoffLater),
                        ),
                        FilledButton(
                          onPressed: _handling
                              ? null
                              : () => unawaited(_accept(cubit, request)),
                          child: Text(
                            workspace != null
                                ? l10n.workspaceHandoffRestore
                                : l10n.chatHandoffOpen,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      );
}
