import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:test/test.dart';

void main() {
  test('round-trips a user action origin', () {
    final origin = ActionOrigin(
      actor: ActionActor.user,
      sessionFingerprint: 'abc123',
      deviceKey: 'install-1',
      clientId: 'install-1',
      deviceName: 'Work Mac',
      at: DateTime.utc(2026, 11, 30, 14, 32),
    );

    final parsed = ActionOrigin.fromJson(origin.toJson());

    expect(parsed, origin);
    expect(parsed!.actor, ActionActor.user);
    expect(parsed.at, DateTime.utc(2026, 11, 30, 14, 32));
  });

  test('omits empty fields and tolerates an older payload', () {
    final json = const ActionOrigin(actor: ActionActor.system).toJson();
    expect(json.keys, ['actor']);

    expect(ActionOrigin.fromJson(null), isNull);
    final old = ActionOrigin.fromJson({'deviceName': 'Phone'})!;
    expect(old.actor, ActionActor.user);
    expect(old.deviceName, 'Phone');
    expect(old.at, isNull);
  });

  test('uses explicit agent and system actors', () {
    expect(ActionOrigin.fromJson({'actor': 'agent'})!.actor, ActionActor.agent);
    expect(
      ActionOrigin.fromJson({'actor': 'system'})!.actor,
      ActionActor.system,
    );
    expect(
      ActionOrigin.fromJson({'actor': 'unknown'})!.actor,
      ActionActor.user,
    );
  });
}
