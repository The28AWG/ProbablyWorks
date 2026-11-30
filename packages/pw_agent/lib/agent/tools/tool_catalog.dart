import 'package:pw_agent/providers/ai/llm_port.dart';

/// Каталог инструментов v1. Имена стабильны: на них завязаны PolicyEngine и ToolExecutor.
abstract final class ToolNames {
  const ToolNames._();
  static const hostInfo = 'host_info';
  static const listDir = 'list_dir';
  static const readFile = 'read_file';
  static const grep = 'grep';
  static const which = 'which';
  static const runCommand = 'run_command';
  static const writeFile = 'write_file';
  static const editFile = 'edit_file';
  static const applyPatch = 'apply_patch';
  static const deleteFile = 'delete_file';
  static const movePath = 'move_path';
  static const copyPath = 'copy_path';
  static const makeDir = 'make_dir';
  static const statPath = 'stat_path';
  static const glob = 'glob';
  static const setGoal = 'set_goal';
  static const updatePlan = 'update_plan';
  static const pinFact = 'pin_fact';
  static const unpinFact = 'unpin_fact';
  static const listStateRevisions = 'list_state_revisions';
  static const getStateRevision = 'get_state_revision';
  static const scheduleTask = 'schedule_task';
  static const listScheduledTasks = 'list_scheduled_tasks';
  static const cancelScheduledTask = 'cancel_scheduled_task';
  static const chatHistorySearch = 'chat_history_search';
  static const listRuns = 'list_runs';
  static const readRunOutput = 'read_run_output';
  static const stopRun = 'stop_run';
  static const listSkills = 'list_skills';
  static const loadSkill = 'load_skill';
  static const askUser = 'ask_user';
  static const finish = 'finish';
  static const delegateTask = 'delegate_task';
  static const waitSubagent = 'wait_subagent';
  static const readSubagentReport = 'read_subagent_report';

  // Self-инструменты: всегда доступны, см. SelfToolCatalog.
  static const hostList = 'host_list';
  static const hostAdd = 'host_add';
  static const hostUpdate = 'host_update';
  static const hostTest = 'host_test';
  static const hostDiagnose = 'host_diagnose';
  static const settingsRead = 'settings_read';
  static const settingsUpdate = 'settings_update';
  static const deviceList = 'device_list';
  static const requestDevice = 'request_device';
}

/// Описания инструментов для модели. Пути — относительно workspace, если не абсолютные.
abstract final class ToolCatalog {
  const ToolCatalog._();
  static const _pathProp = {
    'type': 'string',
    'description': 'File or directory path on the host',
  };

