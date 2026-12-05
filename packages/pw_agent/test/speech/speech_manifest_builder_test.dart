import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_manifest_builder.dart';
import 'package:test/test.dart';

void main() {
  test('guesses a streaming transducer and assigns all roles', () {
    final files = const [
      SpeechRepositoryFile(path: 'encoder.int8.onnx', sizeBytes: 10),
      SpeechRepositoryFile(path: 'decoder.onnx', sizeBytes: 10),
      SpeechRepositoryFile(path: 'joiner.int8.onnx', sizeBytes: 10),
      SpeechRepositoryFile(path: 'tokens.txt', sizeBytes: 2),
    ];
    final family = guessSpeechFamily(
      'csukuangfj/sherpa-onnx-streaming-zipformer-small-ru-vosk-int8',
      files,
    );
    expect(family, SpeechModelFamily.onlineTransducer);
    final roles = autoAssignSpeechAssets(family, files);
    expect(roles[SpeechAssetRole.encoder]?.path, 'encoder.int8.onnx');
    expect(roles[SpeechAssetRole.joiner]?.path, 'joiner.int8.onnx');
    expect(roles[SpeechAssetRole.tokens]?.path, 'tokens.txt');
  });

  test('does not mix variants and prefers int8', () {
    final files = const [
      SpeechRepositoryFile(
        path: 'encoder-epoch-99-chunk-16-left-128.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechRepositoryFile(
        path: 'encoder-epoch-99-chunk-16-left-64.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechRepositoryFile(
        path: 'decoder-epoch-99-chunk-16-left-64.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechRepositoryFile(
        path: 'joiner-epoch-99-chunk-16-left-64.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechRepositoryFile(path: 'tokens.txt', sizeBytes: 2),
    ];
    final roles = autoAssignSpeechAssets(
      SpeechModelFamily.onlineTransducer,
      files,
    );
    final encoder = roles[SpeechAssetRole.encoder]!.path;
    final variant = encoder.contains('left-64') ? 'left-64' : 'left-128';
    expect(roles[SpeechAssetRole.decoder]?.path, contains(variant));
    expect(roles[SpeechAssetRole.joiner]?.path, contains(variant));
  });

  test('builds a whisper manifest only when required roles are present', () {
    const repo = SpeechRepository(
      repoId: 'owner/whisper',
      revision: 'rev',
      files: [
        SpeechRepositoryFile(path: 'tiny-encoder.onnx', sizeBytes: 10),
        SpeechRepositoryFile(path: 'tiny-decoder.onnx', sizeBytes: 10),
        SpeechRepositoryFile(path: 'tiny-tokens.txt', sizeBytes: 2),
      ],
    );
    final family = guessSpeechFamily('owner/whisper', repo.files);
    expect(family, SpeechModelFamily.offlineWhisper);
    final roles = autoAssignSpeechAssets(family, repo.files);
    final manifest = buildSpeechManifest(
      id: 'whisper',
      title: 'Whisper',
      repo: repo,
      family: family,
      modelType: 'whisper',
      languages: ['ru', 'en'],
      roles: roles,
    );
    expect(manifest, isNotNull);
    expect(manifest!.missingRoles, isEmpty);
    expect(manifest.revision, 'rev');

    final incomplete = buildSpeechManifest(
      id: 'whisper',
      title: 'Whisper',
      repo: repo,
      family: family,
      modelType: 'whisper',
      languages: const [],
      roles: {...roles, SpeechAssetRole.tokens: null},
    );
    expect(incomplete, isNull);
  });

  test('builds a single-file CTC manifest with model and tokens', () {
    const repo = SpeechRepository(
      repoId: 'owner/ctc',
      revision: 'rev',
      files: [
        SpeechRepositoryFile(path: 'model.int8.onnx', sizeBytes: 10),
        SpeechRepositoryFile(path: 'tokens.txt', sizeBytes: 2),
      ],
    );
    final family = guessSpeechFamily('owner/ctc', repo.files);
    expect(family, SpeechModelFamily.offlineCtc);
    final roles = autoAssignSpeechAssets(family, repo.files);
    expect(roles[SpeechAssetRole.model]?.path, 'model.int8.onnx');
    expect(roles[SpeechAssetRole.tokens]?.path, 'tokens.txt');
  });

  test('detects CTC sub-configs from the repository name', () {
    expect(
      guessSpeechModelType(
        SpeechModelFamily.offlineCtc,
        'owner/sherpa-onnx-nemo-ctc-en',
        const [],
      ),
      'nemo_ctc',
    );
    expect(
      guessSpeechModelType(
        SpeechModelFamily.offlineCtc,
        'owner/sherpa-onnx-wenet-ctc-zh',
        const [],
      ),
      'wenet_ctc',
    );
    expect(
      guessSpeechModelType(
        SpeechModelFamily.onlineCtc,
        'owner/sherpa-onnx-streaming-nemo-ctc-en',
        const [],
      ),
      'nemo_ctc',
    );
    expect(
      guessSpeechModelType(
        SpeechModelFamily.offlineCtc,
        'owner/sherpa-onnx-zipformer-ctc-en',
        const [],
      ),
      'zipformer_ctc',
    );
  });

  test('long repositories with equal role paths get distinct ids', () {
    const roles = {
      SpeechAssetRole.encoder: SpeechRepositoryFile(
        path: 'encoder.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechAssetRole.decoder: SpeechRepositoryFile(
        path: 'decoder.onnx',
        sizeBytes: 10,
      ),
      SpeechAssetRole.joiner: SpeechRepositoryFile(
        path: 'joiner.int8.onnx',
        sizeBytes: 10,
      ),
      SpeechAssetRole.tokens: SpeechRepositoryFile(
        path: 'tokens.txt',
        sizeBytes: 2,
      ),
    };
    final ru = speechModelIdFor(
      'csukuangfj/sherpa-onnx-streaming-zipformer-small-ru-vosk-int8-2025-08-16',
      roles,
    );
    final en = speechModelIdFor(
      'csukuangfj/sherpa-onnx-streaming-zipformer-small-en-vosk-int8-2025-08-16',
      roles,
    );
    expect(ru, isNot(en));
  });
}
