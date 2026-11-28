import 'package:pw_server/pw_server.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  late DevicePairingService service;

  setUp(() {
    now = DateTime.utc(2026, 11, 28, 12);
    service = DevicePairingService(
      ttl: const Duration(minutes: 5),
      now: () => now,
      codeGenerator: () => 'ABCDE-FGHJK',
      idGenerator: () => 'pair-1',
    );
  });

  test('a code is claimed once and bound to the device', () {
    final grant = service.start();
    expect(grant.code, 'ABCDE-FGHJK');
    expect(grant.expiresAt, now.add(const Duration(minutes: 5)));

    final claim = service.claim('abcde-fghjk', 'install-1');
    expect(claim?.deviceId, 'install-1');
    expect(service.claim('ABCDE-FGHJK', 'install-1'), isNull);
  });

  test('spaces and case do not matter, unknown codes are rejected', () {
    service.start();
    expect(service.claim(' ABCDE FGHJK ', 'install-1'), isNotNull);
    expect(service.claim('ABCDE-FGHJX', 'install-1'), isNull);
    expect(service.claim('', 'install-1'), isNull);
    expect(service.claim('ABCDE-FGHJK', '  '), isNull);
  });

  test('an expired code cannot be claimed', () {
    service.start();
    now = now.add(const Duration(minutes: 6));
    expect(service.claim('ABCDE-FGHJK', 'install-1'), isNull);
    expect(service.active(), isEmpty);
  });

  test('cancelling a window invalidates its code', () {
    final grant = service.start();
    expect(service.cancel(grant.id), isTrue);
    expect(service.cancel(grant.id), isFalse);
    expect(service.claim(grant.code, 'install-1'), isNull);
  });

  test('a found window is not consumed until it is claimed', () {
    final grant = service.start();
    expect(service.find('abcde-fghjk')?.id, grant.id);
    // Поиск не гасит окно: сбой записи устройства не должен сжигать код.
    expect(service.claim(grant.code, 'install-1'), isNotNull);
    expect(service.find(grant.code), isNull);
  });

  test('active windows are capped, oldest goes first', () {
    final limited = DevicePairingService(
      maxActive: 2,
      now: () => now,
      codeGenerator: _SequenceCodes().next,
      idGenerator: _SequenceIds().next,
    );
    final first = limited.start();
    now = now.add(const Duration(seconds: 1));
    final second = limited.start();
    now = now.add(const Duration(seconds: 1));
    final third = limited.start();

    expect(limited.active().map((grant) => grant.id), [third.id, second.id]);
    expect(limited.claim(first.code, 'install-1'), isNull);
    expect(limited.claim(second.code, 'install-2'), isNotNull);
  });

  test('normalization keeps only the pairing alphabet', () {
    expect(DevicePairingService.normalizeCode('ab-12 3!'), 'AB23');
    expect(DevicePairingService.hashPairingCode('Ab-Cd'), hasLength(64));
  });
}

class _SequenceCodes {
  var _index = 0;

  String next() {
    _index++;
    return 'ABCDE-FGHJ${String.fromCharCode(_index + 64)}';
  }
}

class _SequenceIds {
  var _index = 0;

  String next() => 'pair-${++_index}';
}
