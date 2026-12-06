/// Модели, манифесты и события локальной диктовки.
///
/// Словарь общий для агента, headless-сервера и клиента: сервер скачивает
/// модель и распознаёт звук, клиент только записывает и показывает результат.
library;

import 'package:equatable/equatable.dart';

/// Как работает модель распознавания.
enum SpeechModelKind { streaming, offline }

/// Семейство конфигурации sherpa-onnx.
///
/// От семейства зависит не только набор файлов, но и то, какой recognizer
/// создавать. Нельзя вывести это из имён файлов надёжно.
enum SpeechModelFamily {
  onlineTransducer,
  onlineCtc,
  onlineParaformer,
  offlineWhisper,
  offlineTransducer,
  offlineParaformer,
  offlineSenseVoice,
  offlineCtc;

  /// Потоковая ли модель. Для online-семейств диктовка идёт кусками.
  bool get isStreaming => switch (this) {
    onlineTransducer || onlineCtc || onlineParaformer => true,
    offlineWhisper ||
    offlineTransducer ||
    offlineParaformer ||
    offlineSenseVoice ||
    offlineCtc => false,
  };

  SpeechModelKind get kind =>
      isStreaming ? SpeechModelKind.streaming : SpeechModelKind.offline;

  /// Роли файлов, без которых модель не запустится.
  List<SpeechAssetRole> get requiredRoles => switch (this) {
    onlineTransducer || offlineTransducer => const [
      SpeechAssetRole.encoder,
      SpeechAssetRole.decoder,
      SpeechAssetRole.joiner,
      SpeechAssetRole.tokens,
    ],
    onlineCtc ||
    offlineCtc => const [SpeechAssetRole.model, SpeechAssetRole.tokens],
    onlineParaformer => const [
      SpeechAssetRole.encoder,
      SpeechAssetRole.decoder,
      SpeechAssetRole.tokens,
    ],
    offlineWhisper => const [
      SpeechAssetRole.encoder,
      SpeechAssetRole.decoder,
      SpeechAssetRole.tokens,
    ],
    offlineParaformer ||
    offlineSenseVoice => const [SpeechAssetRole.model, SpeechAssetRole.tokens],
  };
}

/// Роль файла в конфигурации sherpa-onnx.
enum SpeechAssetRole { encoder, decoder, joiner, tokens, model, extra }

/// Один файл модели.
class SpeechAsset extends Equatable {
  const SpeechAsset({
    required this.role,
    required this.path,
    required this.sizeBytes,
    this.sha256,
  });

  factory SpeechAsset.fromJson(Map<String, dynamic> json) => SpeechAsset(
    role:
        SpeechAssetRole.values.asNameMap()['${json['role']}'] ??
        SpeechAssetRole.extra,
    path: '${json['path'] ?? ''}',
    sizeBytes: json['sizeBytes'] is num
        ? (json['sizeBytes'] as num).toInt()
        : 0,
    sha256: json['sha256'] is String && (json['sha256'] as String).isNotEmpty
        ? json['sha256'] as String
        : null,
  );

  /// Путь внутри репозитория Hugging Face.
  final String path;

  final SpeechAssetRole role;
  final int sizeBytes;

  /// SHA256 содержимого, если он известен (LFS).
  final String? sha256;

  /// Имя файла на диске. Последний сегмент пути.
  String get fileName {
    final parts = path.split('/');
    return parts.isEmpty ? path : parts.last;
  }

  Map<String, Object?> toJson() => {
    'role': role.name,
    'path': path,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
  };

  @override
  List<Object?> get props => [role, path, sizeBytes, sha256];
}

/// Описание модели: источник, семейство и файлы.
///
/// Манифест хранится рядом с файлами (`model.json`) и переживает перезапуск:
/// роли файлов нельзя надёжно восстановить по именам.
class SpeechModelManifest extends Equatable {
  const SpeechModelManifest({
    required this.id,
    required this.title,
    required this.family,
    required this.modelType,
    required this.languages,
    required this.sourceRepo,
    required this.revision,
    required this.assets,
  });

