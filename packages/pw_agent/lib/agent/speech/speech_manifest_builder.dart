/// Автоподстановка семейства и ролей файлов из репозитория Hugging Face.
///
/// Это именно подсказка: имена файлов у разных экспортов sherpa-onnx не
/// стандартизированы. Пользователь всегда может изменить семейство и роли
/// перед скачиванием.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:pw_agent/agent/domain/speech.dart';

/// Предполагаемое семейство модели по имени репозитория и набору файлов.
SpeechModelFamily guessSpeechFamily(
  String repoId,
  Iterable<SpeechRepositoryFile> files,
) {
  final repo = repoId.toLowerCase();
  final names = [for (final file in files) file.name.toLowerCase()];
  final hasJoiner = names.any((name) => name.contains('joiner'));
  final hasEncoder = names.any((name) => name.contains('encoder'));
  final hasDecoder = names.any((name) => name.contains('decoder'));
  final hasModel = names.any(
    (name) =>
        name.endsWith('.onnx') &&
        !name.contains('encoder') &&
        !name.contains('decoder') &&
        !name.contains('joiner'),
  );
  final streaming = repo.contains('streaming') || repo.contains('online');
  if (repo.contains('whisper')) return SpeechModelFamily.offlineWhisper;
  if (repo.contains('sensevoice') || repo.contains('sense-voice')) {
    return SpeechModelFamily.offlineSenseVoice;
  }
  if (repo.contains('paraformer')) {
    return streaming
        ? SpeechModelFamily.onlineParaformer
        : SpeechModelFamily.offlineParaformer;
  }
  if (repo.contains('ctc')) {
    return streaming
        ? SpeechModelFamily.onlineCtc
        : SpeechModelFamily.offlineCtc;
  }
  if (hasJoiner) {
    return streaming
        ? SpeechModelFamily.onlineTransducer
        : SpeechModelFamily.offlineTransducer;
  }
  if (hasEncoder && hasDecoder) {
    return streaming
        ? SpeechModelFamily.onlineTransducer
        : SpeechModelFamily.offlineWhisper;
  }
  if (hasModel) {
    return streaming
        ? SpeechModelFamily.onlineCtc
        : SpeechModelFamily.offlineCtc;
  }
  return SpeechModelFamily.offlineCtc;
}

/// Подсказка `modelType` для выбранного семейства.
///
/// Значения CTC-моделей должны совпадать с ветками worker-а: `nemo`, `wenet`,
/// `fire`, `omnilingual` и `medasr` требуют своего конфига, а не Zipformer.
String guessSpeechModelType(
  SpeechModelFamily family,
  String repoId,
  Iterable<SpeechRepositoryFile> files,
) {
  final repo = repoId.toLowerCase();
  final names = [for (final file in files) file.name.toLowerCase()];
  bool contains(String token) =>
      repo.contains(token) || names.any((name) => name.contains(token));
  final zipformer = contains('zipformer');
  final nemo = contains('nemo');
  final offlineCtc = switch (true) {
    _ when nemo => 'nemo_ctc',
    _ when contains('wenet') => 'wenet_ctc',
    _ when contains('fire') => 'fire_red_asr_ctc',
    _ when contains('omnilingual') => 'omnilingual_ctc',
    _ when contains('medasr') => 'medasr_ctc',
    _ when zipformer => 'zipformer_ctc',
    _ => 'ctc',
  };
  return switch (family) {
    SpeechModelFamily.onlineTransducer => zipformer ? 'zipformer2' : '',
    SpeechModelFamily.onlineCtc =>
      nemo
          ? 'nemo_ctc'
          : zipformer
          ? 'zipformer2_ctc'
          : 'ctc',
    SpeechModelFamily.onlineParaformer => 'paraformer',
    SpeechModelFamily.offlineWhisper => 'whisper',
    SpeechModelFamily.offlineTransducer => 'transducer',
    SpeechModelFamily.offlineParaformer => 'paraformer',
    SpeechModelFamily.offlineSenseVoice => 'sense_voice',
    SpeechModelFamily.offlineCtc => offlineCtc,
  };
}

