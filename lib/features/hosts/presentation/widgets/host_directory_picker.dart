import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/hosts/presentation/bloc/host_browser_cubit.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/domain/host_directory.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/util/workspace_path.dart';

/// Результат выбора папки на Host.
///
/// `path == null` — пользователь очистил выбор и хочет вернуться к папке хоста
/// по умолчанию. Отмена диалога возвращает null, а не этот объект.
final class HostDirectorySelection {
  const HostDirectorySelection(this.path);

  final String? path;
}

/// Открывает файловый менеджер выбранного Host.
///
/// Начальная папка: [initialPath], затем папка хоста по умолчанию, затем дом.
/// Путь можно ввести вручную, подняться на уровень выше или войти в каталог
/// нажатием. Подтверждается то, что видно в поле пути: папку, которую Host
/// ещё не может прочитать (её создадут позже), тоже можно выбрать. Скрытые
/// записи фильтруются настройкой устройства; она читается при открытии и
/// сохраняется при переключении.
///
/// [hostsApi] обязателен: overlay диалога лежит выше `ProfileScope`, поэтому
/// API профиля передаёт вызывающий экран. Если брать его внутри builder, при
/// удалённом профиле диалог показывал бы файлы встроенного локального агента.
///
/// [allowClear] добавляет действие «Сбросить»: оно возвращает
/// `HostDirectorySelection(null)`, то есть чат снова использует папку хоста.
Future<HostDirectorySelection?> showHostDirectoryPicker(
  BuildContext context, {
  required Host host,
  required HostsApi hostsApi,
  String? initialPath,
  bool allowClear = false,
}) => showDialog<HostDirectorySelection>(
  context: context,
  builder: (_) => HostDirectoryPickerDialog(
    host: host,
    hostsApi: hostsApi,
    initialPath: initialPath,
    allowClear: allowClear,
  ),
);

/// Диалог навигации по каталогам Host.
///
/// Состояния соответствуют правилам UI: загрузка, ошибка с повтором, пустой
/// каталог, каталог без видимых записей и список. Недоступная запись остаётся
/// в списке с замком: пользователь видит, что она есть, но не может войти.
///
/// Поле пути — источник истины для подтверждения. После ошибки оно сохраняет
/// введённый путь, а не откатывается к прошлому каталогу: иначе кнопка
/// «Выбрать эту папку» возвращала бы не то, что видит пользователь.
class HostDirectoryPickerDialog extends StatefulWidget {
  const HostDirectoryPickerDialog({
    required this.host,
    required this.hostsApi,
    this.initialPath,
    this.allowClear = false,
    super.key,
  });

  final Host host;

  /// API того профиля, из которого открыт диалог.
  final HostsApi hostsApi;

  final String? initialPath;
  final bool allowClear;

  @override
  State<HostDirectoryPickerDialog> createState() =>
      _HostDirectoryPickerDialogState();
}

class _HostDirectoryPickerDialogState extends State<HostDirectoryPickerDialog> {
  late final _path = TextEditingController(text: _initialPath)
    ..addListener(_onPathChanged);
  HostDirectory? _directory;
  bool _loading = true;
  String? _error;

  /// Скрывать записи, начинающиеся с точки. Значение по умолчанию совпадает
  /// с настройкой интерфейса: пока она не прочитана, список безопаснее.
  bool _hideHidden = true;

  /// Пустое ли поле пути. Кнопка подтверждения зависит только от этого
  /// признака, поэтому перестраиваем диалог при его смене, а не на каждый
  /// символ: список под полем не должен перерисовываться при вводе.
  var _pathEmpty = false;

  /// Номер последнего запроса: ответ на старый путь не должен перебить новый.
  var _request = 0;

  /// Начальная папка до первого ответа Host. Символ `~` раскроет сам Host.
  String get _initialPath {
    final explicit = widget.initialPath?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    return configuredHostWorkspace(widget.host) ?? '~';
  }

  @override
  void initState() {
    super.initState();
    unawaited(_loadHidden());
    unawaited(_load(_initialPath));
  }