  factory SpeechModelManifest.fromJson(Map<String, dynamic> json) =>
      SpeechModelManifest(
        id: '${json['id'] ?? ''}',
        title: '${json['title'] ?? ''}',
        family:
            SpeechModelFamily.values.asNameMap()['${json['family']}'] ??
            SpeechModelFamily.offlineWhisper,
        modelType: '${json['modelType'] ?? ''}',
        languages: [
          for (final language in json['languages'] as List? ?? const [])
            if (language is String && language.isNotEmpty) language,
        ],
        sourceRepo: '${json['sourceRepo'] ?? ''}',
        revision: '${json['revision'] ?? ''}',
        assets: [
          for (final asset in json['assets'] as List? ?? const [])
            if (asset is Map)
              SpeechAsset.fromJson(Map<String, dynamic>.from(asset)),
        ],
      );

  /// Манифест для установки или восстановления с диска. В отличие от чтения
  /// каталога другого агента, здесь нельзя угадывать семейство, роль или
  /// размер: подстановка изменит файлы, которые будут скачаны и проверены.
  /// Некорректный формат приводит к [FormatException] до изменения каталога.
  factory SpeechModelManifest.forInstallation(Map<String, dynamic> json) {
    final assets = json['assets'];
    final languages = json['languages'];
    if (json['id'] is! String ||
        json['title'] is! String ||
        json['sourceRepo'] is! String ||
        json['revision'] is! String ||
        json['modelType'] is! String ||
        !SpeechModelFamily.values.asNameMap().containsKey(json['family']) ||
        languages is! List ||
        !languages.every((item) => item is String && item.isNotEmpty) ||
        assets is! List) {
      throw const FormatException('invalid speech model manifest fields');
    }
    for (final asset in assets) {
      if (asset is! Map ||
          asset['path'] is! String ||
          asset['sizeBytes'] is! int ||
          (asset['sizeBytes'] as int) <= 0 ||
          (asset['sha256'] != null &&
              (asset['sha256'] is! String ||
                  (asset['sha256'] as String).isEmpty)) ||
          !SpeechAssetRole.values.asNameMap().containsKey(asset['role'])) {
        throw const FormatException('invalid speech model asset');
      }
    }
    return SpeechModelManifest.fromJson(json);
  }

  final String id;
  final String title;
  final SpeechModelFamily family;

  /// `modelType` для конфигурации sherpa-onnx.
  final String modelType;

  final List<String> languages;

  /// Репозиторий Hugging Face (`owner/repo`).
  final String sourceRepo;

  /// Commit/branch/tag, закреплённый при скачивании.
  final String revision;

  final List<SpeechAsset> assets;

  SpeechModelKind get kind => family.kind;

  List<SpeechAssetRole> get requiredRoles => family.requiredRoles;

  /// Объём загрузки: файлы без назначенной роли не скачиваются и не должны
  /// увеличивать знаменатель при расчёте прогресса.
  int get totalBytes =>
      downloadAssets.fold(0, (sum, file) => sum + file.sizeBytes);

  SpeechAsset? assetFor(SpeechAssetRole role) {
    for (final asset in assets) {
      if (asset.role == role) return asset;
    }
    return null;
  }

  /// Какие обязательные роли не сопоставлены.
  List<SpeechAssetRole> get missingRoles => [
    for (final role in requiredRoles)
      if (assetFor(role) == null) role,
  ];

  /// Все обязательные файлы выбраны.
  bool get isComplete => missingRoles.isEmpty;

  /// Файлы, которые нужно скачать. `extra` не участвует в конфиге.
  List<SpeechAsset> get downloadAssets => [
    for (final asset in assets)
      if (asset.role != SpeechAssetRole.extra) asset,
  ];

  SpeechModelManifest copyWith({
    String? id,
    String? title,
    SpeechModelFamily? family,
    String? modelType,
    List<String>? languages,
    String? sourceRepo,
    String? revision,
    List<SpeechAsset>? assets,
  }) => SpeechModelManifest(
    id: id ?? this.id,
    title: title ?? this.title,
    family: family ?? this.family,
    modelType: modelType ?? this.modelType,
    languages: languages ?? this.languages,
    sourceRepo: sourceRepo ?? this.sourceRepo,
    revision: revision ?? this.revision,
    assets: assets ?? this.assets,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'family': family.name,
    'modelType': modelType,
    'languages': languages,
    'sourceRepo': sourceRepo,
    'revision': revision,
    'assets': [for (final asset in assets) asset.toJson()],
  };

