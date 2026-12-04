/// Модели sherpa-onnx, которые агент умеет скачивать.
///
/// Ссылки закреплены на commit Hugging Face: файлы не поменяются под
/// пользователем, а ожидаемые размеры совпадают с проверкой после загрузки.
/// Потоковые модели выбраны компактными: русская Vosk и английский Zipformer.
library;

import 'package:pw_agent/agent/domain/speech.dart';

/// Роль файла в конфигурации sherpa-onnx.
enum SpeechAssetRole { encoder, decoder, joiner, tokens }

/// Один файл модели.
final class SpeechAsset {
  const SpeechAsset({
    required this.role,
    required this.name,
    required this.url,
    required this.sizeBytes,
  });

  final SpeechAssetRole role;
  final String name;
  final String url;
  final int sizeBytes;
}

/// Описание модели для загрузчика и распознавателя.
final class SpeechModelDescriptor {
  const SpeechModelDescriptor({
    required this.id,
    required this.title,
    required this.kind,
    required this.languages,
    required this.modelType,
    required this.files,
  });

  final String id;
  final String title;
  final SpeechModelKind kind;
  final List<String> languages;

  /// Тип для `OnlineModelConfig.modelType` или `OfflineModelConfig.modelType`.
  final String modelType;

  final List<SpeechAsset> files;

  int get totalBytes => files.fold(0, (sum, file) => sum + file.sizeBytes);

  /// Файл по роли. Бросает [StateError], если роль не объявлена.
  SpeechAsset asset(SpeechAssetRole role) =>
      files.firstWhere((file) => file.role == role);

  SpeechModelInfo info({
    required bool installed,
    required bool installing,
    required int receivedBytes,
    String? error,
  }) => SpeechModelInfo(
    id: id,
    title: title,
    kind: kind,
    languages: languages,
    sizeBytes: totalBytes,
    installed: installed,
    installing: installing,
    receivedBytes: receivedBytes,
    error: error,
  );
}

const _ruStreamingCommit = '31fa603e4f31279c6e1f7600fed13dc4312663ab';
const _ruStreamingRoot =
    'https://huggingface.co/csukuangfj/'
    'sherpa-onnx-streaming-zipformer-small-ru-vosk-int8-2025-08-16/'
    'resolve/$_ruStreamingCommit';
const _enStreamingCommit = '672fbf1b30579d6585301139bb363f42a0ad4a24';
const _enStreamingRoot =
    'https://huggingface.co/csukuangfj/'
    'sherpa-onnx-streaming-zipformer-en-2023-06-26/'
    'resolve/$_enStreamingCommit';
const _whisperTinyRoot =
    'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-tiny/'
    'resolve/65176e2deb88badc814a94058666cadccc29b61c';

/// Модели в порядке показа. Первая потоковая русская — разумный выбор по
/// умолчанию для русскоязычного интерфейса; английскую можно скачать отдельно.
const speechModelCatalog = <SpeechModelDescriptor>[
  SpeechModelDescriptor(
    id: 'vosk-ru-streaming',
    title: 'Vosk Small Russian (streaming)',
    kind: SpeechModelKind.streaming,
    languages: ['ru'],
    modelType: 'zipformer2',
    files: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        name: 'encoder.int8.onnx',
        url: '$_ruStreamingRoot/encoder.int8.onnx',
        sizeBytes: 26214060,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        name: 'decoder.onnx',
        url: '$_ruStreamingRoot/decoder.onnx',
        sizeBytes: 2093080,
      ),
      SpeechAsset(
        role: SpeechAssetRole.joiner,
        name: 'joiner.int8.onnx',
        url: '$_ruStreamingRoot/joiner.int8.onnx',
        sizeBytes: 259417,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        name: 'tokens.txt',
        url: '$_ruStreamingRoot/tokens.txt',
        sizeBytes: 6388,
      ),
    ],
  ),
  SpeechModelDescriptor(
    id: 'zipformer-en-streaming',
    title: 'Zipformer English (streaming)',
    kind: SpeechModelKind.streaming,
    languages: ['en'],
    modelType: 'zipformer2',
    files: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        name: 'encoder.int8.onnx',
        url:
            '$_enStreamingRoot/'
            'encoder-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 71082637,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        name: 'decoder.int8.onnx',
        url:
            '$_enStreamingRoot/'
            'decoder-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 1307236,
      ),
      SpeechAsset(
        role: SpeechAssetRole.joiner,
        name: 'joiner.int8.onnx',
        url:
            '$_enStreamingRoot/'
            'joiner-epoch-99-avg-1-chunk-16-left-64.int8.onnx',
        sizeBytes: 259335,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        name: 'tokens.txt',
        url: '$_enStreamingRoot/tokens.txt',
        sizeBytes: 5048,
      ),
    ],
  ),
  SpeechModelDescriptor(
    id: 'whisper-tiny',
    title: 'Whisper Tiny (multilingual, offline)',
    kind: SpeechModelKind.offline,
    languages: ['ru', 'en'],
    modelType: 'whisper',
    files: [
      SpeechAsset(
        role: SpeechAssetRole.encoder,
        name: 'tiny-encoder.int8.onnx',
        url: '$_whisperTinyRoot/tiny-encoder.int8.onnx',
        sizeBytes: 12937772,
      ),
      SpeechAsset(
        role: SpeechAssetRole.decoder,
        name: 'tiny-decoder.int8.onnx',
        url: '$_whisperTinyRoot/tiny-decoder.int8.onnx',
        sizeBytes: 89855401,
      ),
      SpeechAsset(
        role: SpeechAssetRole.tokens,
        name: 'tiny-tokens.txt',
        url: '$_whisperTinyRoot/tiny-tokens.txt',
        sizeBytes: 816730,
      ),
    ],
  ),
];

/// Модель по умолчанию.
const defaultSpeechModelId = 'vosk-ru-streaming';

/// Находит описание по id; неизвестный id заменяется моделью по умолчанию.
SpeechModelDescriptor speechModelById(String? id) {
  for (final model in speechModelCatalog) {
    if (model.id == id) return model;
  }
  return speechModelCatalog.first;
}
