import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/undo_snack_bar_host.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/action_undo.dart';

void main() {
  testWidgets('shows undo for the newest action and calls the journal', (
    tester,
  ) async {
    final api = _FakeUndoAgent();
    api.actions.add(
      ActionUndo(
        id: 'u1',
        kind: ActionUndoKind.chatDelete,
        targetId: 'c1',
        title: 'Test chat',
        createdAt: DateTime.utc(2026, 11, 30, 12),
        expiresAt: DateTime.utc(2026, 11, 30, 12, 0, 30),
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: UndoSnackBarHost(api: api, child: const SizedBox()),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Chat “Test chat” deleted'), findsOneWidget);
    expect(find.text('Undo'), findsOneWidget);

    // Вызываем действие напрямую: координаты плавающей плашки зависят от
    // тестовой поверхности, а проверить нужно связку с журналом.
    tester.widget<SnackBarAction>(find.byType(SnackBarAction)).onPressed();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(api.undone, ['u1']);
    await api.dispose();
  });
}

/// Агент без транспорта: проверяется только плашка и вызов журнала.
final class _FakeUndoAgent implements AgentApi, UndoApi {
  final _changes = StreamController<List<ActionUndo>>.broadcast();
  final actions = <ActionUndo>[];
  final undone = <String>[];

  @override
  bool get supportsUndo => true;

  @override
  Stream<List<ActionUndo>> get undoChanges => _changes.stream;

  @override
  Future<List<ActionUndo>> pendingUndoActions() async =>
      List<ActionUndo>.of(actions);

  @override
  Future<void> undoAction(String id, {ActionOrigin? origin}) async {
    undone.add(id);
    actions.removeWhere((action) => action.id == id);
    _changes.add(List<ActionUndo>.of(actions));
  }

  Future<void> dispose() => _changes.close();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
