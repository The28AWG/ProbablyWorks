/// Локальный адаптер [SpeechApi] поверх [SpeechService].
library;

import 'dart:typed_data';

import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_service.dart';

/// Реализация API без HTTP: ею пользуются встроенный агент и сервер демона.
@lazySingleton
final class LocalSpeechApi implements SpeechApi {
  LocalSpeechApi(this._service);

  final SpeechService _service;

  @override
  Future<SpeechCatalog> speechCatalog() => _service.catalog();

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) =>
      _service.inspectRepository(repo);

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) =>
      _service.saveManifest(manifest);

  @override
  Future<void> installSpeechModel(String id) => _service.startDownload(id);

  @override
  Future<void> validateSpeechModel(String id) => _service.validate(id);

  @override
  Future<void> cancelSpeechModelInstall(String id) =>
      _service.cancelDownload(id);

  @override
  Future<void> removeSpeechModel(String id) => _service.remove(id);

  @override
  Future<void> selectSpeechModel(String id) => _service.select(id);

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) => _service.transcribe(
    modelId: modelId,
    pcm16: pcm16,
    sampleRate: sampleRate,
  );

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) => _service.openStream(modelId, sampleRate: sampleRate);
}