  @override
  List<Object?> get props => [
    id,
    title,
    family,
    modelType,
    languages,
    sourceRepo,
    revision,
    assets,
  ];
}

/// Состояние модели на диске.
enum SpeechModelStatus {
  /// Файлов нет или не хватает.
  missing,

  /// Идёт скачивание.
  downloading,

  /// Все файлы на месте, но модель ещё не проверена.
  downloaded,

  /// Идёт проверочная загрузка.
  validating,

  /// Проверка прошла, модель можно использовать.
  ready,

  /// Ошибка скачивания или проверки; файлы могут быть на месте.
  error,
}

/// Состояние одной модели для каталога и интерфейса.
class SpeechModelInfo extends Equatable {
  const SpeechModelInfo({
    required this.manifest,
    required this.status,
    this.legacySizeBytes,
    this.receivedBytes = 0,
    this.filesComplete = false,
    this.error,
    this.validationError,
    this.validationLog,
  });

  final SpeechModelManifest manifest;
  final SpeechModelStatus status;

  /// Старый демон присылает только сводку пресета с общим размером, без
  /// списка файлов. Даже нулевой размер в таком ответе не означает манифест.
  final int? legacySizeBytes;

  /// Есть ли настоящий манифест, а не только метаданные для показа пресета.
  bool get hasManifest => legacySizeBytes == null;

  final int receivedBytes;
  final bool filesComplete;

  /// Ошибка скачивания или общая ошибка.
  final String? error;

  /// Ошибка проверки; файлы при этом остаются.
  final String? validationError;

  /// Подробности последней проверки для диалога.
  final String? validationLog;

  String get id => manifest.id;
  String get title => manifest.title;
  SpeechModelKind get kind => manifest.kind;
  List<String> get languages => manifest.languages;
  int get sizeBytes => legacySizeBytes ?? manifest.totalBytes;

  /// Старый демон сам подбирает файлы по id; новому нужны назначенные роли.
  bool get canDownload => !hasManifest || manifest.isComplete;

  bool get installed => status == SpeechModelStatus.ready;
  bool get installing => status == SpeechModelStatus.downloading;
  bool get validating => status == SpeechModelStatus.validating;
  bool get downloaded => filesComplete;

  /// Можно ли запускать проверку.
  bool get canValidate =>
      hasManifest &&
      filesComplete &&
      (status == SpeechModelStatus.downloaded ||
          status == SpeechModelStatus.error);

  double? get progress {
    if (status != SpeechModelStatus.downloading || sizeBytes <= 0) return null;
    return (receivedBytes / sizeBytes).clamp(0, 1).toDouble();
  }

  SpeechModelInfo copyWith({
    SpeechModelManifest? manifest,
    SpeechModelStatus? status,
    int? legacySizeBytes,
    int? receivedBytes,
    bool? filesComplete,
    String? error,
    String? validationError,
    String? validationLog,
    bool clearError = false,
    bool clearValidationError = false,
  }) => SpeechModelInfo(
    manifest: manifest ?? this.manifest,
    status: status ?? this.status,
    legacySizeBytes: legacySizeBytes ?? this.legacySizeBytes,
    receivedBytes: receivedBytes ?? this.receivedBytes,
    filesComplete: filesComplete ?? this.filesComplete,
    error: clearError ? null : (error ?? this.error),
    validationError: clearValidationError
        ? null
        : (validationError ?? this.validationError),
    validationLog: clearValidationError
        ? null
        : (validationLog ?? this.validationLog),
  );

  @override
  List<Object?> get props => [
    manifest,
    status,
    legacySizeBytes,
    receivedBytes,
    filesComplete,
    error,
    validationError,
    validationLog,
  ];
}

/// Каталог моделей и выбранная модель на хосте агента.
class SpeechCatalog extends Equatable {
  const SpeechCatalog({
    this.supported = true,
    this.supportsModelManifests = true,
    this.supportsDictationEditing = false,
    this.selectedId,
    this.models = const [],
    this.error,
  });

  final bool supported;

  /// Знает ли хост API добавления, редактирования и проверки моделей.
  /// Не зависит от наличия установленных моделей или пресетов в каталоге.
  final bool supportsModelManifests;