/// Языки, которые можно предположить по имени репозитория.
List<String> guessSpeechLanguages(String repoId) {
  final repo = repoId.toLowerCase();
  return <String>[
    if (RegExp(r'(^|[-_/])ru([-_/]|$)').hasMatch(repo) ||
        repo.contains('russian'))
      'ru',
    if (RegExp(r'(^|[-_/])en([-_/]|$)').hasMatch(repo) ||
        repo.contains('english'))
      'en',
  ];
}

/// Сопоставляет файлы ролям. Значение null — роль не найдена.
Map<SpeechAssetRole, SpeechRepositoryFile?> autoAssignSpeechAssets(
  SpeechModelFamily family,
  Iterable<SpeechRepositoryFile> files,
) {
  final onnx = [
    for (final file in files)
      if (file.path.toLowerCase().endsWith('.onnx') &&
          file.sizeBytes > 0 &&
          !file.path.toLowerCase().contains('test'))
        file,
  ];
  final tokens = _pickTokens(files);
  SpeechRepositoryFile? encoder;
  SpeechRepositoryFile? decoder;
  SpeechRepositoryFile? joiner;
  SpeechRepositoryFile? model;

  if (family.requiredRoles.contains(SpeechAssetRole.joiner)) {
    final variants = _transducerVariants(onnx);
    final chosen = variants.isEmpty ? null : variants.first;
    encoder = chosen?.encoder;
    decoder = chosen?.decoder;
    joiner = chosen?.joiner;
  } else if (family == SpeechModelFamily.onlineParaformer ||
      family == SpeechModelFamily.offlineWhisper) {
    encoder = _pickRole(onnx, 'encoder');
    decoder = _pickRole(onnx, 'decoder');
  } else {
    model = _pickSingleModel(onnx);
  }
  return {
    SpeechAssetRole.encoder: encoder,
    SpeechAssetRole.decoder: decoder,
    SpeechAssetRole.joiner: joiner,
    SpeechAssetRole.tokens: tokens,
    SpeechAssetRole.model: model,
  };
}

/// Собирает манифест из выбранных файлов.
SpeechModelManifest? buildSpeechManifest({
  required String id,
  required String title,
  required SpeechRepository repo,
  required SpeechModelFamily family,
  required String modelType,
  required List<String> languages,
  required Map<SpeechAssetRole, SpeechRepositoryFile?> roles,
}) {
  final assets = <SpeechAsset>[];
  for (final MapEntry(key: role, value: file) in roles.entries) {
    if (role == SpeechAssetRole.extra || file == null) continue;
    assets.add(
      SpeechAsset(
        role: role,
        path: file.path,
        sizeBytes: file.sizeBytes,
        sha256: file.sha256,
      ),
    );
  }
  final manifest = SpeechModelManifest(
    id: id,
    title: title,
    family: family,
    modelType: modelType,
    languages: languages,
    sourceRepo: repo.repoId,
    revision: repo.revision,
    assets: assets,
  );
  return manifest.isComplete ? manifest : null;
}

/// Стабильный id модели из репозитория и набора ролей.
///
/// Полный `repoId` входит в хеш: читаемая часть обрезается, поэтому без него
/// длинные имена с общим префиксом дали бы одинаковый id и перезаписали бы
/// чужую модель.
String speechModelIdFor(
  String repoId,
  Map<SpeechAssetRole, SpeechRepositoryFile?> roles,
) {
  final base = repoId.replaceAll(RegExp(r'[^A-Za-z0-9._-]'), '_');
  final identity = [
    repoId,
    for (final role in SpeechAssetRole.values)
      if (roles[role] case final file?) '${role.name}=${file.path}',
  ];
  final digest = sha256.convert(utf8.encode(jsonEncode(identity))).toString();
  final hash = String.fromCharCodes(digest.codeUnits, 0, 12);
  final short = base.length > 48
      ? String.fromCharCodes(base.codeUnits, 0, 48)
      : base;
  return '$short-$hash';
}

