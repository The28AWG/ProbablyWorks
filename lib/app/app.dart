import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/background/background_run_guard.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/exit/engine_shutdown.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/locale/locale_controller.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/profiles/profiles_cubit.dart';
import 'package:probably_works/app/router/app_router.dart';
import 'package:probably_works/app/theme/theme_controller.dart';
import 'package:probably_works/app/ui/deferred_route_placeholder.dart';
import 'package:probably_works/core/platform/app_platform.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:probably_works/core/storage/download_notifications.dart';
import 'package:probably_works/features/dictation/data/microphone_monitor.dart';
import 'package:probably_works/features/hosts/presentation/widgets/host_key_prompter_stub.dart'
    if (dart.library.io) 'package:probably_works/features/hosts/presentation/widgets/host_key_prompter.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';

class ProbablyWorksApp extends StatefulWidget {
  const ProbablyWorksApp({super.key});

  @override
  State<ProbablyWorksApp> createState() => _ProbablyWorksAppState();
}

class _ProbablyWorksAppState extends State<ProbablyWorksApp> {
  final _router = getIt<AppRouter>();
  final _locale = getIt<LocaleController>();
  final _theme = getIt<ThemeController>();
  final _drafts = getIt<ChatDraftStore>();
  late final AppLifecycleListener _lifecycle;
  BackgroundRunGuard? _runGuard;
  StreamSubscription<MicrophoneState>? _microphoneSub;

  @override
  void initState() {
    super.initState();
    // Android: сервис на время ходов. iOS: ходы останавливаются при сворачивании.
    // В web локального агента нет: сервис и остановка ходов не нужны.
    if (!AppPlatform.current.isWeb) {
      _runGuard = BackgroundRunGuard(getIt<AgentApi>(), _locale)..start();
    }
    if (AppPlatform.current.isMobile) {
      _configureDownloadNotifications();
      _locale.addListener(_configureDownloadNotifications);
    }
    if (getIt.isRegistered<MicrophoneMonitor>()) {
      final monitor = getIt<MicrophoneMonitor>();
      _microphoneSub = monitor.changes.listen(_onMicrophone);
      unawaited(monitor.start());
    }
    // Черновики пишутся в БД с задержкой: при сворачивании и выходе из приложения сохраняем их сразу.
    _lifecycle = AppLifecycleListener(
      onInactive: _saveDrafts,
      onHide: () {
        _saveDrafts();
        if (_runGuard case final guard?) unawaited(guard.onHidden());
      },
      onDetach: _saveDrafts,
      onExitRequested: () async {
        await _drafts.flush();
        // Linux и macOS требуют освободить нативные модели до выхода:
        // иначе ggml завершает процесс аварийно. В режиме клиента демона
        // агентских зависимостей в этом процессе нет.
        await shutdownLocalEngine();
        return AppExitResponse.exit;
      },
    );
  }

  @override
  void dispose() {
    if (AppPlatform.current.isMobile) {
      _locale.removeListener(_configureDownloadNotifications);
    }
    unawaited(_microphoneSub?.cancel());
    _runGuard?.dispose();
    _lifecycle.dispose();
    super.dispose();
  }

  /// Микрофон — часть интерфейса устройства: без него агент не должен
  /// предлагать голосовые действия на других экранах.
  void _onMicrophone(MicrophoneState state) {
    if (!getIt.isRegistered<ProfileService>() ||
        !getIt.isRegistered<ClientInfo>()) {
      return;
    }
    final base = getIt<ClientInfo>().capabilities;
    getIt<ProfileService>().updateDeviceCapabilities(
      base.copyWith(voice: state.available),
    );
  }

  void _configureDownloadNotifications() {
    DownloadNotifications.configure(
      lookupAppLocalizations(resolveAppLocale(_locale.value?.languageCode)),
    );
  }

  void _saveDrafts() => unawaited(_drafts.flush());

  @override
  Widget build(BuildContext context) => BlocProvider<ProfilesCubit>(
    create: (_) => ProfilesCubit(getIt<ProfileService>()),
    child: ValueListenableBuilder<ThemeMode>(
      valueListenable: _theme,
      builder: (context, themeMode, _) => ValueListenableBuilder<Locale?>(
        valueListenable: _locale,
        builder: (context, locale, _) => MaterialApp.router(
          title: 'ProbablyWorks',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: themeMode,
          locale: locale,
          supportedLocales: LocaleController.supported,
          localizationsDelegates: appLocalizationsDelegates,
          routerConfig: _router.config(
            deepLinkTransformer: normalizeAppDeepLink,
            placeholder: (_) => const DeferredRoutePlaceholder(),
          ),
          builder: (context, child) => HostKeyPrompter(
            navigatorKey: _router.navigatorKey,
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
    ),
  );
}
