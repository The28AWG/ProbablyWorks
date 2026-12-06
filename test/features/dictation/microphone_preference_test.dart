/// Разбор сохранённого предпочтения микрофона.
///
/// Значение приходит из клиентских настроек и может быть испорчено старой
/// версией, ручной правкой или неудачной записью. Такие данные не должны
/// ломать запуск диктовки: битое значение означает системное устройство.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/dictation/data/microphone_device.dart';
import 'package:probably_works/features/dictation/data/microphone_preference.dart';

void main() {
  test('encode and decode round-trip the device', () {
    const device = MicrophoneDevice(id: 'usb', label: 'USB microphone');
    final preference = MicrophonePreference.fromDevice(device);

    final restored = MicrophonePreference.decode(preference.encode());

    expect(restored, preference);
    expect(restored?.id, 'usb');
    expect(restored?.label, 'USB microphone');
  });

  test('missing or empty value means the system default', () {
    expect(MicrophonePreference.decode(null), isNull);
    expect(MicrophonePreference.decode(''), isNull);
  });

  test('malformed or unexpected JSON is ignored', () {
    expect(MicrophonePreference.decode('not json'), isNull);
    expect(MicrophonePreference.decode('[]'), isNull);
    expect(MicrophonePreference.decode('"usb"'), isNull);
    expect(MicrophonePreference.decode('{"id":"usb"}'), isNull);
  });

  test('empty id or non-string fields are rejected', () {
    expect(MicrophonePreference.decode('{"id":"","label":"USB"}'), isNull);
    expect(MicrophonePreference.decode('{"id":1,"label":"USB"}'), isNull);
    expect(MicrophonePreference.decode('{"id":"usb","label":1}'), isNull);
  });

  test('an empty label is still a valid preference', () {
    final preference = MicrophonePreference.decode('{"id":"usb","label":""}');

    expect(preference, const MicrophonePreference(id: 'usb', label: ''));
  });
}