  static final List<LlmToolSpec> specs = [
    const LlmToolSpec(
      name: ToolNames.hostInfo,
      description: 'Describe the host: OS, current user, working directory, shell. On a virtual host the text also lists the bash subset, rejected syntax, and that shell state does not survive run_command.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    const LlmToolSpec(
      name: ToolNames.listDir,
      description: 'List directory contents.',
      parameters: {
        'type': 'object',
        'properties': {'path': _pathProp},
        'required': ['path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.readFile,
      description:
          'Read a text file by lines. The result starts with the file size ("[file: N lines, M bytes]"), '
          'then numbered lines, then a footer. If the footer says "[more: continue with offset=K]", '
          'call again with offset=K. A line longer than the per-line limit is cut; the footer then says '
          '"continue with offset=K byte_offset=B" to read the rest of that line. '
          'Use grep first to find line numbers in large files.',
      parameters: {
        'type': 'object',
        'properties': {
          'path': _pathProp,
          'offset': {
            'type': 'integer',
            'description': '1-based line to start from (default 1)',
          },
          'limit': {
            'type': 'integer',
            'description': 'Max lines to return (default 200, max 1000)',
          },
          'byte_offset': {
            'type': 'integer',
            'description': 'Byte position inside line offset, from the footer, to continue a cut line (default 0)',
          },
        },
        'required': ['path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.grep,
      description:
          'Search for a regular expression recursively under a path (skips .git). '
          'Returns path:line:text, at most 300 lines; a footer says when results are cut.',
      parameters: {
        'type': 'object',
        'properties': {
          'pattern': {'type': 'string'},
          'path': _pathProp,
        },
        'required': ['pattern', 'path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.which,
      description:
          'Check whether an executable exists on the host and where it is.',
      parameters: {
        'type': 'object',
        'properties': {
          'name': {'type': 'string'},
        },
        'required': ['name'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.runCommand,
      description:
          'Run a shell command on the host. On a local or SSH host this is a real terminal (PTY): the user sees the output live and can type into it. '
          'Each call starts a fresh shell; cd and exports do not persist, so pass cwd or chain commands. '
          'On a virtual host there is no PTY. Each call starts a fresh bash subset (functions, if/while/for/select/case, [[ ]], (( )), arrays, traps). '
          'State does not survive the call, background=true is refused, and job control, shopt, exec, coproc and extglob fail before any command. '
          'Read-only commands run automatically; others need user approval. '
          'You cannot type input; a command that waits for input blocks until it times out, so use non-interactive flags (for example -y or --no-pager). '
          'Pager defaults PAGER=cat, GIT_PAGER=cat and CI=1 are exported unless already set. '
          'With stdin the command runs through a pipe without a PTY and receives the text as input. '
          'Privilege escalation (sudo, su, doas, pkexec, sudoedit) is forbidden. '
          'Also forbidden: wiping a filesystem root or system directory, writing a block device, and piping a download into a shell. '
          'Set background=true for long-running commands on a local or SSH host; '
          'you will be notified when they finish.',
      parameters: {
        'type': 'object',
        'properties': {
          'command': {'type': 'string'},
          'cwd': {
            'type': 'string',
            'description': 'Working directory (optional)',
          },
          'background': {'type': 'boolean'},
          'timeout': {
            'type': 'integer',
            'description': 'Timeout in seconds for this run; cannot exceed the configured limit',
          },
          'stdin': {
            'type': 'string',
            'description': 'Optional input sent to the command. With stdin the command runs through a pipe without a PTY',
          },
        },
        'required': ['command'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.writeFile,
      description: 'Create or overwrite a text file. Earlier content of this agent turn is kept in app storage for rollback. Requires approval in Ask mode.',
      parameters: {
        'type': 'object',
        'properties': {
          'path': _pathProp,
          'content': {'type': 'string'},
        },
        'required': ['path', 'content'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.editFile,
      description: 'Replace old_string with new_string in a text file. old_string must be unique unless replace_all is true.',
      parameters: {
        'type': 'object',
        'properties': {
          'path': _pathProp,
          'old_string': {'type': 'string'},
          'new_string': {'type': 'string'},
          'replace_all': {'type': 'boolean'},
        },
        'required': ['path', 'old_string', 'new_string'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.applyPatch,
      description:
          'Apply a unified diff to one text file. The patch must contain one or more @@ hunks '
          'with context, - and + lines. All hunks are validated against the current file and '
          'applied at once; on any mismatch the file is unchanged. Earlier content is kept for rollback.',
      parameters: {
        'type': 'object',
        'properties': {
          'path': _pathProp,
          'patch': {
            'type': 'string',
            'description': 'Unified diff for this path; file headers are optional, hunks are required',
          },
        },
        'required': ['path', 'patch'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.deleteFile,
      description:
          'Delete a regular file or symbolic link. Directories are refused. '
          'Text content is kept in app storage for rollback; binary content is not.',
      parameters: {
        'type': 'object',
        'properties': {'path': _pathProp},
        'required': ['path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.movePath,
      description:
          'Move or rename a file or directory. By default an existing target is refused; '
          'set overwrite=true to replace it. The move is not rolled back automatically.',
      parameters: {
        'type': 'object',
        'properties': {
          'from': _pathProp,
          'to': _pathProp,
          'overwrite': {'type': 'boolean'},
        },
        'required': ['from', 'to'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.copyPath,
      description:
          'Copy a regular file. By default an existing target is refused; set overwrite=true to replace it. '
          'Directory copy is not supported.',
      parameters: {
        'type': 'object',
        'properties': {
          'from': _pathProp,
          'to': _pathProp,
          'overwrite': {'type': 'boolean'},
        },
        'required': ['from', 'to'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.makeDir,
      description: 'Create a directory and any missing parents. Succeeds if the directory already exists.',
      parameters: {
        'type': 'object',
        'properties': {'path': _pathProp},
        'required': ['path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.statPath,
      description: 'Show whether a path is a file or directory and its modification time.',
      parameters: {
        'type': 'object',
        'properties': {'path': _pathProp},
        'required': ['path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.glob,
      description:
          'Find files by name pattern under a path (shell-style * and ?), not by contents. '
          'Returns one path per line. Use grep to search file contents.',
      parameters: {
        'type': 'object',
        'properties': {
          'pattern': {'type': 'string'},
          'path': _pathProp,
        },
        'required': ['pattern', 'path'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.setGoal,
      description: 'Record the current task goal in the session state.',
      parameters: {
        'type': 'object',
        'properties': {
          'goal': {'type': 'string'},
        },
        'required': ['goal'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.updatePlan,
      description: 'Replace the task plan. Each item has id, text and status (pending, doing, done).',
      parameters: {
        'type': 'object',
        'properties': {
          'items': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'id': {'type': 'string'},
                'text': {'type': 'string'},
                'status': {
                  'type': 'string',
                  'enum': ['pending', 'doing', 'done'],
                },
              },
              'required': ['id', 'text', 'status'],
            },
          },
        },
        'required': ['items'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.pinFact,
      description:
          'Pin a fact that must stay in context for the rest of the task.',
      parameters: {
        'type': 'object',
        'properties': {
          'text': {'type': 'string'},
        },
        'required': ['text'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.unpinFact,
      description: 'Remove a pinned fact by id.',
      parameters: {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
        },
        'required': ['id'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.listStateRevisions,
      description: 'List earlier session state revisions (id, status, goal).',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    const LlmToolSpec(
      name: ToolNames.getStateRevision,
      description: 'Get the full sealed state (goal, plan, pinned facts) of an earlier revision by id.',
      parameters: {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
        },
        'required': ['id'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.scheduleTask,
      description:
          'Schedule a message to this chat to be sent later, when the user asks to be '
          'reminded or to run something after a delay. The prompt is the full instruction '
          'the agent will receive at that time, so make it self-contained. Give either '
          'delay_seconds (relative, preferred for "in N minutes") or due_at (ISO-8601 local '
          'time). Each user message ends with "[sent at: ...]": compute an absolute due_at '
          'from that time, not from the current clock. '
          'Available only in a user chat: subagents report reminders to the parent instead.',
      parameters: {
        'type': 'object',
        'properties': {
          'prompt': {
            'type': 'string',
            'description': 'Full self-contained instruction for the future run, e.g. "Remind the user about the deploy at 18:00".',
          },
          'delay_seconds': {
            'type': 'integer',
            'description': 'Seconds from now until the task runs.',
          },
          'due_at': {
            'type': 'string',
            'description':
                'Absolute time in ISO-8601, e.g. 2026-11-20T18:00:00.',
          },
        },
        'required': ['prompt'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.listScheduledTasks,
      description:
          'List the scheduled tasks of this chat with their id, due time and status. '
          'Pending tasks are the ones that will still run.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    const LlmToolSpec(
      name: ToolNames.cancelScheduledTask,
      description: 'Cancel a pending scheduled task of this chat by id (see list_scheduled_tasks).',
      parameters: {
        'type': 'object',
        'properties': {
          'id': {'type': 'string'},
        },
        'required': ['id'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.chatHistorySearch,
      description:
          'Full-text search over earlier messages. scope=chat searches this chat, '
          'scope=project searches every chat in the current project, scope=all '
          'searches all chats. Use project scope when looking for a solution from '
          'another chat in the same project.',
      parameters: {
        'type': 'object',
        'properties': {
          'query': {'type': 'string'},
          'scope': {
            'type': 'string',
            'enum': ['chat', 'project', 'all'],
            'description': 'Default: chat.',
          },
        },
        'required': ['query'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.listRuns,
      description:
          'List tool runs of this chat: run id, status, tool, command and output availability. '
          'Use it before reading a long output or stopping a background command.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    const LlmToolSpec(
      name: ToolNames.readRunOutput,
      description:
          'Read long saved text in parts. Two sources: run_id reads the retained output '
          'of a tool run; attachment reads the text of a file attached to a message of '
          'this chat (optionally with message_id). Pass exactly one of them. '
          'Only the tail of a run output is kept, like terminal scrollback: output older '
          'than the retention limit is gone. Modes: tail (default) shows the most recent '
          'text; chunk reads a window at an exact character offset; grep searches lines '
          'and returns matches with context, line numbers and offsets. Use grep to find '
          'an error without reading a whole long log. Offsets are relative to the retained '
          'text. While a run is active only its live tail is available. A binary '
          'attachment has no text: it is sent to the model as a content part.',
      parameters: {
        'type': 'object',
        'properties': {
          'run_id': {
            'type': 'string',
            'description': 'Tool run id from list_runs or from the header of a tool result',
          },
          'attachment': {
            'type': 'string',
            'description': 'Name of a file attached to a message of this chat',
          },
          'message_id': {
            'type': 'string',
            'description':
                'Message id, when several attachments share the same name',
          },
          'mode': {
            'type': 'string',
            'enum': ['tail', 'chunk', 'grep'],
            'description':
                'Default: tail. chunk reads from offset, grep searches lines.',
          },
          'offset': {
            'type': 'integer',
            'description':
                'Character offset to start from for mode=chunk (default 0)',
          },
          'limit': {
            'type': 'integer',
            'description':
                'Maximum characters to return (default 8000, max 60000)',
          },
          'pattern': {
            'type': 'string',
            'description': 'Search pattern for mode=grep',
          },
          'regex': {
            'type': 'boolean',
            'description':
                'Treat pattern as a regular expression (default true); '
                'false searches literal text',
          },
          'ignore_case': {
            'type': 'boolean',
            'description': 'Case-insensitive search (default false)',
          },
          'context': {
            'type': 'integer',
            'description': 'Lines of context around each match (default 2)',
          },
          'max_matches': {
            'type': 'integer',
            'description':
                'Maximum matching lines to show (default 30, max 200)',
          },
          'match_offset': {
            'type': 'integer',
            'description': 'Skip this many matches for paging (default 0)',
          },
        },
        'required': <String>[],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.stopRun,
      description:
          'Stop a running command by run id. The run finishes as interrupted and the model '
          'sees the usual tool result.',
      parameters: {
        'type': 'object',
        'properties': {
          'run_id': {'type': 'string'},
        },
        'required': ['run_id'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.listSkills,
      description: 'List skills available in the workspace.',
      parameters: {'type': 'object', 'properties': <String, dynamic>{}},
    ),
    const LlmToolSpec(
      name: ToolNames.loadSkill,
      description: 'Load the full instructions of a skill by name.',
      parameters: {
        'type': 'object',
        'properties': {
          'name': {'type': 'string'},
        },
        'required': ['name'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.askUser,
      description: 'Ask the user a question and wait for the answer. Use only when you cannot proceed without it.',
      parameters: {
        'type': 'object',
        'properties': {
          'question': {'type': 'string'},
        },
        'required': ['question'],
      },
    ),
    const LlmToolSpec(
      name: ToolNames.finish,
      description: 'Call when the task is complete. Provide a short summary for the user.',
      parameters: {
        'type': 'object',
        'properties': {
          'summary': {'type': 'string'},
        },
        'required': ['summary'],
      },
    ),
  ];
}
