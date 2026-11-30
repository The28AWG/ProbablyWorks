import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:test/test.dart';

void main() {
  group('DeviceCapabilities', () {
    test('absent manifest keeps the legacy behaviour', () {
      const DeviceCapabilities? none = null;

      expect(none.supportsDiffView, isTrue);
      expect(none.supportsApprovalActions, isTrue);
      expect(none.supportsTerminal, isTrue);
      expect(none.payloadLimit, 0);
      expect(DeviceCapabilities.fromJson(null), isNull);
      expect(DeviceCapabilities.fromEncoded(''), isNull);
    });

    test('an explicit manifest reads only declared capabilities', () {
      final capabilities = DeviceCapabilities.fromJson({
        'diffView': true,
        'approvalActions': true,
        'maxPayload': 4096,
      });

      expect(capabilities, isNotNull);
      expect(capabilities!.diffView, isTrue);
      expect(capabilities.approvalActions, isTrue);
      expect(capabilities.terminal, isFalse);
      expect(capabilities.camera, isFalse);
      expect(capabilities.workspace, isFalse);
      expect(capabilities.maxPayload, 4096);
    });

    test('workspace is a separate capability from chat handoff', () {
      final capabilities = DeviceCapabilities.fromJson({
        'handoff': true,
        'workspace': true,
      });

      expect(capabilities, isNotNull);
      expect(capabilities!.supportsHandoff, isTrue);
      expect(capabilities.supportsWorkspace, isTrue);
      expect(
        DeviceCapabilities.fromJson({'handoff': true})!.supportsWorkspace,
        isFalse,
      );
    });

    test('unknown values do not widen capabilities', () {
      final capabilities = DeviceCapabilities.fromJson({
        'diffView': 'yes',
        'terminal': 1,
        'approvalActions': null,
        'maxPayload': double.infinity,
      });

      expect(capabilities, isNotNull);
      expect(capabilities!.diffView, isFalse);
      expect(capabilities.terminal, isFalse);
      expect(capabilities.approvalActions, isFalse);
      expect(capabilities.maxPayload, 0);
    });

    test('maxPayload is clamped to a sane range', () {
      expect(DeviceCapabilities.fromJson({'maxPayload': -1})!.maxPayload, 0);
      expect(
        DeviceCapabilities.fromJson({'maxPayload': 1 << 30})!.maxPayload,
        1 << 20,
      );
    });

    test('platform manifests fit the push transport limit', () {
      expect(DeviceCapabilities.mobile.maxPayload, 4 * 1024);
      expect(DeviceCapabilities.web.maxPayload, 4 * 1024);
    });

    test('encode round-trips and survives corrupted storage', () {
      const source = DeviceCapabilities(
        diffView: true,
        approvalActions: true,
        maxPayload: 2048,
      );

      expect(DeviceCapabilities.fromEncoded(source.encode()), source);
      expect(DeviceCapabilities.fromEncoded('{broken'), isNull);
    });

    test(
      'live sessions merge boolean capabilities and keep the strictest limit',
      () {
        final merged = DeviceCapabilities.combine([
          const DeviceCapabilities(diffView: true, maxPayload: 4096),
          const DeviceCapabilities(approvalActions: true, maxPayload: 2048),
          null,
          const DeviceCapabilities(terminal: true),
        ]);

        expect(merged, isNotNull);
        expect(merged!.diffView, isTrue);
        expect(merged.approvalActions, isTrue);
        expect(merged.terminal, isTrue);
        // Ноль — предел не заявлен и не должен победить положительный.
        expect(merged.maxPayload, 2048);
      },
    );

    test('combining only unknown manifests keeps the legacy behaviour', () {
      expect(DeviceCapabilities.combine(const []), isNull);
      expect(DeviceCapabilities.combine(const [null, null]), isNull);
    });

    test('equality groups equal manifests together', () {
      const a = DeviceCapabilities(diffView: true, approvalActions: true);
      const b = DeviceCapabilities(diffView: true, approvalActions: true);
      const c = DeviceCapabilities(diffView: true);

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });
}
