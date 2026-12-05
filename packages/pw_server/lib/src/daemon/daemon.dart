import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:plugin_declarative_commands_core/declarative_commands_plugin.dart';
import 'package:plugin_declarative_http_core/declarative_http_plugin.dart';
import 'package:plugin_web_core/plugin_web_core.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/local_agent_api.dart';
import 'package:pw_agent/agent/api/local_chat_api.dart';
import 'package:pw_agent/agent/api/local_speech_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/mcp/mcp_service.dart';
import 'package:pw_agent/agent/plugins/plugin_registry.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/recovery/startup_recovery.dart';
import 'package:pw_agent/agent/schedule/task_scheduler.dart';
import 'package:pw_agent/agent/speech/speech_service.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/agent/undo/action_undo_service.dart';
import 'package:pw_agent/agent_di.dart';
import 'package:pw_agent/core/appearance/appearance_port.dart';
import 'package:pw_agent/core/config/app_paths.dart';
import 'package:pw_agent/core/config/local_daemon_info.dart';
import 'package:pw_agent/core/data/client_device_repository.dart';
import 'package:pw_agent/core/data/device_push_repository.dart';
import 'package:pw_agent/core/data/host_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/notify/push_service.dart';
import 'package:pw_agent/core/platform/external_url_opener.dart';
import 'package:pw_agent/core/security/file_permissions.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_agent/core/security/system_secret_store.dart';
import 'package:pw_agent/providers/ai/llamadart/local_models_service.dart';
import 'package:pw_agent/providers/ai/llamadart/local_storage.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_server.dart';
import 'package:pw_server/src/api/api_token.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/companion_upload.dart';
import 'package:pw_server/src/daemon/daemon_options.dart';
import 'package:pw_server/src/daemon/daemon_paths.dart';
import 'package:pw_server/src/daemon/noop_appearance.dart';
import 'package:pw_server/src/daemon/process_url_opener.dart';
import 'package:pw_server/src/daemon/push_app_notifier.dart';
import 'package:pw_server/src/web/static_web.dart';