SpeechRepositoryFile? _pickTokens(Iterable<SpeechRepositoryFile> files) {
  final candidates = [
    for (final file in files)
      if (file.name.toLowerCase().endsWith('.txt') &&
          file.name.toLowerCase().contains('token') &&
          file.sizeBytes > 0)
        file,
  ];
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) {
    final aExact = a.name.toLowerCase() == 'tokens.txt' ? 0 : 1;
    final bExact = b.name.toLowerCase() == 'tokens.txt' ? 0 : 1;
    if (aExact != bExact) return aExact.compareTo(bExact);
    return a.path.length.compareTo(b.path.length);
  });
  return candidates.first;
}

SpeechRepositoryFile? _pickRole(
  Iterable<SpeechRepositoryFile> files,
  String role,
) {
  final candidates = [
    for (final file in files)
      if (file.name.toLowerCase().contains(role)) file,
  ];
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) => _rank(a).compareTo(_rank(b)));
  return candidates.first;
}

SpeechRepositoryFile? _pickSingleModel(Iterable<SpeechRepositoryFile> files) {
  final candidates = [
    for (final file in files)
      if (!file.name.toLowerCase().contains('encoder') &&
          !file.name.toLowerCase().contains('decoder') &&
          !file.name.toLowerCase().contains('joiner'))
        file,
  ];
  if (candidates.isEmpty) return null;
  candidates.sort((a, b) => _rank(a).compareTo(_rank(b)));
  return candidates.first;
}

final class _TransducerVariant {
  const _TransducerVariant({
    required this.encoder,
    required this.decoder,
    required this.joiner,
  });

  final SpeechRepositoryFile encoder;
  final SpeechRepositoryFile decoder;
  final SpeechRepositoryFile joiner;

  int get rank => _rank(encoder) + _rank(decoder) + _rank(joiner);
}

List<_TransducerVariant> _transducerVariants(
  Iterable<SpeechRepositoryFile> files,
) {
  final encoders = [
    for (final file in files)
      if (file.name.toLowerCase().contains('encoder')) file,
  ];
  final decoders = [
    for (final file in files)
      if (file.name.toLowerCase().contains('decoder')) file,
  ];
  final joiners = [
    for (final file in files)
      if (file.name.toLowerCase().contains('joiner')) file,
  ];
  final variants = <_TransducerVariant>[];
  for (final encoder in encoders) {
    final key = _variantKey(encoder.name, 'encoder');
    final decoder = _findVariant(decoders, 'decoder', key);
    final joiner = _findVariant(joiners, 'joiner', key);
    if (decoder != null && joiner != null) {
      variants.add(
        _TransducerVariant(encoder: encoder, decoder: decoder, joiner: joiner),
      );
    }
  }
  variants.sort((a, b) => a.rank.compareTo(b.rank));
  return variants;
}

SpeechRepositoryFile? _findVariant(
  List<SpeechRepositoryFile> files,
  String role,
  String key,
) {
  for (final file in files) {
    if (_variantKey(file.name, role) == key) return file;
  }
  return null;
}

String _variantKey(String name, String role) {
  var value = name.toLowerCase();
  value = value.replaceAll('.onnx', '');
  value = value.replaceAll(role, '');
  value = value.replaceAll(RegExp(r'[-_.]?(int8|fp16|fp32|q8|q4)'), '');
  return value.replaceAll(RegExp(r'[-_.]+'), '');
}

int _rank(SpeechRepositoryFile file) {
  final name = file.name.toLowerCase();
  if (name.contains('int8')) return 0;
  if (name.contains('fp16')) return 2;
  return 1;
}
