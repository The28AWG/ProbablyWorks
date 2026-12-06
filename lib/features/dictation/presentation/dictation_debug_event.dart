/// Одно событие отладочной ленты диктовки.
///
/// Живёт только в памяти экрана и не пишется в файловый журнал: текст
/// пользователя остаётся на устройстве, пока он сам не скопирует ленту.
library;

import 'package:equatable/equatable.dart';

/// Событие распознавания или обработки блока.
class DictationDebugEvent extends Equatable {
  const DictationDebugEvent({
    required this.at,
    required this.kind,
    required this.message,
  });

  final DateTime at;
  final String kind;
  final String message;

  /// Метка времени с миллисекундами: `12:34:56.789`.
  String get timeLabel {
    String two(int value) => value.toString().padLeft(2, '0');
    final local = at.toLocal();
    return '${two(local.hour)}:${two(local.minute)}:${two(local.second)}.'
        '${local.millisecond.toString().padLeft(3, '0')}';
  }

  /// Строка для панели и копирования.
  String get line => '$timeLabel $kind: $message';

  @override
  List<Object?> get props => [at, kind, message];
}
