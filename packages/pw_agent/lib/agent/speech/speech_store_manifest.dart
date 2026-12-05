part of 'speech_model_store.dart';

/// Проверяем переносимость на диски Windows даже при сохранении на Linux.
final _deviceName = RegExp(
  r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
  caseSensitive: false,
);
final _unsafeText = RegExp(r'[\x00-\x1f\x7f]');
final _unsafeSegment = RegExp(r'[\\:*?"<>|\x00-\x1f\x7f]');
final _identifier = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$');
final _digestPattern = RegExp(r'^[0-9a-fA-F]{64}$');

void _checkId(String id) {
  if (!_identifier.hasMatch(id) ||
      id.contains('..') ||
      id.endsWith('.') ||
      _deviceName.hasMatch(id)) {
    throw SpeechException('invalid_model_id', 'invalid model id "$id"');
  }
}

Never _invalid(String reason) =>
    throw SpeechException('incomplete_manifest', reason);

String _localName(String path) => path.replaceAll('/', '__');

bool _safeSegment(String value) =>
    value.isNotEmpty &&
    value.trim() == value &&
    !value.endsWith('.') &&
    !_unsafeSegment.hasMatch(value) &&
    !_deviceName.hasMatch(value);

/// Копия исключает изменение списков вызывающей стороной после проверки.
SpeechModelManifest _validated(SpeechModelManifest manifest) {
  _checkId(manifest.id);
  final repo = manifest.sourceRepo.split('/');
  if (repo.length != 2 ||
      repo.any((s) => !_identifier.hasMatch(s) || s.contains('..')) ||
      manifest.revision
          .split('/')
          .any(
            (s) =>
                !_identifier.hasMatch(s) || s.contains('..') || s.endsWith('.'),
          ) ||
      manifest.title.trim().isEmpty ||
      _unsafeText.hasMatch(manifest.title) ||
      !RegExp(r'^[A-Za-z0-9_-]*$').hasMatch(manifest.modelType) ||
      manifest.languages.any(
        (s) => s.trim().isEmpty || _unsafeText.hasMatch(s),
      )) {
    _invalid('invalid model metadata');
  }
  final roles = <SpeechAssetRole>{};
  final names = {'model.json', 'model.json.tmp'};
  var total = 0;
  for (final asset in manifest.assets) {
    final name = _localName(asset.path).toLowerCase();
    if (asset.path.split('/').any((s) => !_safeSegment(s)) ||
        utf8.encode(name).length > 250 ||
        name.startsWith('.asset-') ||
        !names.add(name) ||
        !names.add('$name.part')) {
      _invalid('invalid or conflicting asset path: ${asset.path}');
    }
    if (asset.sizeBytes <= 0 ||
        total > 0x7fffffffffffffff - asset.sizeBytes ||
        (asset.sha256 != null && !_digestPattern.hasMatch(asset.sha256!))) {
      _invalid('invalid size or digest: ${asset.path}');
    }
    total += asset.sizeBytes;
    if (asset.role != SpeechAssetRole.extra && !roles.add(asset.role)) {
      _invalid('repeated role: ${asset.role.name}');
    }
  }
  if (!roles.containsAll(manifest.requiredRoles)) {
    _invalid('missing roles: ${manifest.missingRoles.join(', ')}');
  }
  return manifest.copyWith(
    languages: List.unmodifiable(manifest.languages),
    assets: List.unmodifiable(manifest.assets),
  );
}

/// Декодер публичного API допускает пропущенные поля для совместимости.
/// На диске такие подстановки (например, неизвестное семейство → Whisper)
/// недопустимы: от этой записи зависит автоматическая загрузка при старте.
_Record _decodeRecord(String raw, String directoryId) {
  final Object? wrapper;
  try {
    wrapper = jsonDecode(raw);
  } on FormatException {
    _invalid('invalid model.json');
  }
  if (wrapper is! Map<String, dynamic>) _invalid('invalid model.json');
  final value = wrapper['manifest'] ?? wrapper;
  if (value is! Map<String, dynamic> || value['id'] != directoryId) {
    _invalid('invalid stored model metadata');
  }
  final SpeechModelManifest manifest;
  try {
    manifest = _validated(SpeechModelManifest.forInstallation(value));
  } on FormatException catch (error) {
    _invalid(error.message);
  }
  final versioned = wrapper['versionedAssets'] ?? const [];
  final paths = {for (final asset in manifest.downloadAssets) asset.path};
  if (versioned is! List || !versioned.every(paths.contains)) {
    _invalid('invalid stored asset locations');
  }
  final storedStatus = wrapper['status'];
  final status = storedStatus == null
      ? SpeechModelStatus.missing
      : storedStatus is String
      ? SpeechModelStatus.values.asNameMap()[storedStatus]
      : null;
  if (status == null) _invalid('invalid stored model status');
  for (final key in ['error', 'validationError', 'validationLog']) {
    if (wrapper[key] != null && wrapper[key] is! String) {
      _invalid('invalid stored model $key');
    }
  }
  return _Record(
    manifest,
    status: status,
    versioned: versioned.cast<String>().toSet(),
    error: wrapper['error'] as String?,
    validationError: wrapper['validationError'] as String?,
    validationLog: wrapper['validationLog'] as String?,
  );
}

/// Путь определяется источником, а не только длиной. Разные ревизии без LFS
/// могут содержать разные байты той же длины, в том числе в старом `.part`.
String _versionedName(SpeechModelManifest manifest, SpeechAsset asset) {
  final identity = jsonEncode([
    manifest.sourceRepo,
    manifest.revision,
    asset.path,
    asset.sizeBytes,
    asset.sha256?.toLowerCase(),
  ]);
  final hash = sha256.convert(utf8.encode(identity));
  final extension = p.extension(asset.fileName);
  return '.asset-$hash${utf8.encode(extension).length <= 32 ? extension : ''}';
}

bool _sameFile(
  SpeechModelManifest old,
  SpeechModelManifest next,
  SpeechAsset asset,
) =>
    old.sourceRepo == next.sourceRepo &&
    old.revision == next.revision &&
    old.downloadAssets.any(
      (file) =>
          file.path == asset.path &&
          file.sizeBytes == asset.sizeBytes &&
          file.sha256?.toLowerCase() == asset.sha256?.toLowerCase(),
    );
