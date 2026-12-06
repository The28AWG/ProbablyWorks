import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:qr_flutter/qr_flutter.dart';

/// Диалог «Добавить с телефона»: выбор чатов, QR, короткий код и срок ссылки.
///
/// Секрет ссылки находится во фрагменте URL, поэтому диалог не показывает его
/// отдельно: пользователь сканирует QR или открывает ссылку вручную. Короткий
/// код нужен для визуальной сверки — подменённый QR приведёт в другое окно, и
/// коды на телефоне и компьютере не совпадут.
///
/// В режиме deposit диалог сначала даёт выбрать чаты, в которые телефону
/// разрешено положить контекст. Список проверяет сервер, а телефон видит
/// только эти чаты: так ссылка не открывает запись во всю историю.
class CompanionUploadDialog extends StatefulWidget {
  const CompanionUploadDialog({
    this.grant,
    this.currentChatId = '',
    this.targets = const [],
    this.deposit = true,
    this.create,
    this.revoke,
    this.closedGrants,
    this.receivedUploads,
    super.key,
  }) : assert(grant != null || create != null);

  /// Готовое окно. Нужен для обратной совместимости и тестов: в обычном
  /// сценарии окно создаёт сам диалог после выбора чатов.
  final CompanionUploadGrant? grant;

  /// Чат, из которого открыли диалог. Он выбран первым по умолчанию.
  final String currentChatId;

  /// Чаты, которые можно разрешить телефону.
  final List<CompanionUploadChat> targets;

  /// Нужен ли режим цитаты с выбором чатов.
  ///
  /// `false` — прежний режим одного черновика. Сервер открывает deposit только
  /// для основных чатов, поэтому боковая ветка и скрытый субагент сохраняют
  /// старое поведение, а не получают отказ при создании окна.
  final bool deposit;

  /// Создаёт окно для выбранных чатов. Null — готовое окно уже передано.
  final Future<CompanionUploadGrant?> Function(List<String> chatIds)? create;

  /// Закрывает окно при отмене или закрытии диалога.
  final Future<void> Function(String grantId)? revoke;

  /// Закрытия окна с сервера. По событию для текущего окна диалог закрывается:
  /// ссылка больше не действует, и показывать её дальше вредно.
  final Stream<CompanionGrantClosed>? closedGrants;

  /// Материал, принятый в один из разрешённых чатов.
  ///
  /// Нужен, чтобы показать, куда попал контекст, даже если целевой чат не
  /// открыт на этом экране.
  final Stream<CompanionUploadReceived>? receivedUploads;

  @override
  State<CompanionUploadDialog> createState() => _CompanionUploadDialogState();
}

class _CompanionUploadDialogState extends State<CompanionUploadDialog> {
  Timer? _timer;
  StreamSubscription<CompanionGrantClosed>? _closedSub;
  StreamSubscription<CompanionUploadReceived>? _receivedSub;
  CompanionUploadGrant? _grant;
  CompanionUploadReceived? _received;
  late Set<String> _selected;
  Duration _left = Duration.zero;
  bool _creating = false;
  bool _closed = false;
  bool _depositDowngraded = false;
  String? _error;

  /// Чат, из которого открыли диалог.
  ///
  /// Сервер всегда включает его первым в список целей, поэтому снять его в UI
  /// нельзя: иначе чипы обещали бы меньшую область записи, чем выдаёт ссылка.
  String get _requiredChatId => widget.currentChatId.isNotEmpty
      ? widget.currentChatId
      : (widget.targets.isEmpty ? '' : widget.targets.first.id);

  @override
  void initState() {
    super.initState();
    _grant = widget.grant;
    final first = _requiredChatId;
    _selected = {if (first.isNotEmpty) first};
    _closedSub = widget.closedGrants?.listen((event) {
      if (event.grantId != _grant?.id) return;
      _closed = true;
      if (!mounted) return;
      Navigator.of(context).maybePop();
    });
    _receivedSub = widget.receivedUploads?.listen((event) {
      if (event.grantId != _grant?.id) return;
      if (!mounted) return;
      setState(() => _received = event);
    });
    final grant = _grant;
    if (grant != null) _startTimer(grant);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _closedSub?.cancel();
    _receivedSub?.cancel();
    // Окно не должно переживать диалог: телефон, который ещё не открыл
    // ссылку, не получит доступ после закрытия. Ошибка отзыва не важна —
    // окно всё равно истечёт само.
    final grant = _grant;
    if (!_closed && grant != null) unawaited(_revoke(grant.id));
    super.dispose();
  }

