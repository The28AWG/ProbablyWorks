/// Модели и события локальной диктовки.
///
/// Словарь общий для агента, headless-сервера и клиента: сервер скачивает
/// модель и распознаёт звук, клиент только записывает и показывает результат.
library;

import 'package:equatable/equatable.dart';

/// Как работает модель распознавания.
enum SpeechModelKind {
  /// Потоковая модель: принимает куски звука и отдаёт промежуточный текст.
  streaming,

  /// Офлайн-модель: расшифровывает запись целиком.
  offline,
}

/// Состояние одной модели на хосте агента.
class SpeechModelInfo extends Equatable {
  const SpeechModelInfo({
    required this.id,
    required this.title,
    required this.kind,
    required this.languages,
    required this.sizeBytes,
    this.installed = false,
    this.installing = false,
    this.receivedBytes = 0,
    this.error,
  });

  final String id;
  final String title;
  final SpeechModelKind kind;

  /// Языки модели в BCP-47-подобной записи: `ru`, `en`, `multi`.
  final List<String> languages;

  final int sizeBytes;
  final bool installed;
  final bool installing;
  final int receivedBytes;

  /// Ошибка последней установки. null — ошибки нет.
  final String? error;

  /// Доля установки от 0 до 1. null — модель не устанавливается.
  double? get progress {
    if (!installing || sizeBytes <= 0) return null;
    return (receivedBytes / sizeBytes).clamp(0, 1).toDouble();
  }

  @override
  List<Object?> get props => [
    id,
    title,
    kind,
    languages,
    sizeBytes,
    installed,
    installing,
    receivedBytes,
    error,
  ];
}

/// Каталог моделей и выбранная модель на хосте агента.
class SpeechCatalog extends Equatable {
  const SpeechCatalog({
    this.supported = true,
    this.selectedId,
    this.models = const [],
    this.error,
  });

  /// Умеет ли хост запускать sherpa-onnx. false — платформа без нативного
  /// рантайма или он не загрузился.
  final bool supported;

  final String? selectedId;
  final List<SpeechModelInfo> models;

  /// Ошибка чтения каталога, не связанная с конкретной моделью.
  final String? error;

  SpeechModelInfo? get selected {
    final id = selectedId;
    if (id == null) return null;
    for (final model in models) {
      if (model.id == id) return model;
    }
    return null;
  }

  SpeechModelInfo? model(String id) {
    for (final model in models) {
      if (model.id == id) return model;
    }
    return null;
  }

  /// Первая готовая потоковая модель: она нужна для быстрой диктовки.
  SpeechModelInfo? get firstInstalledStreaming {
    for (final model in models) {
      if (model.installed && model.kind == SpeechModelKind.streaming) {
        return model;
      }
    }
    return null;
  }

  @override
  List<Object?> get props => [supported, selectedId, models, error];
}

/// Событие потокового распознавания.
enum SpeechStreamEventType {
  /// Промежуточная гипотеза, текст может измениться.
  partial,

  /// Итоговый текст после остановки записи.
  finalText,

  /// Ошибка распознавания; поток закрывается.
  error,
}

/// Событие, которое сервер присылает клиенту во время диктовки.
class SpeechStreamEvent extends Equatable {
  const SpeechStreamEvent.partial(this.text)
    : type = SpeechStreamEventType.partial,
      error = null;

  const SpeechStreamEvent.finalText(this.text)
    : type = SpeechStreamEventType.finalText,
      error = null;

  const SpeechStreamEvent.error(String this.error)
    : type = SpeechStreamEventType.error,
      text = '';

  final SpeechStreamEventType type;
  final String text;
  final String? error;

  @override
  List<Object?> get props => [type, text, error];
}

/// Ошибка распознавания с кодом для HTTP-слоя.
///
/// `model_missing` — модель не скачана, `streaming_model_required` — для
/// потока выбрана офлайн-модель, `unsupported` — на хосте нет рантайма,
/// `transcription_failed` — модель не смогла обработать звук.
final class SpeechException implements Exception {
  const SpeechException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}