  /// Умеет ли хост применять новую фразу к черновику через `/speech/edit`.
  ///
  /// Старый демон этого маршрута не знает. Флаг скрывает экспериментальную
  /// правку голосом, а не заставляет каждую диктовку падать на 404.
  final bool supportsDictationEditing;

  final String? selectedId;
  final List<SpeechModelInfo> models;
  final String? error;

  SpeechModelInfo? get selected {
    final id = selectedId;
    if (id == null) return null;
    return model(id);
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

  SpeechCatalog copyWith({
    bool? supported,
    bool? supportsModelManifests,
    bool? supportsDictationEditing,
    String? selectedId,
    List<SpeechModelInfo>? models,
    String? error,
    bool clearError = false,
  }) => SpeechCatalog(
    supported: supported ?? this.supported,
    supportsModelManifests:
        supportsModelManifests ?? this.supportsModelManifests,
    supportsDictationEditing:
        supportsDictationEditing ?? this.supportsDictationEditing,
    selectedId: selectedId ?? this.selectedId,
    models: models ?? this.models,
    error: clearError ? null : (error ?? this.error),
  );

  /// Заменяет состояние одной модели, не меняя порядок каталога.
  SpeechCatalog withModel(SpeechModelInfo model) => copyWith(
    models: [
      for (final item in models)
        if (item.id == model.id) model else item,
    ],
  );

  @override
  List<Object?> get props => [
    supported,
    supportsModelManifests,
    supportsDictationEditing,
    selectedId,
    models,
    error,
  ];
}

/// Файл репозитория Hugging Face для выбора в интерфейсе.
class SpeechRepositoryFile extends Equatable {
  const SpeechRepositoryFile({
    required this.path,
    required this.sizeBytes,
    this.sha256,
  });

  factory SpeechRepositoryFile.fromJson(Map<String, dynamic> json) =>
      SpeechRepositoryFile(
        path: '${json['path'] ?? ''}',
        sizeBytes: json['sizeBytes'] is num
            ? (json['sizeBytes'] as num).toInt()
            : 0,
        sha256:
            json['sha256'] is String && (json['sha256'] as String).isNotEmpty
            ? json['sha256'] as String
            : null,
      );

  final String path;
  final int sizeBytes;
  final String? sha256;

  String get name {
    final parts = path.split('/');
    return parts.isEmpty ? path : parts.last;
  }

  Map<String, Object?> toJson() => {
    'path': path,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
  };

  @override
  List<Object?> get props => [path, sizeBytes, sha256];
}

/// Снимок репозитория Hugging Face.
class SpeechRepository extends Equatable {
  const SpeechRepository({
    required this.repoId,
    required this.revision,
    required this.files,
  });

  factory SpeechRepository.fromJson(Map<String, dynamic> json) =>
      SpeechRepository(
        repoId: '${json['repoId'] ?? ''}',
        revision: '${json['revision'] ?? ''}',
        files: [
          for (final file in json['files'] as List? ?? const [])
            if (file is Map)
              SpeechRepositoryFile.fromJson(Map<String, dynamic>.from(file)),
        ],
      );

  final String repoId;
  final String revision;
  final List<SpeechRepositoryFile> files;

  Map<String, Object?> toJson() => {
    'repoId': repoId,
    'revision': revision,
    'files': [for (final file in files) file.toJson()],
  };

  @override
  List<Object?> get props => [repoId, revision, files];
}

/// Событие потокового распознавания.
enum SpeechStreamEventType {
  /// Промежуточная гипотеза: текст может ещё измениться.
  partial,

  /// Распознаватель нашёл конец фразы. Текст события — только что
  /// завершённый сегмент, а не весь поток. Нужен для hands-free: клиент
  /// отправляет сегменты в редактор по мере пауз.
  segmentFinal,

  /// Итоговый текст потока. Возвращается также из `finish`.
  finalText,

  /// Ошибка распознавания.
  error,
}

/// Событие, которое сервер присылает клиенту во время диктовки.
class SpeechStreamEvent extends Equatable {
  const SpeechStreamEvent.partial(this.text)
    : type = SpeechStreamEventType.partial,
      error = null;

  const SpeechStreamEvent.segmentFinal(this.text)
    : type = SpeechStreamEventType.segmentFinal,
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

/// Ошибка диктовки с кодом для HTTP-слоя.
final class SpeechException implements Exception {
  const SpeechException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => '$code: $message';
}
