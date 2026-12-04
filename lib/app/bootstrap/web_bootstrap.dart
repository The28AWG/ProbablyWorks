import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:plugin_api_ui/plugin_api_ui.dart';
import 'package:plugin_web/plugin_web.dart';
import 'package:probably_works/app/bootstrap/client_info.dart';
import 'package:probably_works/app/bootstrap/web_host_config.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/guards/api_key_guard.dart';
import 'package:probably_works/app/locale/locale_controller.dart';
import 'package:probably_works/app/profiles/local_agent_apis.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/shortcuts/keybinding_service.dart';
import 'package:probably_works/app/theme/theme_controller.dart';
import 'package:probably_works/core/notify/web_app_notifier.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:probably_works/core/security/secret_store_plugin.dart';
import 'package:probably_works/core/session/client_session_channel.dart';
import 'package:probably_works/core/session/client_session_store.dart';
import 'package:probably_works/core/session/page_close_listener.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/dictation/data/microphone_recorder.dart';
import 'package:probably_works/features/palette/domain/command_plugin_registry.dart';
import 'package:probably_works/features/workspace/presentation/bloc/sidebar_cubit.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Запуск web-клиента: только удалённые профили, без БД и локального агента.
///
/// [hosted] включает вариант, в котором страницу отдаёт сам сервер: адрес
/// подключения по умолчанию берётся из текущего origin. Для отдельного
/// статического хостинга остаётся прежний адрес локального демона.
Future<void> bootstrapWeb({bool hosted = false}) async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = SharedPreferencesClientSettings(SharedPreferencesAsync());
  final secrets = FlutterSecretStore(const FlutterSecureStorage());
  final local = LocalAgentApisProvider();
  final clientInfo = await loadClientInfo(settings: settings);
  final profiles = ProfileService(
    settings,
    secrets,
    local,
    clientInfo,
    const WebAppNotifier(),
    includeLocal: false,
    clientSessionStore: PlatformClientSessionStore(),
    clientSessionChannel: PlatformClientSessionChannel(),
  );
  final locale = LocaleController();
  final theme = ThemeController();
  final keybindings = KeybindingService(settings);
  final sidebarWidth = await SidebarCubit.loadWidth(settings);
  final microphoneRecorder = PlatformMicrophoneRecorder();
  final microphoneMonitor = MicrophoneMonitor(microphoneRecorder);

  getIt
    ..registerSingleton<ClientSettings>(settings)
    ..registerSingleton<ClientInfo>(clientInfo)
    ..registerSingleton<SecretStore>(secrets)
    ..registerSingleton<LocalAgentApisProvider>(local)
    ..registerSingleton<ProfileService>(profiles)
    ..registerSingleton<AppNotifier>(const WebAppNotifier())
    ..registerSingleton<WebHostConfig>(
      hosted ? WebHostConfig.hosted() : WebHostConfig.staticHosting(),
    )
    ..registerSingleton<ChatDraftStore>(ChatDraftStore.unbound())
    ..registerSingleton<LiveOutputBus>(LiveOutputBus())
    ..registerSingleton<StartupHosts>(const StartupHosts([]))
    ..registerSingleton<SidebarStartupWidth>(SidebarStartupWidth(sidebarWidth))
    ..registerSingleton<LocaleController>(locale)
    ..registerSingleton<ThemeController>(theme)
    ..registerSingleton<KeybindingService>(keybindings)
    ..registerSingleton<MicrophoneRecorder>(microphoneRecorder)
    ..registerSingleton<MicrophoneMonitor>(microphoneMonitor)
    ..registerSingleton<CommandPluginRegistry>(const CommandPluginRegistry([]))
    ..registerSingleton<PluginUiRegistry>(
      const PluginUiRegistry([WebPluginUi()]),
    );

  await profiles.load();
  listenForPageClose(profiles.markSessionsClosing);
  await keybindings.load();
  final language = await settings.read(ClientSettingsKeys.language);
  locale.apply(language);
  final themeMode = await settings.read(ClientSettingsKeys.themeMode);
  theme.apply(ThemeController.modeFrom(themeMode));

  final guard = ApiKeyGuard(profiles, local);
  getIt
    ..registerSingleton<ApiKeyGuard>(guard)
    ..registerSingleton<AppRouter>(AppRouter(apiKeyGuard: guard));
}
