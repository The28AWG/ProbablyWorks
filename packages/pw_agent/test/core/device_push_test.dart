import 'package:pw_agent/agent/domain/device_push.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:test/test.dart';

void main() {
  group('DevicePushPolicy', () {
    test('all accepts every event', () {
      for (final kind in AgentNoticeKind.values) {
        expect(DevicePushPolicy.all.allows(kind), isTrue);
      }
    });

    test('off rejects every event', () {
      for (final kind in AgentNoticeKind.values) {
        expect(DevicePushPolicy.off.allows(kind), isFalse);
      }
    });

    test(
      'decisions keeps cards, failures and reminders but not completions',
      () {
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.approvalNeeded),
          isTrue,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.questionAsked),
          isTrue,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.turnFailed),
          isTrue,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.stepLimitReached),
          isTrue,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.snoozeDue),
          isTrue,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.turnFinished),
          isFalse,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.attentionDigest),
          isFalse,
        );
        expect(
          DevicePushPolicy.decisions.allows(AgentNoticeKind.backgroundFinished),
          isFalse,
        );
      },
    );

    test('unknown wire values are off', () {
      expect(DevicePushPolicy.parse('decisions'), DevicePushPolicy.decisions);
      expect(DevicePushPolicy.parse('all'), DevicePushPolicy.all);
      expect(DevicePushPolicy.parse('off'), DevicePushPolicy.off);
      expect(DevicePushPolicy.parse('everything'), DevicePushPolicy.off);
      expect(DevicePushPolicy.parse(null), DevicePushPolicy.off);
    });
  });

  group('DeviceQuietHours', () {
    test('handles a daytime window', () {
      const window = DeviceQuietHours(
        enabled: true,
        startMinutes: 9 * 60,
        endMinutes: 17 * 60,
      );

      expect(window.contains(DateTime.utc(2026, 11, 28, 8, 59)), isFalse);
      expect(window.contains(DateTime.utc(2026, 11, 28, 9)), isTrue);
      expect(window.contains(DateTime.utc(2026, 11, 28, 16, 59)), isTrue);
      expect(window.contains(DateTime.utc(2026, 11, 28, 17)), isFalse);
    });

    test('handles a window across midnight in local time', () {
      // 22:00–08:00 при UTC+3: тихо с 19:00 до 05:00 UTC.
      const window = DeviceQuietHours(
        enabled: true,
        startMinutes: 22 * 60,
        endMinutes: 8 * 60,
        utcOffsetMinutes: 3 * 60,
      );

      expect(window.contains(DateTime.utc(2026, 11, 28, 18, 59)), isFalse);
      expect(window.contains(DateTime.utc(2026, 11, 28, 19)), isTrue);
      expect(window.contains(DateTime.utc(2026, 11, 28, 23)), isTrue);
      expect(window.contains(DateTime.utc(2026, 11, 29, 4, 59)), isTrue);
      expect(window.contains(DateTime.utc(2026, 11, 29, 5)), isFalse);
    });

    test('equal bounds mean no quiet window', () {
      const window = DeviceQuietHours(
        enabled: true,
        startMinutes: 22 * 60,
        endMinutes: 22 * 60,
      );

      expect(window.contains(DateTime.utc(2026, 11, 28, 22)), isFalse);
    });

    test('disabled quiet hours never match', () {
      const window = DeviceQuietHours(startMinutes: 0, endMinutes: 1439);

      expect(window.contains(DateTime.utc(2026, 11, 28, 12)), isFalse);
    });

    test('validates ranges and offsets', () {
      expect(
        DeviceQuietHours.validate(
          startMinutes: 0,
          endMinutes: 1439,
          utcOffsetMinutes: -14 * 60,
        ),
        isNull,
      );
      expect(
        DeviceQuietHours.validate(
          startMinutes: -1,
          endMinutes: 0,
          utcOffsetMinutes: 0,
        ),
        'quiet_start_out_of_range',
      );
      expect(
        DeviceQuietHours.validate(
          startMinutes: 0,
          endMinutes: 1440,
          utcOffsetMinutes: 0,
        ),
        'quiet_end_out_of_range',
      );
      expect(
        DeviceQuietHours.validate(
          startMinutes: 0,
          endMinutes: 60,
          utcOffsetMinutes: 15 * 60,
        ),
        'quiet_offset_out_of_range',
      );
    });
  });

  group('DevicePushRegistration', () {
    test(
      'allows only active tokens inside the policy and outside quiet hours',
      () {
        final base = DevicePushRegistration(
          deviceId: 'phone',
          policy: DevicePushPolicy.decisions,
          quietHours: const DeviceQuietHours(
            enabled: true,
            startMinutes: 22 * 60,
            endMinutes: 8 * 60,
          ),
          hasToken: true,
        );

        expect(
          base.allows(
            AgentNoticeKind.approvalNeeded,
            DateTime.utc(2026, 11, 28, 12),
          ),
          isTrue,
        );
        expect(
          base.allows(
            AgentNoticeKind.turnFinished,
            DateTime.utc(2026, 11, 28, 12),
          ),
          isFalse,
        );
        expect(
          base.allows(
            AgentNoticeKind.approvalNeeded,
            DateTime.utc(2026, 11, 28, 23),
          ),
          isFalse,
        );
        expect(
          base
              .copyWith(hasToken: false)
              .allows(
                AgentNoticeKind.approvalNeeded,
                DateTime.utc(2026, 11, 28, 12),
              ),
          isFalse,
        );
        expect(base.copyWith(revokedAt: DateTime.utc(2026)).active, isFalse);
      },
    );

    test('validates opaque tokens without logging-friendly surprises', () {
      expect(DevicePushRegistration.validateToken('abc-123'), isNull);
      expect(
        DevicePushRegistration.validateToken('   '),
        'push_token_required',
      );
      expect(
        DevicePushRegistration.validateToken(
          'a' * (DevicePushRegistration.maxTokenLength + 1),
        ),
        'push_token_too_long',
      );
      expect(
        DevicePushRegistration.validateToken('abc\n123'),
        'push_token_has_control_characters',
      );
    });
  });
}
