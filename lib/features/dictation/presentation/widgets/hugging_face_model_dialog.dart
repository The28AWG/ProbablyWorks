/// Редактор модели из Hugging Face.
///
/// Список файлов приходит от агента, роли подставляются по именам, но их
/// можно исправить. Скачивание запускается после сохранения манифеста;
/// проверка выполняется отдельно из списка моделей.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/dictation_model_labels.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_manifest_builder.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/core/util/byte_size.dart';

/// Открывает редактор новой или существующей модели.
Future<void> showHuggingFaceModelDialog(
  BuildContext context,
  DictationCubit cubit, {
  SpeechModelManifest? manifest,
}) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _HuggingFaceModelDialog(cubit: cubit, manifest: manifest),
  );
}

class _HuggingFaceModelDialog extends StatefulWidget {
  const _HuggingFaceModelDialog({required this.cubit, this.manifest});

  final DictationCubit cubit;
  final SpeechModelManifest? manifest;

  @override
  State<_HuggingFaceModelDialog> createState() =>
      _HuggingFaceModelDialogState();
}

class _HuggingFaceModelDialogState extends State<_HuggingFaceModelDialog> {
  late final TextEditingController _repo;
  late final TextEditingController _title;
  late final TextEditingController _modelType;
  late final TextEditingController _languages;
  // Свои узлы фокуса переживают перестройку раскладки при открытии
  // экранной клавиатуры: поля не теряют ввод и курсор.
  final _repoFocus = FocusNode();
  final _titleFocus = FocusNode();
  final _modelTypeFocus = FocusNode();
  final _languagesFocus = FocusNode();
  SpeechRepository? _repository;
  String? _rolesRepoId;
  SpeechModelFamily _family = SpeechModelFamily.onlineTransducer;
  final _roles = <SpeechAssetRole, SpeechRepositoryFile?>{};
  var _loading = false;
  var _saving = false;
  String? _error;

  SpeechModelManifest? get _editing => widget.manifest;

  @override
  void initState() {
    super.initState();
    final manifest = _editing;
    _repo = TextEditingController(text: manifest?.sourceRepo ?? '');
    _title = TextEditingController(text: manifest?.title ?? '');
    _modelType = TextEditingController(text: manifest?.modelType ?? '');
    _languages = TextEditingController(
      text: manifest?.languages.join(', ') ?? '',
    );
    if (manifest != null) {
      _family = manifest.family;
      _rolesRepoId = manifest.sourceRepo;
      for (final asset in manifest.assets) {
        if (asset.role == SpeechAssetRole.extra) continue;
        _roles[asset.role] = SpeechRepositoryFile(
          path: asset.path,
          sizeBytes: asset.sizeBytes,
          sha256: asset.sha256,
        );
      }
    }
    if (_repo.text.isNotEmpty) unawaited(_loadRepository());
  }

  @override
  void dispose() {
    _repo.dispose();
    _title.dispose();
    _modelType.dispose();
    _languages.dispose();
    _repoFocus.dispose();
    _titleFocus.dispose();
    _modelTypeFocus.dispose();
    _languagesFocus.dispose();
    super.dispose();
  }

