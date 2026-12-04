/// Список микрофонов без запроса разрешения.
///
/// На web `record` перечисляет устройства через `getUserMedia`, поэтому при
/// фоновом опросе нужен отдельный путь на `enumerateDevices()`. На остальных
/// платформах возвращается null: там `record.listInputDevices()` микрофон не
/// открывает.
library;

export 'microphone_devices_io.dart'
    if (dart.library.js_interop) 'microphone_devices_web.dart';
