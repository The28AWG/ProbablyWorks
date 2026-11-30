part of 'tool_executor.dart';

/// Инструменты адресных запросов к устройствам.
///
/// `device_list` читает живые экраны, `request_device` показывает карточку на
/// выбранном устройстве и ждёт решения пользователя. Это не удалённое
/// исполнение: возможность устройства описывает интерфейс, а не разрешение,
/// поэтому итог всегда проходит через человека на целевой поверхности.
extension _ToolExecutorDevice on ToolExecutor {
  Future<ToolResult> _deviceList(
    ToolContext _,
    LlmToolCall _,
    Map<String, dynamic> _,
  ) async {
    final targets = _deviceRequests.liveTargets();
    if (targets.isEmpty) {
      return const ToolResult(
        'No live devices are connected to this agent. '
        'A device request can be sent only to an online screen.',
      );
    }
    final buffer = StringBuffer('Live devices:\n');
    for (final target in targets) {
      final capabilities = target.capabilities;
      buffer.writeln(
        '- ${target.deviceKey} | ${target.deviceName} | '
        'trusted: ${target.trusted ? 'yes' : 'no'} | '
        'destructive: ${target.mayApproveDestructive ? 'yes' : 'no'} | '
        'capabilities: ${_deviceCapabilitiesText(capabilities)}',
      );
    }
    return ToolResult(buffer.toString().trimRight());
  }

  Future<ToolResult> _requestDevice(
    ToolContext ctx,
    LlmToolCall call,
    Map<String, dynamic> args,
  ) async {
    final action = DeviceRequestAction.parse(args['action']);
    if (action == null) {
      return const ToolResult(
        'invalid action: expected openDiff, openFile, screenshot, confirm '
        'or openTerminal',
        isError: true,
      );
    }
    final rawChatId = args['chatId'];
    final chatId = rawChatId is String && rawChatId.trim().isNotEmpty
        ? rawChatId.trim()
        : ctx.chat.id;
    // Маршрут сервера проверяет, что чат существует и принадлежит экрану.
    // Инструмент работает с сервисом напрямую, поэтому повторяет хотя бы
    // проверку существования: иначе карточка вела бы в несуществующий чат.
    if (chatId != ctx.chat.id && await _chats.chat(chatId) == null) {
      return ToolResult('chat $chatId not found', isError: true);
    }
    final rawDevice = args['device'];
    final rawTitle = args['title'];
    final seconds = args['expiresInSeconds'];
    final expiresIn = seconds is num && seconds.isFinite
        ? Duration(seconds: seconds.toInt())
        : null;
    final payload = <String, Object?>{
      for (final key in const ['path', 'url', 'summary', 'diff'])
        if (args[key] case final String value when value.trim().isNotEmpty)
          key: value.trim(),
    };
    // Шаг журнала создаётся сразу: пользователь видит, что агент попросил
    // устройство, даже пока карточка ещё не подтверждена.
    final run = _newRun(
      ctx,
      ToolExecutor._uuid.v4(),
      call,
      args,
      ToolRunStatus.running,
      command:
          '${action.name} on '
          '${rawDevice is String && rawDevice.trim().isNotEmpty ? rawDevice : 'a suitable device'}',
    );
    await _saveRun(run);
    try {
      final start = _deviceRequests.request(
        action: action,
        origin: ActionOrigin(actor: ActionActor.agent, at: DateTime.now()),
        deviceHint: rawDevice is String && rawDevice.trim().isNotEmpty
            ? rawDevice.trim()
            : null,
        chatId: chatId,
        title: rawTitle is String && rawTitle.trim().isNotEmpty
            ? rawTitle.trim()
            : null,
        payload: payload,
        expiresIn: expiresIn,
      );
      final request = start.request;
      final timeout = request.expiresAt.difference(DateTime.now());
      final outcome = await start.outcome.timeout(
        timeout + const Duration(seconds: 5),
        onTimeout: () =>
            _deviceRequests.cancel(request.id, reason: 'timeout') ??
            DeviceRequestOutcome(request),
      );
      final text = _deviceRequestOutcomeText(request, outcome);
      await _saveRun(
        run.copyWith(
          status: ToolRunStatus.done,
          resultError: !outcome.accepted,
          finishedAt: DateTime.now(),
          resultPreview: previewToolText(text),
        ),
      );
      return ToolResult(text, isError: !outcome.accepted);
    } on DeviceRequestException catch (error) {
      final text =
          'request_device failed: ${error.problem.name}'
          '${error.detail.isEmpty ? '' : ' (${error.detail})'}';
      await _saveRun(
        run.copyWith(
          status: ToolRunStatus.done,
          resultError: true,
          finishedAt: DateTime.now(),
          resultPreview: previewToolText(text),
        ),
      );
      return ToolResult(text, isError: true);
    }
  }

  String _deviceRequestOutcomeText(
    DeviceRequest request,
    DeviceRequestOutcome outcome,
  ) {
    final device = request.deviceName.isEmpty
        ? request.deviceKey
        : request.deviceName;
    final target = outcome.result;
    final status = outcome.status.name;
    return [
      'device request ${request.id} for ${request.action.name} on $device: $status',
      if (outcome.accepted) 'accepted means the user approved the request on that device; it does not prove the client performed the action',
      if (outcome.reason case final reason? when reason.isNotEmpty)
        'reason: $reason',
      if (target != null && target.isNotEmpty) 'result: $target',
    ].join('\n');
  }

  String _deviceCapabilitiesText(DeviceCapabilities? capabilities) {
    if (capabilities == null) return 'unknown (old client)';
    final values = [
      if (capabilities.diffView) 'diffView',
      if (capabilities.terminal) 'terminal',
      if (capabilities.camera) 'camera',
      if (capabilities.voice) 'voice',
      if (capabilities.approvalActions) 'approvalActions',
      if (capabilities.readState) 'readState',
      if (capabilities.handoff) 'handoff',
      if (capabilities.workspace) 'workspace',
      if (capabilities.follow) 'follow',
    ];
    return values.isEmpty ? 'none' : values.join(', ');
  }
}