  Future<void> _loadRepository() async {
    if (_loading || _saving) return;
    final repo = _repo.text.trim();
    if (repo.isEmpty) {
      setState(
        () => _error = AppLocalizations.of(context).dictationRepositoryEmpty,
      );
      return;
    }
    setState(() {
      _loading = true;
      _repository = null;
      _error = null;
    });
    try {
      final repository = await widget.cubit.inspectRepository(repo);
      if (!mounted) return;
      setState(() {
        _repository = repository;
        // Сервер также принимает полные ссылки. В форме остаётся ровно тот
        // источник, к которому привязаны загруженные файлы и ревизия.
        _repo.text = repository.repoId;
        _loading = false;
        if (_rolesRepoId == repository.repoId) {
          // При обновлении сохраняем назначение роли, но не метаданные старой
          // ревизии. Исчезнувшая роль остаётся пустой до явного выбора.
          final byPath = {
            for (final file in repository.files)
              if (file.sizeBytes > 0) file.path: file,
          };
          _roles.updateAll((_, old) => byPath[old?.path]);
        } else {
          _rolesRepoId = repository.repoId;
          _family = guessSpeechFamily(repository.repoId, repository.files);
          _modelType.text = guessSpeechModelType(
            _family,
            repository.repoId,
            repository.files,
          );
          _title.text = repository.repoId.split('/').last;
          _languages.text = guessSpeechLanguages(repository.repoId).join(', ');
          _assignAuto();
        }
      });
    } on SpeechException catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = error.message;
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
    }
  }

  void _assignAuto() {
    final repository = _repository;
    if (repository == null) return;
    final assigned = autoAssignSpeechAssets(_family, repository.files);
    _roles
      ..clear()
      ..addAll(assigned);
  }

  void _setFamily(SpeechModelFamily family) {
    setState(() {
      _family = family;
      _modelType.text = guessSpeechModelType(
        family,
        _repository?.repoId ?? _repo.text,
        _repository?.files ?? const [],
      );
      _assignAuto();
    });
  }

  void _setRole(SpeechRepositoryFile file, SpeechAssetRole? role) {
    setState(() {
      for (final entry in _roles.entries) {
        if (entry.value?.path == file.path) {
          _roles[entry.key] = null;
        }
      }
      if (role != null) {
        _roles[role] = file;
      }
    });
  }

  SpeechModelManifest? _buildManifest() {
    final repository = _repository;
    if (_loading ||
        repository == null ||
        repository.repoId != _repo.text.trim()) {
      return null;
    }
    return buildSpeechManifest(
      id: _editing?.id ?? speechModelIdFor(repository.repoId, _roles),
      title: _title.text.trim().isEmpty
          ? repository.repoId.split('/').last
          : _title.text.trim(),
      repo: repository,
      family: _family,
      modelType: _modelType.text.trim(),
      languages: [
        for (final value in _languages.text.split(','))
          if (value.trim().isNotEmpty) value.trim(),
      ],
      roles: _roles,
    );
  }

  Future<void> _save() async {
    if (_loading || _saving) return;
    final manifest = _buildManifest();
    if (manifest == null) {
      setState(() {
        _error = AppLocalizations.of(context)
            .dictationMissingRoles(_missingRoles());
      });
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final cubit = widget.cubit;
    String? failure;
    try {
      await cubit.saveModel(manifest);
      failure = await cubit.installModel(manifest.id);
    } on Object catch (error) {
      failure = error is SpeechException ? error.message : '$error';
    }
    if (!mounted) return;
    if (failure == null) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _saving = false;
        _error = failure;
      });
    }
  }

  String _missingRoles() {
    final roles = <String>[];
    for (final role in _family.requiredRoles) {
      if (_roles[role] == null) roles.add(speechRoleLabel(role));
    }
    return roles.join(', ');
  }

  SpeechAssetRole? _roleOf(String path) {
    for (final entry in _roles.entries) {
      if (entry.value?.path == path) return entry.key;
    }
    return null;
  }

  List<SpeechRepositoryFile> get _visibleFiles {
    final files = _repository?.files ?? const <SpeechRepositoryFile>[];
    final relevant = [
      for (final file in files)
        if (file.sizeBytes > 0 &&
            (_roleOf(file.path) != null ||
                (!file.path.startsWith('test_wavs/') &&
                    (file.path.endsWith('.onnx') ||
                        file.path.endsWith('.txt') ||
                        file.path.endsWith('.json') ||
                        file.path.endsWith('.model') ||
                        file.path.endsWith('.vocab')))))
          file,
    ];
    if (relevant.isEmpty) {
      return [
        for (final file in files)
          if (file.sizeBytes > 0) file,
      ];
    }
    return relevant;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final manifest = _buildManifest();
    final media = MediaQuery.sizeOf(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    // На телефоне внешние поля меньше: диалог занимает почти всю ширину, но
    // не упирается в края и не прячется под экранной клавиатурой.
    final inset = media.width < AppLayout.formMaxWidth
        ? AppSpacing.md
        : AppSpacing.xxl;
    final maxHeight = math.min(
      AppLayout.dialogMaxHeight,
      math.max(0.0, media.height - keyboard - inset * 2),
    );
    // Ниже высоты диалога клавиатура может не оставить места заголовку и
    // кнопкам. Прокручиваем диалог целиком и не меняем раскладку при её
    // открытии, иначе поле в фокусе пересоздаётся.
    final wholeScrollByHeight = media.height < AppLayout.dialogMaxHeight;
    return Dialog(
      insetPadding: EdgeInsets.all(inset),
      // Обрезаем прокрутку и её полосу по скруглению диалога: иначе на
      // низком экране полоса выходит за угол фона.
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: AppLayout.modelPickerWidth,
          maxHeight: maxHeight,
        ),
        child: SizedBox(
          width: double.infinity,
          child: LayoutBuilder(
            builder: (context, dialog) {
              // Порог считается по ширине самого диалога, а не окна: на
              // планшете с большими полями три колонки всё равно не нужны.
              final stacked = dialog.maxWidth < AppLayout.formMaxWidth;
              final horizontal = stacked ? AppSpacing.lg : AppSpacing.xl;
              final title = Padding(
                padding: EdgeInsets.fromLTRB(
                  horizontal,
                  AppSpacing.lg,
                  horizontal,
                  AppSpacing.sm,
                ),
                child: Text(
                  _editing == null
                      ? l10n.dictationAddFromHuggingFace
                      : l10n.dictationEditModelTitle,
                  style: Theme.of(context).textTheme.titleLarge,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              );
              final actions = Padding(
                padding: EdgeInsets.fromLTRB(
                  horizontal,
                  AppSpacing.sm,
                  horizontal,
                  AppSpacing.lg,
                ),
                child: OverflowBar(
                  alignment: MainAxisAlignment.end,
                  overflowAlignment: OverflowBarAlignment.end,
                  spacing: AppSpacing.sm,
                  overflowSpacing: AppSpacing.sm,
                  children: [
                    TextButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(),
                      child: Text(
                        l10n.commonCancel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    FilledButton.icon(
                      onPressed: _saving || manifest == null ? null : _save,
                      icon: const Icon(Icons.download_outlined, size: 18),
                      label: Text(
                        l10n.dictationSaveAndDownload,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              );
              final fields = _buildFields(l10n, stacked: stacked);
              if (stacked || wholeScrollByHeight) {
                return SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      title,
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: horizontal),
                        child: fields,
                      ),
                      const SizedBox(height: AppSpacing.md),
                      Padding(
                        padding: EdgeInsets.symmetric(horizontal: horizontal),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: _buildScrollableFiles(
                            context,
                            l10n,
                            stacked: stacked,
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      actions,
                    ],
                  ),
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  title,
                  Flexible(
                    child: LayoutBuilder(
                      builder: (context, body) {
                        // При малой высоте (например, открыта экранная
                        // клавиатура) форма и список прокручиваются вместе.
                        final scrollBody =
                            stacked ||
                            !body.hasBoundedHeight ||
                            body.maxHeight < AppSpacing.xxl * 11;
                        if (scrollBody) {
                          return SingleChildScrollView(
                            padding: EdgeInsets.fromLTRB(
                              horizontal,
                              0,
                              horizontal,
                              AppSpacing.md,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                fields,
                                const SizedBox(height: AppSpacing.md),
                                ..._buildScrollableFiles(
                                  context,
                                  l10n,
                                  stacked: stacked,
                                ),
                              ],
                            ),
                          );
                        }
                        return Padding(
                          padding: EdgeInsets.fromLTRB(
                            horizontal,
                            0,
                            horizontal,
                            AppSpacing.md,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              fields,
                              const SizedBox(height: AppSpacing.md),
                              ..._buildSplitFiles(
                                context,
                                l10n,
                                stacked: stacked,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  actions,
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  Widget _buildFields(AppLocalizations l10n, {required bool stacked}) {
    final editable = _repository != null && !_loading && !_saving;
    final family = _FamilyField(
      l10n: l10n,
      enabled: editable,
      family: _family,
      onSelected: _selectFamily,
    );
    final modelType = AppTextField(
      controller: _modelType,
      focusNode: _modelTypeFocus,
      label: l10n.dictationModelType,
      enabled: editable,
    );
    final languages = AppTextField(
      controller: _languages,
      focusNode: _languagesFocus,
      label: l10n.dictationLanguages,
      enabled: editable,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _RepositoryField(
          l10n: l10n,
          controller: _repo,
          focusNode: _repoFocus,
          loading: _loading,
          saving: _saving,
          onChanged: () => setState(() {
            _repository = null;
            _error = null;
          }),
          onLoad: () => unawaited(_loadRepository()),
        ),
        const SizedBox(height: AppSpacing.md),
        if (stacked) ...[
          family,
          const SizedBox(height: AppSpacing.sm),
          modelType,
          const SizedBox(height: AppSpacing.sm),
          languages,
        ] else
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Название семейства длиннее остальных значений: колонка шире,
              // иначе плавающая подпись и значение обрезаются.
              Expanded(flex: 2, child: family),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: modelType),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: languages),
            ],
          ),
        const SizedBox(height: AppSpacing.sm),
        AppTextField(
          controller: _title,
          focusNode: _titleFocus,
          label: l10n.dictationModelTitle,
          enabled: editable,
        ),
        if (_error case final error?) ...[
          const SizedBox(height: AppSpacing.sm),
          AppBanner(
            margin: EdgeInsets.zero,
            tone: AppTone.danger,
            icon: Icons.error_outline,
            message: error,
          ),
        ],
      ],
    );
  }

  void _selectFamily(SpeechModelFamily? family) {
    if (family != null) _setFamily(family);
  }

  List<Widget> _buildScrollableFiles(
    BuildContext context,
    AppLocalizations l10n, {
    required bool stacked,
  }) {
    if (_loading) return const [LinearProgressIndicator()];
    if (_repository == null) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
          child: Center(
            child: Text(
              l10n.dictationLoadFiles,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ];
    }
    return [
      _FileList(
        l10n: l10n,
        files: _visibleFiles,
        enabled: !_loading && !_saving,
        stacked: stacked,
        shrinkWrap: true,
        roleOf: _roleOf,
        onRoleChanged: _setRole,
      ),
      const SizedBox(height: AppSpacing.sm),
      _MissingStatus(l10n: l10n, missing: _missingRoles()),
    ];
  }

  List<Widget> _buildSplitFiles(
    BuildContext context,
    AppLocalizations l10n, {
    required bool stacked,
  }) {
    if (_loading) return const [LinearProgressIndicator()];
    if (_repository == null) {
      return [
        Expanded(
          child: Center(
            child: Text(
              l10n.dictationLoadFiles,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ];
    }
    return [
      Expanded(
        child: _FileList(
          l10n: l10n,
          files: _visibleFiles,
          enabled: !_loading && !_saving,
          stacked: stacked,
          shrinkWrap: false,
          roleOf: _roleOf,
          onRoleChanged: _setRole,
        ),
      ),
      const SizedBox(height: AppSpacing.sm),
      _MissingStatus(l10n: l10n, missing: _missingRoles()),
    ];
  }
}

class _RepositoryField extends StatelessWidget {
  const _RepositoryField({
    required this.l10n,
    required this.controller,
    required this.focusNode,
    required this.loading,
    required this.saving,
    required this.onChanged,
    required this.onLoad,
  });

  final AppLocalizations l10n;
  final TextEditingController controller;
  final FocusNode focusNode;
  final bool loading;
  final bool saving;
  final VoidCallback onChanged;
  final VoidCallback onLoad;

  @override
  Widget build(BuildContext context) {
    final busy = loading || saving;
    return AppTextField(
      controller: controller,
      focusNode: focusNode,
      label: l10n.dictationRepository,
      hint: 'csukuangfj/sherpa-onnx-whisper-tiny',
      enabled: !busy,
      onChanged: (_) => onChanged(),
      onSubmitted: (_) => onLoad(),
      suffix: IconButton(
        tooltip: l10n.dictationLoadFiles,
        onPressed: busy ? null : onLoad,
        icon: loading
            ? const SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.search),
      ),
    );
  }
}

class _FamilyField extends StatelessWidget {
  const _FamilyField({
    required this.l10n,
    required this.enabled,
    required this.family,
    required this.onSelected,
  });

  final AppLocalizations l10n;
  final bool enabled;
  final SpeechModelFamily family;
  final ValueChanged<SpeechModelFamily?> onSelected;

  @override
  Widget build(BuildContext context) => Material(
    type: MaterialType.transparency,
    child: DropdownMenu<SpeechModelFamily>(
      expandedInsets: EdgeInsets.zero,
      requestFocusOnTap: false,
      enableFilter: false,
      selectOnly: true,
      enabled: enabled,
      label: Text(
        l10n.dictationModelFamily,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      initialSelection: family,
      dropdownMenuEntries: [
        for (final family in supportedSpeechFamilies)
          DropdownMenuEntry(
            value: family,
            label: speechFamilyLabel(l10n, family),
          ),
      ],
      onSelected: enabled ? onSelected : null,
    ),
  );
}

class _FileList extends StatelessWidget {
  const _FileList({
    required this.l10n,
    required this.files,
    required this.enabled,
    required this.stacked,
    required this.shrinkWrap,
    required this.roleOf,
    required this.onRoleChanged,
  });

  final AppLocalizations l10n;
  final List<SpeechRepositoryFile> files;
  final bool enabled;
  final bool stacked;
  final bool shrinkWrap;
  final SpeechAssetRole? Function(String path) roleOf;
  final void Function(SpeechRepositoryFile file, SpeechAssetRole? role)
  onRoleChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHigh,
        borderRadius: AppRadius.mdAll,
      ),
      child: ClipRRect(
        borderRadius: AppRadius.mdAll,
        child: ListView.separated(
          shrinkWrap: shrinkWrap,
          physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
          padding: const EdgeInsets.all(AppSpacing.sm),
          itemCount: files.length,
          separatorBuilder: (_, _) => const SizedBox(height: AppSpacing.sm),
          itemBuilder: (context, index) => _FileTile(
            l10n: l10n,
            file: files[index],
            enabled: enabled,
            stacked: stacked,
            role: roleOf(files[index].path),
            onRoleChanged: (role) => onRoleChanged(files[index], role),
          ),
        ),
      ),
    );
  }
}

class _FileTile extends StatelessWidget {
  const _FileTile({
    required this.l10n,
    required this.file,
    required this.enabled,
    required this.stacked,
    required this.role,
    required this.onRoleChanged,
  });

  final AppLocalizations l10n;
  final SpeechRepositoryFile file;
  final bool enabled;
  final bool stacked;
  final SpeechAssetRole? role;
  final ValueChanged<SpeechAssetRole?> onRoleChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selected = role == SpeechAssetRole.extra
        ? 'ignore'
        : role?.name ?? 'ignore';
    final select = AppSelect<String>(
      value: selected,
      entries: [
        AppSelectEntry(value: 'ignore', label: l10n.dictationRoleIgnore),
        for (final item in SpeechAssetRole.values)
          if (item != SpeechAssetRole.extra)
            AppSelectEntry(value: item.name, label: speechRoleLabel(item)),
      ],
      onChanged: enabled
          ? (value) => onRoleChanged(
              value == 'ignore' ? null : SpeechAssetRole.values.byName(value),
            )
          : null,
    );
    final label = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          file.path,
          maxLines: stacked ? 2 : 1,
          overflow: TextOverflow.ellipsis,
        ),
        Text(
          formatByteSize(file.sizeBytes),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          label,
          const SizedBox(height: AppSpacing.xs),
          select,
        ],
      );
    }
    return Row(
      children: [
        Expanded(child: label),
        const SizedBox(width: AppSpacing.md),
        SizedBox(width: AppLayout.selectWidth, child: select),
      ],
    );
  }
}

class _MissingStatus extends StatelessWidget {
  const _MissingStatus({required this.l10n, required this.missing});

  final AppLocalizations l10n;
  final String missing;

  @override
  Widget build(BuildContext context) {
    final text = missing.isEmpty
        ? l10n.dictationReadyToDownload
        : l10n.dictationMissingRoles(missing);
    final theme = Theme.of(context);
    return Tooltip(
      message: text,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: missing.isEmpty
              ? theme.colorScheme.primary
              : theme.colorScheme.error,
        ),
      ),
    );
  }
}
