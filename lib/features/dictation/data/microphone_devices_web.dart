/// Перечисление микрофонов в браузере без повторного `getUserMedia`.
library;

import 'dart:js_interop';

import 'package:probably_works/features/dictation/data/microphone_device.dart';
import 'package:web/web.dart' as web;

/// Читает устройства через `enumerateDevices()`.
///
/// После выдачи разрешения браузер отдаёт и подписи, а микрофон при этом не
/// открывается. Ошибку возвращаем как null, чтобы вызывающий код мог
/// воспользоваться обычным путём `record`.
Future<List<MicrophoneDevice>?> listInputDevicesWithoutPrompt() async {
  try {
    final mediaDevices = web.window.navigator.mediaDevices;
    final infos = await mediaDevices.enumerateDevices().toDart;
    return [
      for (final info in infos.toDart)
        if (info.kind == 'audioinput')
          MicrophoneDevice(id: info.deviceId, label: info.label),
    ];
  } on Object {
    return null;
  }
}
