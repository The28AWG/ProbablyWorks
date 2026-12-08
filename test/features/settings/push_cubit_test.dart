import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/settings/presentation/bloc/push_cubit.dart';
import 'package:pw_agent/agent/api/push_api.dart';

/// API настроек push, у которого чтение можно придержать до закрытия кубита.
final class _FakePush implements PushApi {
  PushSettings settings = const PushSettings();

  /// Если задано, настройки отдаются только после завершения.
  Completer<void>? readGate;

  @override
  Future<PushSettings> pushSettings() async {
    await readGate?.future;
    return settings;
  }

  @override
  Future<void> savePush(
    PushSettings value, {
    String? token,
    bool clearToken = false,
    int? expectedRevision,
  }) async {
    settings = value.copyWith(
      hasToken: !clearToken && (token != null || settings.hasToken),
    );
  }

  @override
  Future<void> testPush() => Future<void>.value();
}

void main() {
  test('load publishes the profile settings', () async {
    final api = _FakePush()
      ..settings = const PushSettings(
        enabled: true,
        relayUrl: 'https://r.test',
      );
    final cubit = PushNotificationsCubit(api);

    await cubit.load();

    expect(cubit.state.loading, isFalse);
    expect(cubit.state.settings.relayUrl, 'https://r.test');
    await cubit.close();
  });

  test('closing during load does not emit after close', () async {
    final api = _FakePush();
    final gate = Completer<void>();
    api.readGate = gate;
    final cubit = PushNotificationsCubit(api);

    final loading = cubit.load();
    await cubit.close();
    gate.complete();

    await expectLater(loading, completes);
  });
}
