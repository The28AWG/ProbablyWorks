import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/device_request_api.dart';
import 'package:pw_agent/agent/domain/device_request.dart';

/// Карточка запроса агента к этому устройству.
///
/// Живёт в оболочке рядом с handoff и видна на всех вкладках: агент может
/// попросить открыть diff или подтвердить действие, пока пользователь смотрит
/// настройки. Возможность устройства — только описание интерфейса, поэтому
/// запрос всегда ждёт явного решения и никогда не выполняется молча.
class DeviceRequestHost extends StatefulWidget {
  const DeviceRequestHost({super.key});

  @override
  State<DeviceRequestHost> createState() => _DeviceRequestHostState();
}

class _DeviceRequestHostState extends State<DeviceRequestHost> {
  var _handling = false;
  String? _error;
  String? _errorFor;

  Future<void> _accept(ChatListCubit cubit, DeviceRequestView request) async {
    if (_handling) return;
    setState(() {
      _handling = true;
      _error = null;
    });
    final chatId = request.chatId;
    // Итог — это решение пользователя, а не доказательство, что клиент сам
    // открыл diff или сделал снимок. Агент получает только факт подтверждения
    // и действие, чтобы не выдавать желаемое за выполненное.
    final result = <String, Object?>{
      'confirmed': true,
      'action': request.action.name,
      'chatId': ?chatId,
    };
    final accepted = await cubit.acceptDeviceRequest(
      request.id,
      result: result,
    );
    if (!mounted) return;
    setState(() {
      _handling = false;
      if (!accepted) {
        _error = AppLocalizations.of(context).deviceRequestAcceptFailed;
        _errorFor = request.id;
      }
    });
    if (!accepted) return;
    // Запрос «открой diff» относится к чату: после подтверждения открываем
    // его там, где пользователь уже работает. Остальные действия (снимок,
    // карточка подтверждения) не меняют маршрут сами по себе.
    if (chatId != null &&
        (request.action == DeviceRequestAction.openDiff ||
            request.action == DeviceRequestAction.openFile)) {
      openChat(context, chatId);
    }
  }

  Future<void> _decline(ChatListCubit cubit, DeviceRequestView request) async {
    if (_handling) return;
    setState(() {
      _handling = true;
      _error = null;
    });
    final declined = await cubit.declineDeviceRequest(request.id);
    if (!mounted) return;
    setState(() {
      _handling = false;
      if (!declined) {
        _error = AppLocalizations.of(context).deviceRequestDeclineFailed;
        _errorFor = request.id;
      }
    });
  }

  String _heading(AppLocalizations l10n, DeviceRequestView request) {
    if (request.title.isNotEmpty) return request.title;
    return switch (request.action) {
      DeviceRequestAction.openDiff => l10n.deviceRequestOpenDiff,
      DeviceRequestAction.openFile => l10n.deviceRequestOpenFile,
      DeviceRequestAction.screenshot => l10n.deviceRequestScreenshot,
      DeviceRequestAction.confirm => l10n.deviceRequestConfirm,
      DeviceRequestAction.openTerminal => l10n.deviceRequestOpenTerminal,
    };
  }

  /// Пояснение от агента: что именно просят открыть или подтвердить.
  String? _summaryOf(DeviceRequestView request) {
    final value = request.payload['summary'];
    return value is String && value.trim().isNotEmpty ? value.trim() : null;
  }

  /// Путь или URL, к которому относится просьба.
  String? _targetOf(DeviceRequestView request) {
    for (final key in const ['path', 'url']) {
      final value = request.payload[key];
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  /// Тело diff, если агент прислал его вместе с запросом.
  String? _diffOf(DeviceRequestView request) {
    if (request.action != DeviceRequestAction.openDiff) return null;
    final value = request.payload['diff'];
    return value is String && value.trim().isNotEmpty ? value : null;
  }

  @override
  Widget build(BuildContext context) =>
      BlocBuilder<ChatListCubit, ChatListState>(
        buildWhen: (previous, current) =>
            previous.incomingDeviceRequest?.id !=
            current.incomingDeviceRequest?.id,
        builder: (context, state) {
          final request = state.incomingDeviceRequest;
          if (request == null) return const SizedBox.shrink();
          final l10n = AppLocalizations.of(context);
          final cubit = context.read<ChatListCubit>();
          final error = _errorFor == request.id ? _error : null;
          final device = request.deviceName.isEmpty
              ? l10n.chatPresenceUnknownDevice
              : request.deviceName;
          return Padding(
            padding: const EdgeInsetsDirectional.only(
              start: AppSpacing.lg,
              top: AppSpacing.sm,
              end: AppSpacing.lg,
            ),
            child: AppCard(
              accent: Theme.of(context).colorScheme.secondary,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.devices_other_outlined,
                        size: 20,
                        color: Theme.of(context).colorScheme.secondary,
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              _heading(l10n, request),
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              l10n.deviceRequestMessage(device),
                              style: Theme.of(context).textTheme.bodyMedium,
                            ),
                            if (request.destructive) ...[
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                l10n.deviceRequestTrustedNote,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                            if (_summaryOf(request) case final summary?) ...[
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                summary,
                                style: Theme.of(context).textTheme.bodySmall,
                              ),
                            ],
                            if (_targetOf(request) case final target?) ...[
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                target,
                                style: Theme.of(context).textTheme.bodySmall
                                    ?.copyWith(fontFamily: AppTheme.monoFamily),
                              ),
                            ],
                            // «Открыть diff» действительно показывает diff на
                            // этом устройстве. Без тела diff карточка остаётся
                            // просьбой, а не обещанием, что файл уже открыт.
                            if (_diffOf(request) case final diff?) ...[
                              const SizedBox(height: AppSpacing.sm),
                              DiffView(diff: diff, maxHeight: 200),
                            ],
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
                          child: Text(l10n.deviceRequestDecline),
                        ),
                        FilledButton(
                          onPressed: _handling
                              ? null
                              : () => unawaited(_accept(cubit, request)),
                          child: Text(l10n.deviceRequestAccept),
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
