/// Встроенные модели sherpa-onnx.
///
/// Это рекомендуемые presets, а не единственный способ добавить модель.
/// Каждый preset — обычный манифест, который можно скачать, проверить и при
/// желании заменить своим. Ссылки закреплены на commit Hugging Face: файлы не
/// поменяются под пользователем.
library;

import 'package:pw_agent/agent/domain/speech.dart';

const _ruRepo =
    'csukuangfj/sherpa-onnx-streaming-zipformer-small-ru-vosk-int8-2025-08-16';
const _ruRevision = '31fa603e4f31279c6e1f7600fed13dc4312663ab';
const _enRepo = 'csukuangfj/sherpa-onnx-streaming-zipformer-en-2023-06-26';
const _enRevision = '672fbf1b30579d6585301139bb363f42a0ad4a24';
const _whisperRepo = 'csukuangfj/sherpa-onnx-whisper-tiny';
const _whisperRevision = '65176e2deb88badc814a94058666cadccc29b61c';

/// Модели в порядке показа. Первая потоковая русская — выбор по умолчанию.
const speechModelCatalog = <SpeechModelManifest>[
  SpeechModelManifest(
    id: 'vosk-ru-streaming',
    title: 'Vosk Small Russian (streaming)',
    family: SpeechModelFamily.onlineTransducer,
    modelType: 'zipformer2',
    languages: ['ru'],
    sourceRepo: _ruRepo,
    revision: _ruRevision,
    assets: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        path: 'encoder.int8.onnx',
        sizeBytes: 26214060,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        path: 'decoder.onnx',
        sizeBytes: 2093080,
      ),
      SpeechAsset(
        role: SpeechAssetRole.joiner,
        path: 'joiner.int8.onnx',
        sizeBytes: 259417,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        path: 'tokens.txt',
        sizeBytes: 6388,
      ),
    ],
  ),
  SpeechModelManifest(
    id: 'zipformer-en-streaming',
    title: 'Zipformer English (streaming)',
    family: SpeechModelFamily.onlineTransducer,
    modelType: 'zipformer2',
    languages: ['en'],
    sourceRepo: _enRepo,
    revision: _enRevision,
    assets: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        path: 'encoder-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 71082637,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        path: 'decoder-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 1307236,
      ),
      SpeechAsset(
        role: SpeechAssetRole.joiner,
        path: 'joiner-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 259335,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        path: 'tokens.txt',
        sizeBytes: 5048,
      ),
    ],
  ),
  SpeechModelManifest(
    id: 'whisper-tiny',
    title: 'Whisper Tiny (multilingual, offline)',
    family: SpeechModelFamily.offlineWhisper,
    modelType: 'whisper',
    languages: ['ru', 'en'],
    sourceRepo: _whisperRepo,
    revision: _whisperRevision,
    assets: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        path: 'tiny-encoder.int8.onnx',
        sizeBytes: 12937772,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        path: 'tiny-decoder.int8.onnx',
        sizeBytes: 89855401,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        path: 'tiny-tokens.txt',
        sizeBytes: 816730,
      ),
    ],
  ),
];

/// Модель по умолчанию.
const defaultSpeechModelId = 'vosk-ru-streaming';

/// Старые установки сохраняли веса английского пресета под короткими именами.
/// Соответствие применимо только к тем же файлам того же закреплённого commit.
String? legacySpeechAssetName(SpeechModelManifest manifest, SpeechAsset asset) {
  if (manifest.id != 'zipformer-en-streaming' ||
      manifest.sourceRepo != _enRepo ||
      manifest.revision != _enRevision) {
    return null;
  }
  final preset = speechModelById(manifest.id);
  if (preset.assetFor(asset.role) != asset) return null;
  return switch (asset.role) {
    SpeechAssetRole.encoder ||
    SpeechAssetRole.decoder ||
    SpeechAssetRole.joiner => '${asset.role.name}.int8.onnx',
    _ => null,
  };
}

/// Находит встроенный preset по id; неизвестный id заменяется первым.
SpeechModelManifest speechModelById(String? id) {
  for (final model in speechModelCatalog) {
    if (model.id == id) return model;
  }
  return speechModelCatalog.first;
}

/// Семейства, которые умеет собирать worker.
const supportedSpeechFamilies = SpeechModelFamily.values;
