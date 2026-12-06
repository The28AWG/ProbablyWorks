/// Короткий адрес `/voice`: открывает пульт первого удалённого профиля.
///
/// Так телефон можно один раз открыть на `/voice` и сохранить в закладки,
/// не зная внутренний id профиля. Если удалённого агента ещё нет, ведём на
/// подключение, как стартовый экран web-клиента.
library;

import 'package:auto_route/auto_route.dart';
import 'package:flutter/widgets.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';

/// Перенаправляет `/voice` на первый удалённый профиль.
@RoutePage(deferredLoading: true)
class VoiceLaunchPage extends StatefulWidget {
  const VoiceLaunchPage({super.key});

  @override
  State<VoiceLaunchPage> createState() => _VoiceLaunchPageState();
}

class _VoiceLaunchPageState extends State<VoiceLaunchPage> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final remote = getIt<ProfileService>().profiles
          .where((profile) => !profile.isLocal)
          .firstOrNull;
      if (remote == null) {
        context.router.replace(const WebConnectRoute());
        return;
      }
      context.router.replace(VoiceRemoteRoute(profileId: remote.id));
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
