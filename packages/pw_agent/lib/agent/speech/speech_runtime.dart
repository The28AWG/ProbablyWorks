/// Контракт изолированного распознавания: сервис передаёт один снимок
/// установки, а не независимо прочитанные манифест и пути.
library;

import 'dart:typed_data';

import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_recognizer_cache.dart';

/// Модель и её локальные файлы на момент принятия операции.
final class SpeechRuntimeModel {
  const SpeechRuntimeModel(this.manifest, this.paths, this.generation);

  final SpeechModelManifest manifest;
  final Map<SpeechAssetRole, String> paths;
  final int generation;

  /// Передаёт идентичность установки отдельным полем сообщения изоляту.
  SpeechInstallation get installation =>
      (id: manifest.id, revision: manifest.revision, generation: generation);
}

/// Исполняет нативные операции, не блокируя изолят API.
abstract interface class SpeechRuntime {
  /// Проверяет именно переданную установку, не используя кэш.
  Future<String> validate(SpeechRuntimeModel model);

  /// Открывает поток и удерживает распознаватель до его завершения или отмены.
  Future<SpeechStreamHandle> openStream(
    SpeechRuntimeModel model, {
    required int sampleRate,
  });

  /// Декодирует целый PCM16LE-буфер и возвращает текст.
  Future<String> transcribeOffline(
    SpeechRuntimeModel model, {
    required Uint8List pcm16,
    required int sampleRate,
  });

  /// Снимает модель с выдачи, не прерывая открытые потоки.
  void retire(String id);

  /// Завершает работу и освобождает нативные ресурсы.
  Future<void> close();
}
