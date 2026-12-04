/// Нативная ветка перечисления микрофонов.
library;

import 'package:probably_works/features/dictation/data/microphone_device.dart';

/// На нативных платформах `record.listInputDevices()` не открывает микрофон,
/// поэтому отдельный путь не нужен.
Future<List<MicrophoneDevice>?> listInputDevicesWithoutPrompt() async => null;