/// Запускает headless-демон. Возвращает код выхода.
Future<int> runDaemon(List<String> args) async {
  final DaemonOptions options;
  try {
    options = DaemonOptions.fromArgs(args);
  } on FormatException catch (error) {
    stderr
      ..writeln(error.message)
      ..writeln(DaemonOptions.usage);
    return 2;
  }
  if (options.help) {
    stdout.writeln(DaemonOptions.usage);
    return 0;
  }

  final StaticWeb? web;
  try {
    web = options.webDir == null ? null : StaticWeb.open(options.webDir!);
  } on FormatException catch (error) {
    stderr.writeln(error.message);
    return 2;
  }

  final paths = await resolveDaemonPaths(explicit: options.dataDir);
  final lock = SingleInstanceLock(paths.lockFile);
  if (!lock.acquire()) {
    stderr.writeln(
      'Another ProbablyWorks instance already owns ${paths.support.path}',
    );
    return 1;
  }
  await AppLog.init(paths.logs.path);
  final secrets = createSystemSecretStore(
    support: paths.support,
    environment: Platform.environment,
  );
  final clientSessions = ClientSessionRegistry();
  getIt
    ..registerSingleton<AppPaths>(paths)
    ..registerSingleton<SecretStore>(secrets)
    ..registerSingleton<AppNotifier>(
      PushAppNotifier(
        () => getIt<PushService>(),
        clientSessions: clientSessions,
        // Реестры резолвятся лениво: они зависят от базы и хранилища
        // секретов, которые собираются после notifier. Реестр устройств нужен
        // ради сохранённого манифеста возможностей для адресного push.
        pushDevices: () => getIt<DevicePushRepository>(),
        clientDevices: () => getIt<ClientDeviceRepository>(),
        // Риск берётся из живой карточки, как и при серверном решении:
        // карточка с опасным действием не обещает кнопку approve
        // несопряжённому устройству.
        approvalRisk: (id) => getIt<LocalChatApi>().pendingApproval(id)?.risk,
        // Ленивая проверка: при регистрации notifier агент ещё не собран, а
        // уведомление всегда приходит уже после первого хода.
        isPaused: () => getIt<LocalChatApi>().isNotificationsPaused,
      ),
    )
    ..registerSingleton<AppearancePort>(const NoopAppearance())
    ..registerSingleton<ExternalUrlOpener>(const ProcessUrlOpener())
    ..registerSingleton<PluginRegistry>(
      PluginRegistry([
        const DeclarativeCommandsPlugin(),
        const DeclarativeHttpPlugin(),
        WebPlugin(),
      ]),
    )
    // Демон всегда использует Dart-менеджер: платформенных загрузчиков здесь нет.
    ..registerSingleton<LocalModelStorage>(
      LlamadartLocalStorage(
        cacheDirectory: paths.models.path,
        secrets: secrets,
      ),
    );
  await configureAgentDependencies();

  final settings = getIt<SettingsRepository>();
  await settings.preload();
  // Истёкшие окна undo не должны переживать перезапуск: мягко удалённый чат
  // физически очищается здесь, даже если окно с журналом больше не откроется.
  await getIt<ActionUndoService>().sweepExpired();
  await getIt<StartupRecovery>().run(
    closedText: 'The daemon was restarted while a run was active.',
  );
  await getIt<HostRepository>().ensureLocalHost(DateTime.now());
  final projects = getIt<ProjectLifecycleService>();
  await projects.repairOrphans();
  await projects.purgeExpired();
  await getIt<McpService>().start(configFile: paths.mcpConfig);
  // В daemon-процессе регистрируется локальная реализация, алиас AgentApi
  // создаёт только клиент. Поэтому берём конкретный тип, чтобы не зависеть
  // от клиентской регистрации.
  await getIt<LocalAgentApi>().resumeAfterRestart();
  // В headless-режиме клиент может больше не подключиться: задания должны
  // продолжиться при запуске демона, без первого GET /speech.
  await getIt<SpeechService>().start();
  await getIt<ModelCatalogService>().start();

  final tokens = ApiTokenStore(secrets);
  final token = options.rotateToken
      ? await tokens.rotate()
      : await tokens.ensure();
  // Токен bootstrap живёт только в файле с правами `0600`. Он не заменяет
  // API-токен, а доказывает, что запрос пришёл от приложения на машине
  // агента: через туннель или reverse proxy адрес запроса тоже локальный.
  final localBootstrapToken = ApiTokenStore.generateApiToken();
  final backend = getIt<LocalAgentApi>();
  final accessLog = ApiAccessLog(paths.logs);
  final server = ApiServer(
    backend,
    token,
    address: options.bind,
    port: options.port,
    chat: backend,
    dataApi: getIt<DataApi>(),
    hosts: getIt<HostsApi>(),
    projects: getIt<ProjectsApi>(),
    settingsApi: getIt<AgentSettingsApi>(),
    mcpApi: getIt<McpApi>(),
    pluginApi: getIt<PluginApi>(),
    securityAuditApi: getIt<SecurityAuditApi>(),
    pushApi: getIt<PushApi>(),
    speechApi: getIt<LocalSpeechApi>(),
    accessLog: accessLog,
    web: web,
    allowedOrigins: options.allowedOrigins.toSet(),
    clientSessions: clientSessions,
    // Тот же реестр, что видит инструмент `request_device` в агенте: запрос
    // создаётся моделью, а доставляется и подтверждается через сервер.
    deviceRequests: getIt<DeviceRequestService>(),
    clientDevices: getIt<ClientDeviceRepository>(),
    devicePush: getIt<DevicePushRepository>(),
    devicePushApi: getIt<DevicePushApi>(),
    // Сервисы агента уже публикуют изменения в этот bus, включая те, что
    // пришли из фоновых задач, а не из HTTP-маршрута.
    domainChanges: getIt<DomainChangeBus>(),
    // Загрузки с телефона переживают перезапуск демона: черновик ссылается
    // на файл по id, и после restart вложение не должно исчезнуть.
    companionUploadStore: FileCompanionUploadStore(
      Directory(p.join(paths.support.path, 'companion_uploads')),
    ),
    companionBaseUrl: options.companionUrl,
    localBootstrapToken: localBootstrapToken,
  );
  final port = await server.start();
  // Токен в файле нужен только как fallback: если keyring сработал, GUI
  // прочитает его оттуда.
  final tokenInFile = secrets.kind != SecretStoreKind.osKeychain;
  _writeDaemonInfo(
    paths.daemonInfo,
    LocalDaemonInfo(
      pid: pid,
      port: port,
      token: tokenInFile ? token : '',
      localToken: localBootstrapToken,
      startedAt: DateTime.now().toUtc(),
    ),
  );
  final scheduler = getIt<TaskScheduler>()..start();

  final address = options.bind?.address ?? InternetAddress.loopbackIPv4.address;
  stdout.writeln('ProbablyWorks daemon listening on http://$address:$port');
  if (web != null) stdout.writeln('Web UI: http://$address:$port/');
  if (!_isLoopback(options.bind)) {
    final exposed = web == null ? 'API is' : 'API and web UI are';
    stderr.writeln(
      'Warning: $exposed bound to $address. '
      'Use an SSH tunnel or a TLS proxy.',
    );
  }
  if (options.printToken) stdout.writeln('API token: $token');

  final shutdown = Completer<void>();
  final signals = <StreamSubscription<ProcessSignal>>[];
  void stop() {
    if (!shutdown.isCompleted) shutdown.complete();
  }

  signals.add(ProcessSignal.sigint.watch().listen((_) => stop()));
  try {
    signals.add(ProcessSignal.sigterm.watch().listen((_) => stop()));
  } on Object {
    // Windows не поддерживает SIGTERM.
  }

  await shutdown.future;
  for (final signal in signals) {
    await signal.cancel();
  }
  scheduler.stop();
  await server.stop();
  // Сервер не владеет реестром запросов: его создаёт DI для встроенного
  // агента. Останавливаем таймер явно, иначе periodic timer не даст процессу
  // завершиться после первого запроса к устройству.
  getIt<DeviceRequestService>().dispose();
  // Освобождаем нативные модели до закрытия БД и выхода процесса.
  if (getIt.isRegistered<LocalModelsService>()) {
    await getIt<LocalModelsService>().shutdown();
  }
  if (getIt.isRegistered<SpeechService>()) {
    await getIt<SpeechService>().shutdown();
  }
  if (paths.daemonInfo.existsSync()) paths.daemonInfo.deleteSync();
  await getIt<AppDatabase>().close();
  lock.release();
  return 0;
}

void _writeDaemonInfo(File file, LocalDaemonInfo info) {
  final temp = File('${file.path}.tmp');
  // ignore: cascade_invocations, права выставляются между записью и переименованием
  temp.writeAsStringSync(info.encode(), flush: true);
  FilePermissions.file(temp);
  temp.renameSync(file.path);
}

bool _isLoopback(InternetAddress? address) =>
    address == null || address.isLoopback;