  void _startTimer(CompanionUploadGrant grant) {
    _timer?.cancel();
    _left = _remaining(grant);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      final grant = _grant;
      if (grant == null) return;
      final left = _remaining(grant);
      if (left == Duration.zero) {
        _timer?.cancel();
        _timer = null;
        // Ссылка истекла по часам этого экрана: дальше показывать QR нечего.
        if (mounted) Navigator.of(context).maybePop();
        return;
      }
      if (mounted) setState(() => _left = left);
    });
  }

  Duration _remaining(CompanionUploadGrant grant) {
    final left = grant.expiresAt.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  String _clock(Duration value) {
    final minutes = value.inMinutes;
    final seconds = value.inSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  Future<void> _revoke(String grantId) async {
    try {
      await widget.revoke?.call(grantId);
    } on Object {
      // Окно истечёт само: неудачный отзыв не должен ломать закрытие.
    }
  }

  /// Создаёт окно для выбранных чатов и переходит к QR.
  Future<void> _createGrant() async {
    final create = widget.create;
    if (create == null || _creating || _selected.isEmpty) return;
    setState(() {
      _creating = true;
      _error = null;
      _received = null;
      _depositDowngraded = false;
    });
    try {
      final grant = await create(_selected.toList());
      if (!mounted) {
        // Диалог закрыли, пока сервер создавал окно. Без отзыва оно
        // осталось бы висеть до истечения срока.
        if (grant != null) unawaited(_revoke(grant.id));
        return;
      }
      if (grant == null) {
        setState(() {
          _creating = false;
          _error = AppLocalizations.of(context).companionFailed;
        });
        return;
      }
      setState(() {
        _grant = grant;
        _creating = false;
        _closed = false;
        // Старый демон не знает deposit: окно всё равно откроется, но только
        // для текущего чата. Молча подменять цель нельзя — пользователь
        // выбрал несколько чатов.
        _depositDowngraded =
            widget.deposit && grant.mode != CompanionUploadMode.deposit;
      });
      _startTimer(grant);
    } on Object {
      if (!mounted) return;
      setState(() {
        _creating = false;
        _error = AppLocalizations.of(context).companionFailed;
      });
    }
  }

  /// Возвращает диалог к выбору чатов: старый QR больше не должен действовать.
  Future<void> _changeTargets() async {
    final grant = _grant;
    if (grant == null) return;
    _timer?.cancel();
    _timer = null;
    // Сначала убираем окно из состояния, потом отзываем: сервер пришлёт
    // companionGrantClosed, и диалог не должен закрыться вместо возврата к
    // выбору чатов.
    setState(() {
      _grant = null;
      _closed = true;
      _error = null;
      _received = null;
      _depositDowngraded = false;
    });
    await _revoke(grant.id);
  }

  void _toggleTarget(String id) {
    if (_creating) return;
    // Открытый чат сервер добавляет первым при любом списке: убрать его из
    // выбора нельзя, иначе ссылка всё равно получит к нему доступ.
    if (id == _requiredChatId) return;
    setState(() {
      if (_selected.contains(id)) {
        // Один чат должен остаться: окно без цели некуда положить контекст.
        if (_selected.length > 1) _selected.remove(id);
      } else {
        _selected.add(id);
      }
    });
  }

  /// Указывает ли ссылка только на этот компьютер.
  ///
  /// Демон по умолчанию слушает loopback: QR откроется в браузере на том же
  /// компьютере, но не на телефоне. Диалог объясняет это до сканирования.
  static bool _isLoopback(Uri? uri) {
    final host = uri?.host;
    return host == '127.0.0.1' ||
        host == 'localhost' ||
        host == '::1' ||
        host == '[::1]';
  }

  @override
  Widget build(BuildContext context) {
    final grant = _grant;
    if (grant == null) {
      // ignore: avoid-returning-widgets, часть диалога зависит от его состояния и не переиспользуется
      return _buildSetup(context);
    }
    // ignore: avoid-returning-widgets, часть диалога зависит от его состояния и не переиспользуется
    return _buildGrant(context, grant);
  }

  Widget _buildSetup(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final targets = widget.targets.isEmpty && widget.currentChatId.isNotEmpty
        ? [
            CompanionUploadChat(
              id: widget.currentChatId,
              title: widget.currentChatId,
            ),
          ]
        : widget.targets;
    return AlertDialog(
      title: Text(
        widget.deposit ? l10n.companionDepositTitle : l10n.companionTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 380,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.deposit ? l10n.companionDepositHint : l10n.companionHint,
                style: theme.textTheme.bodyMedium,
              ),
              if (widget.deposit) ...[
                const SizedBox(height: AppSpacing.md),
                Text(
                  l10n.companionChooseChats,
                  style: theme.textTheme.labelLarge,
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionChooseChatsHint,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: [
                    for (final chat in targets)
                      FilterChip(
                        selected: _selected.contains(chat.id),
                        onSelected: (_) => _toggleTarget(chat.id),
                        avatar: const Icon(Icons.forum_outlined, size: 16),
                        label: ConstrainedBox(
                          constraints: const BoxConstraints(
                            maxWidth: AppLayout.attachmentChipMaxWidth,
                          ),
                          child: Text(
                            chat.title.isEmpty ? chat.id : chat.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ),
                  ],
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: AppSpacing.sm),
                Text(
                  _error!,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.companionClose),
        ),
        FilledButton.icon(
          onPressed: _creating || _selected.isEmpty || widget.create == null
              ? null
              : _createGrant,
          icon: _creating
              ? const SizedBox.square(
                  dimension: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.qr_code_2_outlined),
          label: Text(l10n.companionShowQr),
        ),
      ],
    );
  }

  /// Заголовок чата из окна: id остаётся запасным вариантом для старого
  /// сервера, который не присылает список целей.
  String _chatTitle(CompanionUploadGrant grant, String chatId) {
    for (final chat in grant.chats) {
      if (chat.id != chatId) continue;
      return chat.title.isEmpty ? chat.id : chat.title;
    }
    return chatId;
  }

  Widget _buildGrant(BuildContext context, CompanionUploadGrant grant) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final base = Uri.tryParse(grant.url);
    final reachability = base == null
        ? grant.url
        : '${base.scheme}://${base.authority}';
    final deposit = grant.mode == CompanionUploadMode.deposit;
    final chatNames = grant.chats
        .map((chat) => chat.title.isEmpty ? chat.id : chat.title)
        .join(', ');
    return AlertDialog(
      title: Text(
        deposit ? l10n.companionDepositTitle : l10n.companionTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: 380,
        // Контент выше низкого окна: QR и подсказки должны прокручиваться,
        // иначе кнопка «Готово» уезжает за экран.
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Text(
                deposit ? l10n.companionDepositHint : l10n.companionHint,
                style: theme.textTheme.bodyMedium,
                textAlign: TextAlign.center,
              ),
              if (chatNames.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionTargets(chatNames),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (_depositDowngraded) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionDepositUnavailable,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (_received case final received?) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionReceived(_chatTitle(grant, received.chatId)),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              const SizedBox(height: AppSpacing.md),
              // Белая подложка обязательна: QR-код должен оставаться читаемым в
              // тёмной теме, иначе камера телефона не находит контраст.
              DecoratedBox(
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: AppRadius.lgAll,
                ),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.sm),
                  child: QrImageView(
                    data: grant.url,
                    version: QrVersions.auto,
                    size: 220,
                    backgroundColor: Colors.white,
                    eyeStyle: const QrEyeStyle(
                      eyeShape: QrEyeShape.square,
                      color: Colors.black,
                    ),
                    dataModuleStyle: const QrDataModuleStyle(
                      dataModuleShape: QrDataModuleShape.square,
                      color: Colors.black,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.md),
              Text(
                l10n.companionCode,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              SelectableText(
                grant.code,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontFeatures: const [FontFeature.tabularFigures()],
                  letterSpacing: 2,
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l10n.companionCodeHint,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                l10n.companionExpires(_clock(_left)),
                style: theme.textTheme.labelLarge,
              ),
              const SizedBox(height: AppSpacing.xs),
              SelectableText(
                reachability,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                l10n.companionReachability(reachability),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                textAlign: TextAlign.center,
              ),
              if (_isLoopback(base)) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.companionLoopbackWarning,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                  textAlign: TextAlign.center,
                ),
              ],
              if (widget.create != null) ...[
                const SizedBox(height: AppSpacing.xs),
                TextButton(
                  onPressed: _changeTargets,
                  child: Text(l10n.companionChangeChats),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.companionClose),
        ),
      ],
    );
  }
}
