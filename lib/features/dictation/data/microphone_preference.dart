/// Предпочтительный микрофон, выбранный пользователем.
///
/// Настройка клиентская и принадлежит устройству: у телефона и десктопа разные
/// входные устройства, поэтому один общий id на всех не подошёл бы. Метка
/// хранится рядом с id, чтобы в настройках было видно, какой микрофон выбран,
/// даже когда он отключён и отсутствует в текущем списке.
library;

import 'dart:convert';

import 'package:probably_works/features/dictation/data/microphone_device.dart';

/// Сохранённый выбор микрофона.
final class MicrophonePreference {
  const MicrophonePreference({required this.id, required this.label});

  factory MicrophonePreference.fromDevice(MicrophoneDevice device) =>
      MicrophonePreference(id: device.id, label: device.label);

  final String id;
  final String label;

  /// Разбирает значение настройки. Битое или пустое значение означает, что
  /// предпочтения нет: диктовка использует системное устройство по умолчанию.
  static MicrophonePreference? decode(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final value = jsonDecode(raw);
      if (value is! Map<String, Object?>) return null;
      final id = value['id'];
      final label = value['label'];
      if (id is! String || id.isEmpty || label is! String) return null;
      return MicrophonePreference(id: id, label: label);
    } on FormatException {
      return null;
    }
  }

  /// Сериализует выбор для клиентских настроек.
  String encode() => jsonEncode({'id': id, 'label': label});

  @override
  bool operator ==(Object other) =>
      other is MicrophonePreference && other.id == id && other.label == label;

  @override
  int get hashCode => Object.hash(id, label);
}
