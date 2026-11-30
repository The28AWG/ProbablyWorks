import 'package:auto_route/auto_route.dart';
import 'package:flutter/widgets.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/app/router/app_router.dart';

/// Короткий адрес `/monitor`: открывает доску первого удалённого профиля.
///
/// Так планшет можно один раз открыть на `/monitor` и сохранить в закладки,
/// не зная внутренний id профиля. Если удалённого профиля ещё нет, ведём на
/// подключение, как и стартовый экран web-клиента.
@RoutePage(deferredLoading: true)
class MonitorLaunchPage extends StatefulWidget {
  const MonitorLaunchPage({super.key});

  @override
  State<MonitorLaunchPage> createState() => _MonitorLaunchPageState();
}

class _MonitorLaunchPageState extends State<MonitorLaunchPage> {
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
      context.router.replace(MonitorRoute(profileId: remote.id));
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
