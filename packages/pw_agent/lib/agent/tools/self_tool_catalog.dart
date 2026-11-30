import 'package:pw_agent/agent/tools/tool_catalog.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';

/// Инструменты самонастройки приложения. Доступны всегда; правила работы описаны в скилле probablyworks.
/// Гарантии (пароли, ключи хоста, подтверждение keyPath и записи) обеспечивает код, а не текст скилла.
abstract final class SelfToolCatalog {
  const SelfToolCatalog._();

  static const _hostId = {
    'type': 'string',
    'description': 'Host id from host_list',
  };

  static const specs = [
    LlmToolSpec(
      name: ToolNames.hostList,
      description:
          'List ProbablyWorks hosts (not remote commands): id, name, kind, address, port, username, '
          'os, default workspace, notes and the last connection check.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    LlmToolSpec(
      name: ToolNames.hostAdd,
      description:
          'Add an SSH host. Passwords, passphrases and private keys are never accepted: the user enters them on the Hosts page. '
          'keyPath is a path on the machine running ProbablyWorks, passed exactly as the user wrote it (absolute, ~ or ~/...). '
          'The user is asked to approve it unless the user named it.',
      parameters: {
        'type': 'object',
        'properties': {
          'name': {'type': 'string'},
          'address': {'type': 'string', 'description': 'Host name or IP'},
          'port': {'type': 'integer', 'description': 'Default 22'},
          'username': {'type': 'string'},
          'authType': {
            'type': 'string',
            'enum': ['key', 'password'],
          },
          'keyPath': {
            'type': 'string',
            'description': 'Path to a private key file, only for authType key',
          },
          'os': {
            'type': 'string',
            'enum': ['posix', 'macos', 'windows'],
          },
          'defaultWorkspace': {'type': 'string'},
          'notes': {'type': 'string'},
        },
        'required': ['name', 'address'],
      },
    ),
    LlmToolSpec(
      name: ToolNames.hostUpdate,
      description:
          'Rename a host, replace its notes, or change its default workspace. '
          'Notes are replaced as a whole: read them with host_list first. '
          'Address, port, keys and authentication are changed on the Hosts page.',
      parameters: {
        'type': 'object',
        'properties': {
          'id': _hostId,
          'name': {'type': 'string'},
          'notes': {
            'type': 'string',
            'description': 'Empty string clears the notes',
          },
          'defaultWorkspace': {
            'type': 'string',
            'description': 'Empty string clears it',
          },
        },
        'required': ['id'],
      },
    ),
    LlmToolSpec(
      name: ToolNames.hostTest,
      description:
          'Quick connection check of a host: runs host_info and saves the result. '
          'Returns ok with latency, or the failure reason.',
      parameters: {
        'type': 'object',
        'properties': {'id': _hostId},
        'required': ['id'],
      },
    ),
    LlmToolSpec(
      name: ToolNames.hostDiagnose,
      description:
          'Step-by-step connection diagnostics of a host: address and port reachability, '
          'stored credentials and key file, and the connection itself. Never accepts a host key.',
      parameters: {
        'type': 'object',
        'properties': {'id': _hostId},
        'required': ['id'],
      },
    ),
    LlmToolSpec(
      name: ToolNames.settingsRead,
      description:
          'Read the app settings that can be changed: language, themeMode, defaultModel, titleModel, pinnedModels, '
          'limits (JSON), stepsGroup, stepsExpandWhileActive, stepsThoughts, stepsTools.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    LlmToolSpec(
      name: ToolNames.settingsUpdate,
      description:
          'Change one app setting by key (see settings_read). Value is text: '
          'language is system, en or ru; themeMode is system, light or dark; models are model ids; pinnedModels is a JSON array of ids; '
          'limits is a JSON object; stepsGroup and stepsExpandWhileActive are yes or no; '
          'stepsThoughts is current, all or expanded; '
          'stepsTools is active, all or expanded.',
      parameters: {
        'type': 'object',
        'properties': {
          'key': {
            'type': 'string',
            'enum': [
              'language',
              'themeMode',
              'defaultModel',
              'titleModel',
              'pinnedModels',
              'limits',
              'stepsGroup',
              'stepsExpandWhileActive',
              'stepsThoughts',
              'stepsTools',
            ],
          },
          'value': {'type': 'string'},
        },
        'required': ['key', 'value'],
      },
    ),
    LlmToolSpec(
      name: ToolNames.deviceList,
      description:
          'List live ProbablyWorks screens and devices: id, name, trust, '
          'whether the device may approve destructive actions, and the '
          'capabilities each device declared. Use it before request_device when '
          'the user names a device or asks what this device can show.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    LlmToolSpec(
      name: ToolNames.requestDevice,
      description:
          'Ask a specific device to do something through the user. This is a '
          'proposal, not a remote command: the device shows a card, and the user '
          'confirms or declines. The tool waits for that decision and returns it. '
          'accepted means the user approved the request on that device; it does '
          'not prove the client opened the file, took the screenshot or ran the '
          'action. Use it to show a diff on the desktop, ask for a screenshot, '
          'or ask a trusted device to confirm an action. '
          'Destructive actions (confirm, openTerminal) go only to a device whose '
          'approval policy allows destructive confirmations.',
      parameters: {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'enum': [
              'openDiff',
              'openFile',
              'screenshot',
              'confirm',
              'openTerminal',
            ],
          },
          'device': {
            'type': 'string',
            'description':
                'Optional device id or a part of its name from device_list. '
                'Omit to let the server choose a capable device.',
          },
          'chatId': {
            'type': 'string',
            'description':
                'Chat the request belongs to. Defaults to the current chat.',
          },
          'title': {
            'type': 'string',
            'description': 'Short card heading, in the user language.',
          },
          'path': {
            'type': 'string',
            'description': 'Optional file path for openDiff or openFile.',
          },
          'url': {
            'type': 'string',
            'description': 'Optional URL the device should show.',
          },
          'summary': {
            'type': 'string',
            'description': 'Optional one-line explanation shown on the device.',
          },
          'diff': {
            'type': 'string',
            'description':
                'Optional unified diff for openDiff. The device shows it in '
                'the card; keep it small (the payload limit is 4096 chars).',
          },
          'expiresInSeconds': {
            'type': 'integer',
            'description': 'How long to wait for the answer (5..600 seconds).',
          },
        },
        'required': ['action'],
      },
    ),
  ];
}
