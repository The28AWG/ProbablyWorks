import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:pw_agent/agent/domain/project.dart';
import 'package:pw_agent/core/db/tables.dart';
import 'package:pw_agent/core/util/home_path.dart';
import 'package:pw_agent/core/util/redactor.dart';
import 'package:pw_agent/core/util/workspace_path.dart';
import 'package:uuid/uuid.dart';

part 'app_database.g.dart';

/// Единая SQLite-база приложения (drift). Миграции — через [schemaVersion].
@DriftDatabase(
  tables: [
    Hosts,
    Chats,
    ChatReadStates,
    ChatAttentionStates,
    ChatAttentionSnoozes,
    NotificationPauses,
    Messages,
    ToolRuns,
    SessionRevisions,
    KvSettings,
    SavedModels,
    VirtualFsNodes,
    Projects,
    ProjectSkills,
    ProjectMemories,
    PolicyProfiles,
    McpServers,
    ScheduledTasks,
    LocalModels,
    LocalModelDownloads,
    ClientDevices,
    DeviceTrustConfigs,
    DevicePushRegistrations,
    ActionJournalEntries,
    TurnCheckpoints,
    TurnToolIntents,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase(super.e);

  static const currentSchemaVersion = 43;

  static const _uuid = Uuid();

  @override
  int get schemaVersion => currentSchemaVersion;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    beforeOpen: (_) async {
      await customStatement('PRAGMA foreign_keys = ON');
    },
    onCreate: (m) async {
      await m.createAll();
      await _createSearchIndex();
      await _createScheduledTasksIndex();
      await _createActionJournalIndex();
      await _createToolRunsStatusIndex();
      await _createTurnToolIntentsIndex();
    },
    onUpgrade: (m, from, to) async {
      // v2: таймаут подключения и результат последней проверки Host.
      if (from < 2) {
        await m.addColumn(hosts, hosts.connectTimeoutSeconds);
        await m.addColumn(hosts, hosts.lastCheckAt);
        await m.addColumn(hosts, hosts.lastLatencyMs);
        await m.addColumn(hosts, hosts.lastCheckError);
      }
      // v3 создавал кеш всего каталога моделей; v4 его убирает и хранит только выбранные модели.
      if (from < 4) {
        await customStatement('DROP TABLE IF EXISTS llm_models');
        await m.createTable(savedModels);
      }
      // v5: черновик поля ввода хранится в записи чата.
      if (from < 5) {
        await m.addColumn(chats, chats.draft);
        await m.addColumn(chats, chats.draftAttachments);
      }
      // v6: входные модальности выбранных моделей (вложения-файлы). Таблица из v2–v3 создаётся сразу с колонкой.
      if (from >= 4 && from < 6) {
        await m.addColumn(savedModels, savedModels.inputModalities);
      }
      // Версия 7: файлы виртуального Host. Индекс по родителю создаётся отдельно: createTable его не делает.
      if (from < 7) {
        await m.createTable(virtualFsNodes);
        await m.createIndex(virtualFsNodesParent);
      }
      // Версия 8: /tmp больше не хранится. Диапазон по ключу, как листинг: «/tmp/» … «/tmp0».
      if (from < 8) {
        await customStatement(
          "DELETE FROM virtual_fs_nodes WHERE path = '/tmp' "
          "OR (path >= '/tmp/' AND path < '/tmp0')",
        );
      }
      // Версия 9: связь запуска с вызовом модели и текст карточки подтверждения.
      // Без них после перезапуска нельзя снова показать ту же карточку.
      if (from < 9) {
        await m.addColumn(toolRuns, toolRuns.toolCallId);
        await m.addColumn(toolRuns, toolRuns.pendingCard);
      }
      // Версия 10: проекты. Чат всегда принадлежит проекту; у проекта свои skills и профиль политики.
      if (from < 10) {
        await m.createTable(policyProfiles);
        await m.createTable(projects);
        await m.createTable(projectSkills);
        await m.addColumn(chats, chats.projectId);
        await m.createIndex(projectsHostKey);
        await m.createIndex(chatsProject);
        await _backfillProjects();
      }
      // Версия 11: чаты без явной папки больше не делят домашний проект.
      // Факты такого проекта остаются в архиве до обычной недели удаления.
      if (from < 11) await _detachImplicitHomeProjects();
      // Версия 12: неотправленная правка сообщения хранится рядом с черновиком поля ввода.
      if (from < 12) await m.addColumn(chats, chats.messageEdits);
      // Версия 13: настройки подключения MCP-серверов.
      if (from < 13) await m.createTable(mcpServers);
      // Версия 14: скрытые чаты субагентов и их связь с root-чатом.
      if (from < 14) {
        await m.addColumn(chats, chats.kind);
        await m.addColumn(chats, chats.parentChatId);
        await m.addColumn(chats, chats.rootChatId);
        await m.addColumn(chats, chats.depth);
      }
      // Версия 15: отложенные задачи демона.
      if (from < 15) {
        await m.createTable(scheduledTasks);
        await _createScheduledTasksIndex();
      }
      // Версия 16: версия черновика для синхронизации между клиентами.
      if (from < 16) await m.addColumn(chats, chats.draftRevision);
      // Версия 17: вместо списка фактов — одно саммари проекта. Старые факты
      // сворачиваются в него один раз, после чего таблица фактов удаляется.
      if (from < 17) {
        await m.createTable(projectMemories);
        await _migrateFactsToMemory();
      }
      // Версия 18: FTS-индекс создавался только для новых баз. На апгрейде
      // пересобираем его целиком, чтобы старые сообщения тоже находились.
      if (from < 18) await _rebuildSearchIndex();
      // Версия 19: уровень рассуждений чата и возможности reasoning выбранных
      // моделей. Старые чаты наследуют настройку по умолчанию.
      if (from < 19) {
        // В тестовых и очень старых базах таблиц может не быть: миграция
        // должна доходить до конца, а не падать на отсутствующей таблице.
        if (await _hasTable('chats')) {
          await m.addColumn(chats, chats.reasoning);
        }
        // До v4 таблицы saved_models нет: её создаёт блок v4 уже с текущей
        // схемой, включая reasoning_json. Повторно колонку не добавляем.
        if (from >= 4 && await _hasTable('saved_models')) {
          await m.addColumn(savedModels, savedModels.reasoningJson);
        }
      }
      // Версия 20: файлы локальных моделей (llamadart) и их параметры.
      // Таблица не зависит от провайдера: файлами можно управлять, даже
      // когда провайдер выключен.
      if (from < 20) {
        await m.createTable(localModels);
        await m.createIndex(localModelsSource);
      }
      // Версия 21: активные скачивания локальных моделей. Нужны, чтобы
      // продолжить загрузку после перезапуска процесса.
      if (from < 21) await m.createTable(localModelDownloads);
      // Версия 22: результат инструмента отделён от состояния вызова.
      // Старый failed с ненулевым кодом — это результат команды, а не сбой
      // вызова: переносим такие строки в done + result_error.
      if (from < 22 && await _hasTable('tool_runs')) {
        await m.addColumn(toolRuns, toolRuns.resultError);
        await customStatement(
          "UPDATE tool_runs SET status = 'done', result_error = 1 "
          "WHERE status = 'failed' AND exit_code IS NOT NULL "
          'AND exit_code != 0',
        );
      }
      // Версия 23: упоминания файлов в черновике. В тексте остаётся basename,
      // а полный путь и диапазон живут в JSON, чтобы не угадывать файл заново.
      if (from < 23 && await _hasTable('chats')) {
        await m.addColumn(chats, chats.draftMentions);
      }
      // Версия 24: отдельная версия правок сообщений. Раньше она делила
      // счётчик с черновиком и давала ложные конфликты.
      if (from < 24 && await _hasTable('chats')) {
        await m.addColumn(chats, chats.messageEditsRevision);
      }
      // Версия 25: ревизия метаданных чата для точечного PATCH.
      if (from < 25 && await _hasTable('chats')) {
        await m.addColumn(chats, chats.revision);
      }
      // Версия 26: идентификатор отправки для идемпотентного повтора.
      // Уникальность — в пределах чата: один и тот же id в разных чатах
      // обозначает разные действия. Индекс допускает много NULL: события и
      // старые записи идентификатора не имеют.
      if (from < 26 && await _hasTable('messages')) {
        await m.addColumn(messages, messages.clientMessageId);
        await m.createIndex(messagesChatClientMessageId);
      }
      // Версия 27: ревизии редактируемых общих сущностей. Две формы одного
      // хоста, проекта или MCP-сервера не должны молча затирать друг друга.
      // Таблицы, созданные более поздними блоками этой же миграции, уже
      // содержат колонку: добавляем её только там, где её действительно нет.
      if (from < 27) {
        if (await _hasTable('hosts') &&
            !await _hasColumn('hosts', 'revision')) {
          await m.addColumn(hosts, hosts.revision);
        }
        if (await _hasTable('projects') &&
            !await _hasColumn('projects', 'revision')) {
          await m.addColumn(projects, projects.revision);
        }
        if (await _hasTable('mcp_servers') &&
            !await _hasColumn('mcp_servers', 'revision')) {
          await m.addColumn(mcpServers, mcpServers.revision);
        }
      }
      // Версия 28: курсор прочтения и unread. Отдельная таблица, чтобы полное
      // сохранение чата не сбрасывало прогресс чтения. Существующие чаты при
      // обновлении считаются прочитанными до последнего сообщения: иначе весь
      // список после запуска выглядел бы непрочитанным.
      if (from < 28) {
        await m.createTable(chatReadStates);
        await _backfillChatReadStates();
      }
      // Версия 29: проблемное завершение хода, которое ждёт пользователя.
      // Отдельная таблица, чтобы перезапуск приложения не терял лимит шагов
      // или ошибку, а полное сохранение чата их не стирало.
      if (from < 29) await m.createTable(chatAttentionStates);
      // Версия 30: отложенное напоминание о чате. Отдельная таблица, чтобы
      // сохранение чата не сбрасывало срок, а «напомнить позже» не меняло
      // `updatedAt` и порядок списка.
      if (from < 30) await m.createTable(chatAttentionSnoozes);
      // Версия 31: общая пауза уведомлений. Одна строка на агента, чтобы срок
      // был один на все устройства и переживал перезапуск.
      if (from < 31) await m.createTable(notificationPauses);
      // Версия 32: реестр устройств. Сессии остаются runtime-состоянием, а
      // имя и последняя активность устройства должны переживать перезапуск.
      if (from < 32) await m.createTable(clientDevices);
      // Версия 33: push-политики устройств. Токен хранится в SecretStore, а
      // здесь — предпочтения и ревизия, чтобы адресность переживала restart.
      if (from < 33) await m.createTable(devicePushRegistrations);
      // Версия 34: манифест возможностей устройства. Нужен адресному push,
      // когда у устройства нет живой сессии. Таблица, созданная этим же
      // проходом для базы < 32, уже содержит колонку — проверяем перед ALTER.
      if (from < 34 &&
          await _hasTable('client_devices') &&
          !await _hasColumn('client_devices', 'capabilities')) {
        await m.addColumn(clientDevices, clientDevices.capabilities);
      }
      // Версия 35: сопряжение и доверие устройств. Устройство получает
      // собственный секрет (в базе — только хеш), а общая настройка решает,
      // требовать ли доверенное устройство при рукопожатии. Таблица,
      // созданная этим же проходом для базы < 32, уже содержит колонки.
      if (from < 35) {
        if (await _hasTable('client_devices')) {
          if (!await _hasColumn('client_devices', 'trusted')) {
            await m.addColumn(clientDevices, clientDevices.trusted);
          }
          if (!await _hasColumn('client_devices', 'trusted_at')) {
            await m.addColumn(clientDevices, clientDevices.trustedAt);
          }
          if (!await _hasColumn('client_devices', 'credential_hash')) {
            await m.addColumn(clientDevices, clientDevices.credentialHash);
          }
          if (!await _hasColumn('client_devices', 'trust_generation')) {
            await m.addColumn(clientDevices, clientDevices.trustGeneration);
          }
        }
        if (!await _hasTable('device_trust_configs')) {
          await m.createTable(deviceTrustConfigs);
        }
      }
      // Версия 36: одноразовый ключ восстановления. Если все доверенные
      // устройства потеряны, он один раз выключает требование сопряжения,
      // а в базе хранится только хеш.
      if (from < 36 &&
          await _hasTable('device_trust_configs') &&
          !await _hasColumn('device_trust_configs', 'recovery_hash')) {
        await m.addColumn(deviceTrustConfigs, deviceTrustConfigs.recoveryHash);
      }
      // Версия 37: боковая ветка хранит сообщение, от которого её начали.
      // Нужна только новому виду чата; старые строки остаются без значения.
      if (from < 37 &&
          await _hasTable('chats') &&
          !await _hasColumn('chats', 'origin_message_id')) {
        await m.addColumn(chats, chats.originMessageId);
      }
      // Версия 38: короткое окно undo. Чат получает мягкое удаление, а журнал
      // действий хранит снимок для отмены удаления, очереди и настроек.
      // Таблица создаётся до индекса; колонка проверяется отдельно, потому что
      // chats мог появиться в этом же проходе с уже готовой схемой.
      if (from < 38) {
        if (await _hasTable('chats') &&
            !await _hasColumn('chats', 'deleted_at')) {
          await m.addColumn(chats, chats.deletedAt);
        }
        if (!await _hasTable('action_journal_entries')) {
          await m.createTable(actionJournalEntries);
        }
        await _createActionJournalIndex();
      }
      // Версия 39: индекс по статусу запусков инструментов. Пульт агента
      // выбирает активные запуски на каждое событие; без индекса это полный
      // проход по всей истории `tool_runs`. Очень старые тестовые базы могут
      // не иметь таблицы, тогда индексу нечего индексировать.
      if (from < 39 && await _hasTable('tool_runs')) {
        await _createToolRunsStatusIndex();
      }
      // Версия 40: ревизия манифеста возможностей устройства. Клиент меняет
      // возможности без нового рукопожатия, а запоздавший запрос не должен
      // вернуть отозванную камеру или кнопки подтверждения.
      if (from < 40 &&
          await _hasTable('client_devices') &&
          !await _hasColumn('client_devices', 'capabilities_revision')) {
        await m.addColumn(clientDevices, clientDevices.capabilitiesRevision);
      }
      // Версия 41: серверная политика подтверждений устройства. Ключ
      // сопряжения больше не означает право на опасные действия, поэтому у
      // политики отдельная колонка и ревизия. Обновление не отнимает право
      // молча: сопряжённое устройство получает `destructive`, как и раньше, а
      // несопряжённое — `safe`, то есть прежнюю возможность подтверждать
      // обычные записи. `none` остаётся устройствам, которые появятся после
      // миграции и ещё не сопряжены.
      if (from < 41 && await _hasTable('client_devices')) {
        if (!await _hasColumn('client_devices', 'approval_policy')) {
          await m.addColumn(clientDevices, clientDevices.approvalPolicy);
        }
        if (!await _hasColumn('client_devices', 'approval_policy_revision')) {
          await m.addColumn(
            clientDevices,
            clientDevices.approvalPolicyRevision,
          );
        }
        await customStatement(
          "UPDATE client_devices SET approval_policy = 'destructive', "
          'approval_policy_revision = 1 WHERE trusted = 1',
        );
        await customStatement(
          "UPDATE client_devices SET approval_policy = 'safe', "
          'approval_policy_revision = 1 WHERE trusted = 0',
        );
      }
      // Версия 42: durable turn. Чекпоинт хода и журнал намерений
      // инструментов переживают падение демона. Ход после старта не
      // запускается сам: он превращается в предложение «продолжить».
      if (from < 42) {
        await m.createTable(turnCheckpoints);
        await m.createTable(turnToolIntents);
        await _createTurnToolIntentsIndex();
      }
      // Версия 43: CRDT-состояние текста черновика. Текст в `draft` остаётся
      // материализованным, поэтому старые базы и клиенты продолжают читать
      // его без изменений. Новые строки получают пустое состояние.
      if (from < 43 && await _hasTable('chats')) {
        if (!await _hasColumn('chats', 'draft_crdt')) {
          await m.addColumn(chats, chats.draftCrdt);
        }
        if (!await _hasColumn('chats', 'draft_crdt_revision')) {
          await m.addColumn(chats, chats.draftCrdtRevision);
        }
      }
    },
  );

  /// Заполняет курсоры прочтения для чатов, существовавших до v28.
  ///
  /// `last_message_seq` и `last_read_seq` ставятся на максимум уже записанных
  /// сообщений, поэтому обновление не приносит ложных непрочитанных. Новые
  /// сообщения после миграции считаются как обычно.
  Future<void> _backfillChatReadStates() async {
    final hasChats = await _hasTable('chats');
    final hasMessages = await _hasTable('messages');
    if (!hasChats || !hasMessages) return;
    await customStatement(
      'INSERT INTO chat_read_states '
      '(chat_id, last_message_seq, last_read_seq, unread_count, read_revision) '
      'SELECT c.id, COALESCE(MAX(m.seq), 0), COALESCE(MAX(m.seq), 0), 0, 0 '
      'FROM chats c LEFT JOIN messages m ON m.chat_id = c.id '
      'GROUP BY c.id',
    );
  }

  /// Есть ли таблица в базе. Нужно миграциям, которые трогают таблицы,
  /// отсутствующие в очень старых или тестовых базах.
  Future<bool> _hasTable(String name) async => (await customSelect(
    "SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?",
    variables: [Variable.withString(name)],
  ).get()).isNotEmpty;

  /// Есть ли колонка в таблице. Нужно миграциям, которые могут встретить
  /// таблицу, уже созданную текущей схемой в том же проходе.
  Future<bool> _hasColumn(String table, String column) async =>
      (await customSelect(
        'SELECT name FROM pragma_table_info(?) WHERE name = ?',
        variables: [Variable.withString(table), Variable.withString(column)],
      ).get()).isNotEmpty;

  /// Индекс по сроку журнала действий.
  ///
  /// createTable не создаёт индекс из аннотации таблицы, поэтому новые базы и
  /// миграция вызывают его явно. Индекс нужен очистке истёкших записей.
  Future<void> _createActionJournalIndex() async {
    await customStatement(
      'CREATE INDEX IF NOT EXISTS action_journal_expires '
      'ON action_journal_entries (expires_at)',
    );
  }

  /// Индекс журнала намерений по ходу. Нужен восстановлению: оно читает
  /// только вызовы незавершённого хода, а не всю историю инструментов.
  Future<void> _createTurnToolIntentsIndex() => customStatement(
    'CREATE INDEX IF NOT EXISTS turn_tool_intents_turn '
    'ON turn_tool_intents (chat_id, turn_id)',
  );

  /// Индекс по статусу запусков инструментов.
  ///
  /// Пульт агента пересобирается на события ходов и выбирает активные запуски
  /// по статусу. `createTable` не создаёт индекс из аннотации [ToolRuns],
  /// поэтому новые базы и миграция вызывают его явно.
  Future<void> _createToolRunsStatusIndex() => customStatement(
    'CREATE INDEX IF NOT EXISTS tool_runs_status ON tool_runs(status)',
  );

  /// Пересоздаёт FTS-индекс из сохранённых сообщений.
  ///
  /// Индекс не участвует во внешних ключах и раньше не создавался в onUpgrade,
  /// поэтому в старых базах он мог отсутствовать или быть неполным. Полная
  /// пересборка убирает и осиротевшие строки удалённых чатов.
  Future<void> _rebuildSearchIndex() async {
    await _createSearchIndex();
    // В очень старых тестовых базах таблицы сообщений может не быть:
    // пустой индекс всё равно создаётся, пересобирать нечего.
    final hasMessages = (await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'messages'",
    ).get()).isNotEmpty;
    if (!hasMessages) return;
    await customStatement('DELETE FROM message_search');
    final rows = await customSelect('SELECT id, chat_id, payload FROM messages')
        .get();
    for (final row in rows) {
      final text = _messageText(row.read<String>('payload'));
      if (text == null || text.trim().isEmpty) continue;
      await customStatement(
        'INSERT INTO message_search(message_id, chat_id, body) VALUES (?, ?, ?)',
        [row.read<String>('id'), row.read<String>('chat_id'), text],
      );
    }
  }

  /// Текст сообщения из JSON payload. Битый payload индексом не считается.
  String? _messageText(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map && decoded['text'] is String) {
        return decoded['text'] as String;
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  /// Сворачивает факты из схем v10–v16 в начальное саммари проекта.
  ///
  /// Таблица могла не появиться (обновление с v9 сразу на v17): тогда делать нечего.
  /// Слишком длинный текст обрезается по пределу саммари, чтобы миграция не создала
  /// память, которую не примет memory-цикл.
  Future<void> _migrateFactsToMemory() async {
    final hasFacts = (await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'project_facts'",
    ).get()).isNotEmpty;
    if (!hasFacts) return;
    final rows = await customSelect(
      'SELECT project_id, content FROM project_facts ORDER BY project_id, created_at',
    ).get();
    final byProject = <String, List<String>>{};
    for (final row in rows) {
      final content = Redactor.redact(row.read<String>('content').trim());
      if (content.isEmpty) continue;
      byProject
          .putIfAbsent(row.read<String>('project_id'), () => [])
          .add(content);
    }
    final now = DateTime.now();
    for (final entry in byProject.entries) {
      final buffer = StringBuffer();
      for (final content in entry.value) {
        final line = '- $content';
        if (buffer.length + line.length + 1 > ProjectMemory.maxSummaryChars) {
          buffer.write('\n- …[further legacy facts omitted]');
          break;
        }
        if (buffer.isNotEmpty) buffer.write('\n');
        buffer.write(line);
      }
      await customStatement(
        'INSERT OR REPLACE INTO project_memories '
        '(project_id, summary, updated_at) VALUES (?, ?, ?)',
        [entry.key, buffer.toString(), now.millisecondsSinceEpoch ~/ 1000],
      );
    }
    await customStatement('DROP TABLE IF EXISTS project_facts');
  }

  /// Создаёт проекты для чатов, которые появились до v10, и проставляет им `project_id`.
  ///
  /// Пути приводятся к лексической форме: `~` на удалённом хосте раскрывается при первом
  /// подключении, а до него остаётся стабильным ключом. Доверие к папке из kv-настроек
  /// переносится в `projects.trust_agents_md`.
  Future<void> _backfillProjects() async {
    // В очень старых тестовых базах таблицы hosts может не быть: тогда папка хоста
    // по умолчанию неизвестна и берётся `~`. В рабочей базе hosts есть всегда.
    final hasHosts = (await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'hosts'",
    ).get()).isNotEmpty;
    final rows = await customSelect(
      hasHosts
          ? 'SELECT c.id AS chat_id, c.host_id AS host_id, c.workspace AS workspace, '
                'h.default_workspace AS default_workspace, h.os_family AS os_family '
                'FROM chats c LEFT JOIN hosts h ON h.id = c.host_id'
          : 'SELECT id AS chat_id, host_id, workspace, '
                'NULL AS default_workspace, NULL AS os_family FROM chats',
    ).get();
    final ids = <String, String>{};
    final now = DateTime.now();
    for (final row in rows) {
      final hostId = row.read<String>('host_id');
      final workspace =
          row.read<String?>('workspace') ??
          row.read<String?>('default_workspace') ??
          '~';
      final windows = row.read<String?>('os_family') == 'windows';
      final key = normalizeWorkspacePath(workspace, windows: windows);
      final mapKey = '$hostId\u0000$key';
      var projectId = ids[mapKey];
      if (projectId == null) {
        projectId = _uuid.v4();
        ids[mapKey] = projectId;
        await customStatement(
          'INSERT INTO projects (id, host_id, name, workspace, workspace_key, '
          'trust_agents_md, skills_initialized, created_at, updated_at) '
          'VALUES (?, ?, ?, ?, ?, 0, 0, ?, ?)',
          [
            projectId,
            hostId,
            projectNameFor(workspace),
            workspace,
            key,
            now.millisecondsSinceEpoch ~/ 1000,
            now.millisecondsSinceEpoch ~/ 1000,
          ],
        );
      }
      await customStatement(
        'UPDATE chats SET project_id = ?, workspace = ? WHERE id = ?',
        [projectId, workspace, row.read<String>('chat_id')],
      );
    }
    // Старое доверие к папке относилось к AGENTS.md: skills в проекте получают его отдельно.
    final hasSettings = (await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' "
      "AND name = 'kv_settings'",
    ).get()).isNotEmpty;
    if (!hasSettings) return;
    final trusts = await customSelect(
      "SELECT key FROM kv_settings WHERE key LIKE 'trust:%'",
    ).get();
    for (final row in trusts) {
      final raw = row.read<String>('key').replaceFirst('trust:', '');
      final split = raw.indexOf(':');
      if (split <= 0) continue;
      final segments = raw.split(':');
      if (segments.length < 2) continue;
      final hostId = segments.first;
      final workspace = segments.sublist(1).join(':');
      await customStatement(
        'UPDATE projects SET trust_agents_md = 1 '
        'WHERE host_id = ? AND workspace = ?',
        [hostId, workspace],
      );
    }
  }

  /// Отвязывает чаты, которым папку подставил неявный дом.
  ///
  /// Папка хоста по умолчанию остаётся проектом: её задал пользователь. `~` и
  /// домашний каталог этой машины — нет, если хост свою папку не задаёт. Чат,
  /// который сознательно работает в доме, выбирает эту папку снова или ставит
  /// её папкой хоста: архивный проект с памятью ещё неделю можно открыть.
  Future<void> _detachImplicitHomeProjects() async {
    final hasHosts = (await customSelect(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'hosts'",
    ).get()).isNotEmpty;
    final home = expandHomePath('~');
    final rows = await customSelect(
      hasHosts
          ? 'SELECT c.id AS chat_id, c.project_id AS project_id, '
                'c.workspace AS workspace, h.default_workspace AS default_workspace '
                'FROM chats c LEFT JOIN hosts h ON h.id = c.host_id'
          : 'SELECT id AS chat_id, project_id, workspace, '
                'NULL AS default_workspace FROM chats',
    ).get();
    final touched = <String>{};
    for (final row in rows) {
      final configured = row.read<String?>('default_workspace')?.trim();
      if (configured != null && configured.isNotEmpty) continue;
      if (!_implicitHomeWorkspace(row.read<String?>('workspace'), home)) {
        continue;
      }
      final projectId = row.read<String?>('project_id');
      if (projectId != null) touched.add(projectId);
      await (update(
        chats,
      )..where((table) => table.id.equals(row.read<String>('chat_id')))).write(
        const ChatsCompanion(projectId: Value(null), workspace: Value(null)),
      );
    }
    final now = DateTime.now();
    for (final projectId in touched) {
      final count = chats.id.count();
      final row =
          await (selectOnly(chats)
                ..addColumns([count])
                ..where(chats.projectId.equals(projectId)))
              .getSingle();
      if ((row.read(count) ?? 0) > 0) continue;
      final project = await (select(
        projects,
      )..where((table) => table.id.equals(projectId))).getSingleOrNull();
      if (project == null || project.archivedAt != null) continue;
      await (update(projects)..where((table) => table.id.equals(projectId)))
          .write(ProjectsCompanion(archivedAt: Value(now)));
    }
  }

  /// Пустая папка, `~` и раскрытый дом этой машины. Хвостовой разделитель не считается другой папкой.
  bool _implicitHomeWorkspace(String? workspace, String home) {
    final value = _trimTrailingSlash(workspace);
    if (value == null || value == '~') return true;
    final expanded = _trimTrailingSlash(home);
    return expanded != null && expanded != '~' && value == expanded;
  }

  String? _trimTrailingSlash(String? path) {
    final value = path?.trim();
    if (value == null || value.isEmpty) return null;
    if (value.length > 1 && (value.endsWith('/') || value.endsWith(r'\'))) {
      return value.replaceFirst(RegExp(r'[/\\]$'), '');
    }
    return value;
  }

  /// FTS5-индекс для chat_history_search. Тело сообщения пишется вручную
  /// в той же транзакции, что и само сообщение.
  Future<void> _createScheduledTasksIndex() => customStatement(
    'CREATE INDEX IF NOT EXISTS scheduled_tasks_due '
    'ON scheduled_tasks(status, due_at)',
  );

  Future<void> _createSearchIndex() => customStatement(
    'CREATE VIRTUAL TABLE IF NOT EXISTS message_search USING fts5('
    'message_id UNINDEXED, chat_id UNINDEXED, body)',
  );
}
