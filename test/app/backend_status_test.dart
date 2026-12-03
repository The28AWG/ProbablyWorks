import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/backend/backend_status.dart';
import 'package:pw_agent/agent/api/agent_api.dart';

/// Агент, которому нужен только статус: остальное хосту не требуется.
final class _StatusApi implements AgentApi {
  _StatusApi(this._status);

  AgentStatus _status;
  final _changes = StreamController<AgentStatus>.broadcast();

  @override
  AgentStatus get status => _status;

  @override
  Stream<AgentStatus> get statusChanges => _changes.stream;

  void emit(AgentStatus status) {
    _status = status;
    _changes.add(status);
  }

  Future<void> dispose() => _changes.close();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not available in this test');
}

void main() {
  testWidgets('one host updates every shared status builder', (tester) async {
    final api = _StatusApi(AgentStatus.online);
    addTearDown(api.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: BackendStatusHost(
          api: api,
          child: BackendStatusBuilder(
            builder: (context, status) => Text(status.name),
          ),
        ),
      ),
    );

    expect(find.text('online'), findsOneWidget);

    api.emit(AgentStatus.offline);
    await tester.pump();

    expect(find.text('offline'), findsOneWidget);
  });
}