  /// Читает настройку устройства один раз при открытии. Отдельный кубит здесь
  /// не нужен: диалог модальный, а настройки читаются из того же хранилища.
  Future<void> _loadHidden() async {
    if (!getIt.isRegistered<ClientSettings>()) return;
    final value = await readHideHiddenHostEntries(getIt<ClientSettings>());
    if (!mounted) return;
    setState(() => _hideHidden = value);
  }

  /// Применяет фильтр сразу и сохраняет его для следующего открытия.
  void _setHideHidden(bool value) {
    setState(() => _hideHidden = value);
    if (!getIt.isRegistered<ClientSettings>()) return;
    unawaited(writeHideHiddenHostEntries(getIt<ClientSettings>(), value));
  }

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  /// Перестраивает диалог только при смене заполненности поля пути: от неё
  /// зависит доступность кнопки подтверждения.
  void _onPathChanged() {
    final empty = _path.text.trim().isEmpty;
    if (!mounted || empty == _pathEmpty) return;
    setState(() => _pathEmpty = empty);
  }

  Future<void> _load(String path) async {
    final request = ++_request;
    final value = path.trim();
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final directory = await widget.hostsApi.browseDirectory(
        widget.host.id,
        path: value.isEmpty ? null : value,
      );
      if (!mounted || request != _request) return;
      setState(() {
        _directory = directory;
        _loading = false;
        _path.text = directory.path;
      });
    } on AgentApiException catch (error) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = _errorText(AppLocalizations.of(context), error);
      });
    } on Object {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = AppLocalizations.of(context).hostDirectoryFailed;
      });
    }
  }

  void _selectEntry(HostDirEntry entry) {
    if (!entry.isDirectory || !entry.isReadable) return;
    unawaited(_load(entry.path));
  }

  String? get _parent => _directory?.parent;

  /// Что подтвердит кнопка выбора: поле пути, а если оно пустое — загруженный
  /// каталог. Поле важнее: пользователь видит и правит именно его.
  String? get _selectedPath {
    final typed = _path.text.trim();
    return typed.isNotEmpty ? typed : _directory?.path;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final hideHidden = _hideHidden;
    final media = MediaQuery.sizeOf(context);
    final width = math.min<double>(
      AppLayout.modelPickerWidth,
      math.max(0, media.width - AppSpacing.xl * 2),
    );
    final height = math.min<double>(
      AppLayout.dialogMaxHeight,
      math.max(0, media.height * 0.72),
    );
    final directory = _directory;
    final entries = directory == null
        ? const <HostDirEntry>[]
        : [
            for (final entry in directory.entries)
              if (!hideHidden || !entry.isHidden) entry,
          ];
    final hiddenFiltered =
        directory != null && entries.isEmpty && directory.entries.isNotEmpty;
    final canConfirm = !_loading && _selectedPath != null;
    return AlertDialog(
      title: Text(
        l10n.hostDirectoryTitle(hostDisplayName(widget.host, l10n)),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      contentPadding: const EdgeInsets.only(
        left: AppSpacing.xl,
        top: AppSpacing.lg,
        right: AppSpacing.xl,
      ),
      content: SizedBox(
        width: width,
        height: height,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                IconButton(
                  tooltip: l10n.hostDirectoryUp,
                  icon: const Icon(Icons.arrow_upward),
                  onPressed: _loading || _parent == null
                      ? null
                      : () => unawaited(_load(_parent!)),
                ),
                Expanded(
                  child: AppTextField(
                    controller: _path,
                    hint: l10n.hostDirectoryPathHint,
                    mono: true,
                    enabled: !_loading,
                    onSubmitted: (value) => unawaited(_load(value)),
                    suffix: IconButton(
                      tooltip: l10n.hostDirectoryGo,
                      icon: const Icon(Icons.arrow_forward),
                      onPressed: _loading
                          ? null
                          : () => unawaited(_load(_path.text)),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: l10n.hostDirectoryRefresh,
                  icon: const Icon(Icons.refresh),
                  // Перечитываем то, что видно в поле пути: после ошибки это
                  // введённый пользователем путь, а не прошлый каталог.
                  onPressed: _loading
                      ? null
                      : () => unawaited(_load(_path.text)),
                ),
                IconButton(
                  tooltip: hideHidden
                      ? l10n.hostDirectoryShowHidden
                      : l10n.hostDirectoryHideHidden,
                  icon: Icon(
                    hideHidden
                        ? Icons.visibility_off_outlined
                        : Icons.visibility_outlined,
                  ),
                  onPressed: () => _setHideHidden(!hideHidden),
                ),
              ],
            ),
            if (directory != null) ...[
              const SizedBox(height: AppSpacing.xs),
              _PathCrumbs(
                path: directory.path,
                windows: widget.host.os == HostOs.windows,
                onSelected: _loading ? null : (path) => unawaited(_load(path)),
              ),
            ],
            if (_loading) const LinearProgressIndicator(),
            if (_error case final error?) ...[
              const SizedBox(height: AppSpacing.sm),
              AppBanner(
                tone: AppTone.danger,
                icon: Icons.error_outline,
                message: error,
                margin: EdgeInsets.zero,
                action: TextButton(
                  onPressed: () => unawaited(_load(_path.text)),
                  child: Text(l10n.commonRetry),
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            Expanded(
              child: _DirectoryBody(
                l10n: l10n,
                directory: directory,
                entries: entries,
                hiddenFiltered: hiddenFiltered,
                hideHidden: hideHidden,
                loading: _loading,
                error: _error,
                onShowHidden: () => _setHideHidden(false),
                onOpen: _selectEntry,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        if (widget.allowClear)
          TextButton(
            onPressed: () =>
                Navigator.pop(context, const HostDirectorySelection(null)),
            child: Text(l10n.hostDirectoryClear),
          ),
        FilledButton(
          // Подтверждаем видимый путь, а не только успешно прочитанный каталог:
          // так можно задать папку, которую хост ещё не создал. Если после
          // ошибки отдавать прошлый каталог, выбор разойдётся с полем пути.
          onPressed: canConfirm
              ? () {
                  final path = _selectedPath;
                  if (path == null) return;
                  Navigator.pop(context, HostDirectorySelection(path));
                }
              : null,
          child: Text(l10n.hostDirectorySelect),
        ),
      ],
    );
  }

  String _errorText(AppLocalizations l10n, AgentApiException error) =>
      switch (error.code) {
        'permission_denied' => l10n.hostDirectoryPermissionDenied,
        'path_not_found' => l10n.hostDirectoryNotFound,
        'not_a_directory' => l10n.hostDirectoryNotDirectory,
        'host_unavailable' => l10n.hostDirectoryHostUnavailable,
        'host_timeout' => l10n.hostDirectoryTimeout,
        _ => l10n.hostDirectoryFailed,
      };
}

/// Тело диалога: загрузка, пустые состояния и список записей каталога.
class _DirectoryBody extends StatelessWidget {
  const _DirectoryBody({
    required this.l10n,
    required this.directory,
    required this.entries,
    required this.hiddenFiltered,
    required this.hideHidden,
    required this.loading,
    required this.error,
    required this.onShowHidden,
    required this.onOpen,
  });

  final AppLocalizations l10n;
  final HostDirectory? directory;
  final List<HostDirEntry> entries;
  final bool hiddenFiltered;
  final bool hideHidden;
  final bool loading;
  final String? error;
  final VoidCallback onShowHidden;
  final ValueChanged<HostDirEntry> onOpen;

  @override
  Widget build(BuildContext context) {
    final directory = this.directory;
    if (directory == null) {
      if (loading) {
        return const Center(child: CircularProgressIndicator());
      }
      return AppEmptyState(
        icon: Icons.folder_off_outlined,
        title: l10n.hostDirectoryFailed,
        // Общая ошибка уже видна в заголовке: не повторяем её дважды.
        message: error == l10n.hostDirectoryFailed ? null : error,
      );
    }
    if (entries.isEmpty) {
      return AppEmptyState(
        icon: hiddenFiltered
            ? Icons.visibility_off_outlined
            : Icons.folder_open_outlined,
        title: hiddenFiltered
            ? l10n.hostDirectoryNoVisible
            : l10n.hostDirectoryEmpty,
        message: hiddenFiltered
            ? l10n.hostDirectoryNoVisibleHint
            : l10n.hostDirectoryEmptyHint,
        action: hiddenFiltered && hideHidden
            ? TextButton(
                onPressed: onShowHidden,
                child: Text(l10n.hostDirectoryShowHidden),
              )
            : null,
      );
    }
    return ListView.builder(
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        final canOpen = entry.isDirectory && entry.isReadable;
        final locked = entry.isDirectory && !entry.isReadable;
        final tile = ListTile(
          dense: true,
          enabled: canOpen,
          leading: Icon(
            entry.isDirectory
                ? entry.isLink
                      ? Icons.folder_shared_outlined
                      : Icons.folder_outlined
                : Icons.insert_drive_file_outlined,
            color: locked ? Theme.of(context).colorScheme.error : null,
          ),
          title: Text(entry.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: locked
              ? Text(
                  l10n.hostDirectoryNoAccess,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                )
              : null,
          trailing: entry.isDirectory
              ? Icon(
                  entry.isReadable ? Icons.chevron_right : Icons.lock_outline,
                )
              : null,
          onTap: canOpen ? () => onOpen(entry) : null,
        );
        if (!locked) return tile;
        return Tooltip(
          message: l10n.hostDirectoryNoAccess,
          waitDuration: const Duration(milliseconds: 600),
          child: tile,
        );
      },
    );
  }
}

/// Кликабельные сегменты пути над списком. Длинный путь прокручивается
/// горизонтально и не переносит строку на вторую линию.
class _PathCrumbs extends StatelessWidget {
  const _PathCrumbs({
    required this.path,
    required this.windows,
    required this.onSelected,
  });

  final String path;
  final bool windows;
  final ValueChanged<String>? onSelected;

  @override
  Widget build(BuildContext context) {
    final crumbs = _crumbs(path, windows: windows);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var index = 0; index < crumbs.length; index++) ...[
            if (index > 0)
              Text(
                '/',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            TextButton(
              onPressed: onSelected == null
                  ? null
                  : () => onSelected!(crumbs[index].path),
              child: Text(
                crumbs[index].label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// Сегменты пути для POSIX и Windows. Корень — отдельная запись: `/`, `C:`
  /// или общая папка `//server/share`. Путь приходит от Host уже каноническим.
  static List<({String label, String path})> _crumbs(
    String path, {
    required bool windows,
  }) {
    final normalized = path.replaceAll(r'\', '/');
    final result = <({String label, String path})>[];
    var rest = normalized;
    var prefix = '/';
    if (windows) {
      final share = RegExp(r'^//([^/]+)/([^/]+)(?:(/.*))?$')
          .firstMatch(normalized);
      if (share != null) {
        // `//server` — не путь: первый сегмент общей папки включает имя
        // ресурса, иначе крошка увела бы в локальный корень.
        prefix = '//${share.group(1)}/${share.group(2)}';
        rest = share.group(3) ?? '';
        result.add((label: prefix, path: prefix));
      }
    }
    final parts = rest.split('/').where((part) => part.isNotEmpty).toList();
    if (result.isEmpty) {
      if (parts.isEmpty) return const [];
      if (windows && RegExp(r'^[A-Za-z]:$').hasMatch(parts.first)) {
        final drive = parts.removeAt(0);
        prefix = '$drive/';
        result.add((label: drive, path: prefix));
      } else {
        result.add((label: '/', path: '/'));
      }
    }
    for (final part in parts) {
      prefix = prefix.endsWith('/') ? '$prefix$part' : '$prefix/$part';
      result.add((label: part, path: prefix));
    }
    return result;
  }
}
