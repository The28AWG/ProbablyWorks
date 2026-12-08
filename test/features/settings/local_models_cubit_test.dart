import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/settings/presentation/bloc/local_models_cubit.dart';
import 'package:pw_agent/providers/ai/local_models.dart';
import 'package:pw_agent/providers/ai/model_runtime.dart';

/// Источник моделей, у которого перечитывание можно придержать.
final class _FakeSource implements LocalModelsSource {
  /// Если задано, `refresh` завершается только после него.
  Completer<void>? refreshGate;

  @override
  LocalModelsState get state => const LocalModelsState();

  @override
  Stream<LocalModelsState> watch() => Stream.value(const LocalModelsState());

  @override
  Future<void> refresh() async => refreshGate?.future;

  @override
  Future<String> startInstall(String source, {String? name, String? sha256}) =>
      Future<String>.value('id');

  @override
  Future<void> cancelInstall(String id) => Future<void>.value();

  @override
  Future<String> importPath(String path, {String? name}) =>
      Future<String>.value('id');

  @override
  Future<void> delete(String id) => Future<void>.value();

  @override
  Future<void> updateSettings(String id, LocalModelSettings settings) =>
      Future<void>.value();

  @override
  Future<void> clearCache() => Future<void>.value();

  @override
  Future<void> saveAutoUnload(int minutes) => Future<void>.value();
}

final class _FakeRuntime implements ModelRuntimeSource {
  @override
  ModelRuntimeState get runtime => const ModelRuntimeState();

  @override
  Stream<ModelRuntimeState> watchRuntime() =>
      Stream.value(const ModelRuntimeState());

  @override
  Future<void> refreshRuntime() => Future<void>.value();

  @override
  Future<void> loadModel(String modelId) => Future<void>.value();

  @override
  Future<void> unloadModel(String modelId) => Future<void>.value();
}

void main() {
  test('load ends the loading flag once the files are read', () async {
    final cubit = LocalModelsCubit(_FakeSource(), _FakeRuntime());

    await cubit.load();

    expect(cubit.state.loading, isFalse);
    await cubit.close();
  });

  test('closing during load does not emit after close', () async {
    final source = _FakeSource();
    final gate = Completer<void>();
    source.refreshGate = gate;
    final cubit = LocalModelsCubit(source, _FakeRuntime());

    final loading = cubit.load();
    await cubit.close();
    gate.complete();

    await expectLater(loading, completes);
  });
}
