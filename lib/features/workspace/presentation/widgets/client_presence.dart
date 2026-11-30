import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/client_device.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';

/// Значок устройства по строке `X-Client-Platform`.
///
/// Платформа приходит от клиента как свободный текст, поэтому сравниваем по
/// вхождению: `linux`, `macos`, `windows` относятся к настольным экранам, а
/// телефоны и браузер выглядят иначе. Неизвестное значение остаётся общим
/// значком устройств, чтобы список не терял строку.
IconData clientPlatformIcon(String platform) {
  final value = platform.toLowerCase();
  if (value.contains('android') ||
      value.contains('ios') ||
      value.contains('iphone') ||
      value.contains('ipad') ||
      value.contains('phone')) {
    return Icons.smartphone_outlined;
  }
  if (value.contains('web') || value.contains('browser')) {
    return Icons.language;
  }
  if (value.contains('macos') ||
      value.contains('windows') ||
      value.contains('linux')) {
    return Icons.desktop_windows_outlined;
  }
  return Icons.devices_outlined;
}

/// Значок по сессии устройства.
///
/// Монитор отличается от обычного экрана: пользователь должен видеть, что
/// планшет на столе только смотрит и не считается его присутствием.
IconData clientSessionIcon(ClientSessionView session) => session.isMonitor
    ? Icons.monitor_outlined
    : clientPlatformIcon(session.clientPlatform);

/// Короткий фрагмент fingerprint сессии.
///
/// Две вкладки одного браузера выглядят одинаково: одно приложение, версия и
/// платформа. Фрагмент fingerprint делает строки различимыми, не показывая
/// служебный идентификатор целиком.
String clientSessionShortId(ClientSessionView session, {int length = 6}) =>
    session.id.characters.take(length).toString();

/// Подпись клиента для подсказки в списке чатов: имя устройства, платформа и
/// короткий fingerprint сессии. Fingerprint нужен, когда у соседей совпадают
/// все остальные поля — например, у нескольких вкладок браузера.
String clientSessionTooltipLabel(ClientSessionView session) => [
  if (session.label.isNotEmpty) session.label,
  if (session.deviceName.isNotEmpty && session.deviceName != session.label)
    session.deviceName,
  if (session.clientPlatform.isNotEmpty) session.clientPlatform,
  '#${clientSessionShortId(session)}',
].join(' · ');

/// Название устройства в списке.
///
/// Пользовательское имя важнее отпечатка: «Рабочий Mac» понятнее, чем
/// «ProbablyWorks 1.2.3 · linux». Пустое имя — старый сервер, тогда остаётся
/// прежняя подпись из приложения, версии и платформы.
String clientSessionDeviceLabel(ClientSessionView session) {
  if (session.deviceName.isNotEmpty) return session.deviceName;
  return [
    if (session.clientApp.isNotEmpty) session.clientApp,
    if (session.clientVersion.isNotEmpty) session.clientVersion,
    if (session.clientPlatform.isNotEmpty) session.clientPlatform,
  ].join(' · ');
}

/// Подпись устройства из постоянного реестра.
///
/// [fallback] приходит из локализации: доменный слой не знает язык
/// интерфейса.
String clientDeviceLabel(ClientDeviceView device, {String fallback = ''}) =>
    device.label(fallback: fallback);

/// Одно устройство в списке: все его вкладки и окна.
///
/// Границей группировки служит [ClientSessionView.deviceKey]: стабильный
/// `clientId`, а для старых клиентов — отпечаток `deviceId`. Две вкладки
/// одного браузера попадают в одну группу, а две машины с одинаковой версией
/// при наличии `clientId` остаются разными устройствами.
final class ClientSessionDeviceGroup {
  const ClientSessionDeviceGroup({required this.key, required this.sessions});

  /// Ключ устройства: `clientId` или запасной `deviceId`.
  final String key;

  /// Сессии устройства, уже упорядоченные для показа.
  final List<ClientSessionView> sessions;

  /// Первая сессия группы: её подпись представляет устройство.
  ClientSessionView get primary => sessions.first;

  /// Есть ли в группе текущий экран.
  bool get hasCurrent => sessions.any((session) => session.current);

  /// Есть ли в группе экран в фокусе.
  bool get hasFocused => sessions.any((session) => session.focused);

  /// Есть ли в группе действительно активное устройство: приложение на экране
  /// и пользователь недавно взаимодействовал.
  bool get hasActive => sessions.any((session) => session.active);

  /// Пользователь вручную выбрал это устройство основным.
  bool get hasControl => sessions.any((session) => session.control);

  /// Есть ли в группе экран, который можно отключить, не закрывая текущий.
  bool get hasOtherScreens => sessions.any((session) => !session.current);

  /// Есть ли в группе обычный экран, а не только доска состояния.
  ///
  /// Монитор нельзя сделать основным устройством: сервер не считает его
  /// живым адресатом внимания, и кнопка «Взять управление» была бы обещанием,
  /// которое закончится ошибкой.
  bool get hasInteractive => sessions.any((session) => !session.isMonitor);
}

/// Группирует сессии по устройству и упорядочивает их для диалога.
///
/// Текущее устройство поднимается наверх, затем устройства с экраном в фокусе.
/// Внутри группы текущий экран идёт первым. Так пользователь видит знакомое
/// место раньше остальных, а не список одинаковых строк.
List<ClientSessionDeviceGroup> groupClientSessions(
  List<ClientSessionView> sessions,
) {
  final byDevice = <String, List<ClientSessionView>>{};
  for (final session in sessions) {
    byDevice.putIfAbsent(session.deviceKey, () => []).add(session);
  }
  final groups = [
    for (final entry in byDevice.entries)
      ClientSessionDeviceGroup(
        key: entry.key,
        sessions: [...entry.value]..sort(_compareSessions),
      ),
  ];
  return groups..sort(_compareGroups);
}

/// Убирает другое подключение по fingerprint из списка экранов.
///
/// Возвращает `true`, если сервер принял запрос. Ложный результат показывает
/// ошибку в диалоге, но не закрывает список: пользователь может повторить.
typedef ClientSessionCloser = Future<bool> Function(String sessionId);

/// Загружает постоянный реестр устройств для офлайн-строк.
typedef ClientDeviceLoader = Future<List<ClientDeviceView>> Function();

/// Переименовывает устройство. `true` — сервер принял имя.
typedef ClientDeviceRenamer = Future<bool> Function(
  String deviceId,
  String name,
);

/// Отключает все экраны устройства, кроме текущего. `true` — запрос прошёл.
typedef ClientDeviceDisconnector = Future<bool> Function(String deviceId);

/// Делает устройство основным для уведомлений и продолжения работы.
/// `true` — сервер принял выбор.
typedef ClientControlTaker = Future<bool> Function(String deviceKey);

/// Снимает ручной выбор основного устройства. `true` — сервер принял запрос.
typedef ClientControlReleaser = Future<bool> Function(String deviceKey);

/// Просит целевой экран продолжить текущий чат.
///
/// `null` — запрос принят сервером и ждёт подтверждения на другом экране.
/// Иначе возвращается причина, по которой диалог покажет понятный текст.
typedef ClientHandoffRequester = Future<HandoffRequestProblem?> Function(
  String sessionId,
  ClientHandoffMode mode, {
  bool workspace,
});

/// Действие handoff для конкретного экрана в списке устройств.
typedef ClientSessionHandoffAction = Future<void> Function(
  ClientSessionView session,
  ClientHandoffMode mode, {
  bool workspace,
});

/// Открывает список подключённых экранов.
///
/// [chatTitles] переводит `activeChatId` в название чата: сервер хранит только
/// id, а показывать пользователю нужно понятное место, где открыт экран.
Future<void> showClientPresenceDialog(
  BuildContext context, {
  required List<ClientSessionView> sessions,
  Stream<List<ClientSessionView>>? changes,
  Map<String, String> chatTitles = const {},
  ClientSessionCloser? onCloseSession,
  ClientDeviceLoader? onLoadDevices,
  ClientDeviceRenamer? onRenameDevice,
  ClientDeviceDisconnector? onDisconnectDevice,
  ClientControlTaker? onTakeControl,
  ClientControlReleaser? onReleaseControl,
  ClientHandoffRequester? onHandoff,
  String? handoffChatId,
  Stream<ClientHandoffEvent>? handoffEvents,
  bool workspaceHandoffSupported = false,
}) async {
  final disconnected = await showDialog<bool>(
    context: context,
    builder: (context) => ClientPresenceDialog(
      sessions: sessions,
      changes: changes,
      chatTitles: chatTitles,
      onCloseSession: onCloseSession,
      onLoadDevices: onLoadDevices,
      onRenameDevice: onRenameDevice,
      onDisconnectDevice: onDisconnectDevice,
      onTakeControl: onTakeControl,
      onReleaseControl: onReleaseControl,
      onHandoff: onHandoff,
      handoffChatId: handoffChatId,
      handoffEvents: handoffEvents,
      workspaceHandoffSupported: workspaceHandoffSupported,
    ),
  );
  // Успех показываем после закрытия диалога: snackbar за модальным барьером
  // был бы затемнён и легко терялся.
  if (disconnected != true || !context.mounted) return;
  AppSnackBar.show(
    context,
    AppLocalizations.of(context).chatPresenceDisconnected,
  );
}

/// Кнопка присутствия: значок устройств со счётчиком других экранов.
///
/// Счётчик показывает именно соседей: текущий экран уже известен пользователю,
/// а его включение в число делало бы «1» всегда.
class ClientPresenceIconButton extends StatelessWidget {
  const ClientPresenceIconButton({
    required this.sessions,
    this.changes,
    this.badgeCount,
    this.chatTitles = const {},
    this.onCloseSession,
    this.onLoadDevices,
    this.onRenameDevice,
    this.onDisconnectDevice,
    this.onTakeControl,
    this.onReleaseControl,
    this.onHandoff,
    this.handoffChatId,
    this.handoffEvents,
    this.workspaceHandoffSupported = false,
    super.key,
  });

  /// Сессии для диалога. В шапке сюда приходит полный список, чтобы текущий
  /// экран не выглядел пропавшим на фоне общего списка в панели.
  final List<ClientSessionView> sessions;

  /// Поток изменений для открытого диалога. Без него список остаётся снимком
  /// на момент открытия.
  final Stream<List<ClientSessionView>>? changes;

  /// Число на значке. null — [sessions.length]. В шапке чата значок открыт,
  /// только когда есть соседи, поэтому счётчик там показывает именно их.
  final int? badgeCount;

  /// Названия чатов по id для строк списка.
  final Map<String, String> chatTitles;

  /// Действие «отключить экран». null — список только для чтения: встроенный
  /// агент соседей не имеет, а без API закрывать нечего.
  final ClientSessionCloser? onCloseSession;

  /// Загрузка постоянного реестра: офлайн-устройства и последняя активность.
  final ClientDeviceLoader? onLoadDevices;

  /// Переименование устройства. null — старый сервер не умеет реестр.
  final ClientDeviceRenamer? onRenameDevice;

  /// Отключение всех экранов устройства. null — действие недоступно.
  final ClientDeviceDisconnector? onDisconnectDevice;

  /// Выбор устройства основным. null — старый сервер не умеет ручной выбор.
  final ClientControlTaker? onTakeControl;

  /// Снятие ручного выбора. null — действие недоступно.
  final ClientControlReleaser? onReleaseControl;

  /// Запрос handoff на другой экран. null — старый сервер или встроенный агент.
  final ClientHandoffRequester? onHandoff;

  /// Чат, который предлагается открыть на другом экране.
  final String? handoffChatId;

  /// События handoff: диалог по ним перестаёт ждать подтверждения.
  final Stream<ClientHandoffEvent>? handoffEvents;

  /// Сервер умеет переносить рабочую область, а не только один чат.
  final bool workspaceHandoffSupported;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final scheme = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: l10n.chatPresenceOpen,
      icon: Badge.count(
        count: badgeCount ?? sessions.length,
        backgroundColor: scheme.primary,
        textColor: scheme.onPrimary,
        child: const Icon(Icons.devices_outlined),
      ),
      onPressed: sessions.isEmpty
          ? null
          : () => showClientPresenceDialog(
              context,
              sessions: sessions,
              changes: changes,
              chatTitles: chatTitles,
              onCloseSession: onCloseSession,
              onLoadDevices: onLoadDevices,
              onRenameDevice: onRenameDevice,
              onDisconnectDevice: onDisconnectDevice,
              onTakeControl: onTakeControl,
              onReleaseControl: onReleaseControl,
              onHandoff: onHandoff,
              handoffChatId: handoffChatId,
              handoffEvents: handoffEvents,
              workspaceHandoffSupported: workspaceHandoffSupported,
            ),
    );
  }
}

/// Диалог списка подключённых экранов.
///
/// Показывает переданные сессии, сгруппированные по устройству: вкладки
/// одного браузера или два окна одной установки — одна группа, а разные
/// машины с одинаковой версией остаются разными, если клиент прислал
/// стабильный `clientId`. Пользователь видит, откуда открыт рабочий стол,
/// какой чат там выбран и находится ли окно в фокусе. Открытый диалог слушает
/// [changes] и обновляется без закрытия.
class ClientPresenceDialog extends StatefulWidget {
  const ClientPresenceDialog({
    required this.sessions,
    this.changes,
    this.chatTitles = const {},
    this.onCloseSession,
    this.onLoadDevices,
    this.onRenameDevice,
    this.onDisconnectDevice,
    this.onTakeControl,
    this.onReleaseControl,
    this.onHandoff,
    this.handoffChatId,
    this.handoffEvents,
    this.workspaceHandoffSupported = false,
    super.key,
  });

  final List<ClientSessionView> sessions;
  final Stream<List<ClientSessionView>>? changes;
  final Map<String, String> chatTitles;
  final ClientSessionCloser? onCloseSession;
  final ClientDeviceLoader? onLoadDevices;
  final ClientDeviceRenamer? onRenameDevice;
  final ClientDeviceDisconnector? onDisconnectDevice;
  final ClientControlTaker? onTakeControl;
  final ClientControlReleaser? onReleaseControl;

  /// Запрос handoff на другой экран. null — старый сервер или встроенный агент.
  final ClientHandoffRequester? onHandoff;

  /// Чат, который предлагается открыть на другом экране.
  final String? handoffChatId;

  /// События handoff: по ним диалог перестаёт ждать подтверждения, когда
  /// запрос подтвердили, отклонили или он истёк. Null — поток недоступен.
  final Stream<ClientHandoffEvent>? handoffEvents;

  /// Сервер умеет переносить рабочую область целиком.
  final bool workspaceHandoffSupported;

  @override
  State<ClientPresenceDialog> createState() => _ClientPresenceDialogState();
}

class _ClientPresenceDialogState extends State<ClientPresenceDialog> {
  late List<ClientSessionView> _sessions = widget.sessions;

  /// Постоянный реестр устройств: офлайн-устройства и последняя активность.
  ///
  /// Живые группы строятся по сессиям, но запись устройства остаётся после
  /// закрытия всех окон. Список перечитывается при открытии, после действий и
  /// при изменении присутствия.
  List<ClientDeviceView> _devices = const [];
  var _loadingDevices = false;

  /// Пока шёл запрос реестра, его попросили обновить ещё раз.
  ///
  /// Переименование и присутствие могут совпасть с загрузкой: терять
  /// повторный запрос нельзя, иначе новое имя не появится до следующего
  /// события.
  var _devicesLoadPending = false;

  /// Раскрытые группы устройств по [ClientSessionDeviceGroup.key].
  ///
  /// Группа с текущим или активным экраном открыта сразу, остальные можно
  /// раскрыть по нажатию. Состояние переживает обновления присутствия, пока
  /// устройство остаётся в списке.
  final Map<String, bool> _expanded = {};

  /// Ошибка последней попытки действия.
  ///
  /// Показывается внутри диалога, а не snackbar-ом: сообщение за модальным
  /// барьером было бы затемнено, а пользователь должен увидеть, что попытка
  /// не удалась, и повторить её.
  String? _error;

  /// Подтверждение, что handoff отправлен и ждёт ответа на другом экране.
  String? _notice;

  StreamSubscription<List<ClientSessionView>>? _changesSub;
  StreamSubscription<ClientHandoffEvent>? _handoffSub;

  @override
  void initState() {
    super.initState();
    _syncExpanded(_sessions);
    _listen();
    _listenHandoffs();
    unawaited(_loadDevices());
  }

  @override
  void didUpdateWidget(covariant ClientPresenceDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.changes, widget.changes)) {
      unawaited(_changesSub?.cancel());
      _changesSub = null;
      _listen();
    }
    if (!identical(oldWidget.handoffEvents, widget.handoffEvents)) {
      unawaited(_handoffSub?.cancel());
      _handoffSub = null;
      _listenHandoffs();
    }
    if (widget.changes == null && oldWidget.sessions != widget.sessions) {
      // didUpdateWidget уже вызывает сборку: setState здесь не нужен.
      _sessions = widget.sessions;
      _syncExpanded(widget.sessions);
    }
  }

  @override
  void dispose() {
    unawaited(_changesSub?.cancel());
    unawaited(_handoffSub?.cancel());
    super.dispose();
  }

  /// Подписывается на изменения присутствия: открытый диалог обновляется сам.
  void _listen() {
    final changes = widget.changes;
    if (changes == null) return;
    _changesSub = changes.listen((sessions) {
      if (mounted) _setSessions(sessions);
    });
  }

  /// Следит за судьбой отправленного запроса: как только другой экран
  /// подтвердил, отклонил или запрос истёк, «ждём подтверждения» больше не
  /// правда. Запрос отсюда ровно один — его ищут по чату, а не по id: id
  /// создаёт сервер, и диалог его не видит.
  void _listenHandoffs() {
    final events = widget.handoffEvents;
    if (events == null) return;
    _handoffSub = events.listen((event) {
      if (!mounted) return;
      final resolved = switch (event) {
        ClientHandoffAccepted value => value.chatId,
        ClientHandoffDeclined value => value.chatId,
        ClientHandoffCancelled value => value.chatId,
        ClientHandoffRequested() || ClientHandoffEnded() => null,
      };
      if (resolved == null || resolved != widget.handoffChatId) return;
      if (_notice == null) return;
      setState(() => _notice = null);
    });
  }

  void _setSessions(List<ClientSessionView> sessions) {
    setState(() {
      _sessions = sessions;
      _syncExpanded(sessions);
    });
    // Переименование и последняя активность приходят вместе с присутствием,
    // но офлайн-устройства есть только в реестре. Один небольшой запрос на
    // реальное изменение присутствия дешевле отдельного потока событий.
    unawaited(_loadDevices());
  }

  /// Перечитывает реестр устройств. Ошибка не ломает список экранов: живые
  /// сессии остаются видны, просто без офлайн-строк.
  Future<void> _loadDevices() async {
    final loader = widget.onLoadDevices;
    if (loader == null) return;
    if (_loadingDevices) {
      _devicesLoadPending = true;
      return;
    }
    _loadingDevices = true;
    try {
      final devices = await loader();
      if (!mounted) return;
      setState(() => _devices = devices);
    } on Object {
      // Следующее изменение присутствия или открытие списка повторит попытку.
    } finally {
      _loadingDevices = false;
      if (_devicesLoadPending && mounted) {
        _devicesLoadPending = false;
        unawaited(_loadDevices());
      }
    }
  }

  /// Добавляет новые устройства и убирает исчезнувшие.
  ///
  /// Уже раскрытую пользователем группу не переоткрываем: иначе каждое
  /// heartbeat с presence снова разворачивало бы список. Группу с одним
  /// экраном считаем раскрытой: её строка и так видна, и при появлении второй
  /// вкладки она не должна исчезать.
  void _syncExpanded(List<ClientSessionView> sessions) {
    final groups = groupClientSessions(sessions);
    final keys = {for (final group in groups) group.key};
    _expanded.removeWhere((key, _) => !keys.contains(key));
    for (final group in groups) {
      _expanded.putIfAbsent(
        group.key,
        () =>
            group.sessions.length == 1 ||
            group.hasCurrent ||
            group.hasActive ||
            group.hasFocused,
      );
    }
  }

  /// Раскрыта ли [group] с учётом ручного выбора пользователя.
  bool _isExpanded(ClientSessionDeviceGroup group) =>
      _expanded[group.key] ?? group.sessions.length == 1;

  /// Убирает чужое подключение после подтверждения.
  ///
  /// Закрытие чужого экрана — уборка зависшей сессии, а не отзыв доступа:
  /// открытый экран пройдёт рукопожатие заново. Поэтому диалог не обещает,
  /// что вкладка закроется. После успеха диалог закрывается, а ошибка
  /// остаётся внутри него, чтобы попытку можно было повторить.
  Future<void> _disconnect(ClientSessionView session) async {
    final closer = widget.onCloseSession;
    if (closer == null) return;
    final l10n = AppLocalizations.of(context);
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.chatPresenceDisconnectScreen,
      message: l10n.chatPresenceDisconnectConfirm(
        clientSessionTooltipLabel(session),
      ),
      cancelLabel: l10n.chatPresenceClose,
      confirmLabel: l10n.chatPresenceDisconnectScreen,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    final disconnected = await closer(session.id);
    if (!mounted) return;
    if (disconnected) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() => _error = l10n.chatPresenceDisconnectFailed);
  }

  /// Отключает все экраны устройства, кроме текущего, после подтверждения.
  ///
  /// Действие повторяет уборку одного экрана, но для группы вкладок. Сервер
  /// не трогает текущую сессию, поэтому нажатие на собственном устройстве не
  /// закрывает окно, из которого его нажали.
  Future<void> _disconnectDevice(ClientSessionDeviceGroup group) async {
    final disconnect = widget.onDisconnectDevice;
    if (disconnect == null) return;
    final l10n = AppLocalizations.of(context);
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.chatPresenceDisconnectDevice,
      message: l10n.chatPresenceDisconnectDeviceConfirm(
        clientSessionDeviceLabel(group.primary),
      ),
      cancelLabel: l10n.chatPresenceClose,
      confirmLabel: l10n.chatPresenceDisconnectDevice,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    final disconnected = await disconnect(group.key);
    if (!mounted) return;
    if (disconnected) {
      Navigator.of(context).pop(true);
      return;
    }
    setState(() => _error = l10n.chatPresenceDisconnectDeviceFailed);
  }

  /// Делает устройство основным для уведомлений и продолжения работы.
  ///
  /// Это не подтверждение опасного действия: ручной выбор только направляет
  /// внимание. Ошибка остаётся в диалоге, чтобы пользователь мог повторить.
  Future<void> _takeControl(ClientSessionDeviceGroup group) async {
    final take = widget.onTakeControl;
    if (take == null) return;
    final l10n = AppLocalizations.of(context);
    final accepted = await take(group.key);
    if (!mounted) return;
    setState(() => _error = accepted ? null : l10n.chatPresenceControlFailed);
    if (accepted) await _loadDevices();
  }

  /// Снимает ручной выбор с устройства.
  Future<void> _releaseControl(ClientSessionDeviceGroup group) async {
    final release = widget.onReleaseControl;
    if (release == null) return;
    final l10n = AppLocalizations.of(context);
    final accepted = await release(group.key);
    if (!mounted) return;
    setState(() => _error = accepted ? null : l10n.chatPresenceControlFailed);
    if (accepted) await _loadDevices();
  }

  /// Просит другой экран продолжить текущий чат.
  ///
  /// Запрос ещё не передача: целевой экран покажет баннер и подтвердит.
  /// Диалог остаётся открытым, чтобы пользователь видел, куда ушёл запрос, и
  /// мог отправить его на другое устройство, если это было ошибкой.
  Future<void> _handoff(
    ClientSessionView session,
    ClientHandoffMode mode, {
    bool workspace = false,
  }) async {
    final request = widget.onHandoff;
    if (request == null) return;
    final problem = await request(session.id, mode, workspace: workspace);
    if (!mounted) return;
    final l10n = AppLocalizations.of(context);
    setState(() {
      if (problem == null) {
        _notice = l10n.chatPresenceHandoffSent(
          clientSessionDeviceLabel(session),
        );
        _error = null;
        return;
      }
      _notice = null;
      _error = switch (problem) {
        HandoffRequestProblem.unsupported =>
          workspace
              ? l10n.chatPresenceWorkspaceHandoffUnsupported
              : l10n.chatPresenceHandoffUnsupported,
        HandoffRequestProblem.busy => l10n.chatPresenceHandoffBusy,
        HandoffRequestProblem.draftConflict =>
          l10n.chatPresenceHandoffDraftConflict,
        HandoffRequestProblem.unavailable => l10n.chatPresenceHandoffFailed,
      };
    });
  }

  /// Спрашивает новое имя устройства и сохраняет его на сервере.
  Future<void> _renameDevice(String id, String currentName) async {
    final rename = widget.onRenameDevice;
    if (rename == null) return;
    final l10n = AppLocalizations.of(context);
    final name = await showDialog<String>(
      context: context,
      builder: (_) => _DeviceNameDialog(initial: currentName),
    );
    if (name == null || !mounted) return;
    final saved = await rename(id, name);
    if (!mounted) return;
    if (!saved) {
      setState(() => _error = l10n.chatPresenceRenameFailed);
      return;
    }
    setState(() => _error = null);
    await _loadDevices();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final groups = groupClientSessions(_sessions);
    final liveKeys = {for (final group in groups) group.key};
    final offline = [
      for (final device in _devices)
        if (!liveKeys.contains(device.id)) device,
    ];
    return AlertDialog(
      title: Text(
        l10n.chatPresenceTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: SizedBox(
        width: AppLayout.dialogWidth,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                l10n.chatPresenceBody,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              if (_notice case final notice?) ...[
                AppBanner(
                  margin: EdgeInsets.zero,
                  tone: AppTone.success,
                  icon: Icons.hourglass_top,
                  message: notice,
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              if (_error case final error?) ...[
                AppBanner(
                  margin: EdgeInsets.zero,
                  tone: AppTone.danger,
                  icon: Icons.error_outline,
                  message: error,
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              for (final group in groups)
                Padding(
                  padding: const EdgeInsets.only(bottom: AppSpacing.md),
                  child: _DeviceGroup(
                    group: group,
                    expanded: _isExpanded(group),
                    onToggle: () => setState(
                      () => _expanded[group.key] = !_isExpanded(group),
                    ),
                    chatTitles: widget.chatTitles,
                    onDisconnect: widget.onCloseSession == null
                        ? null
                        : _disconnect,
                    onRename: widget.onRenameDevice == null
                        ? null
                        : () => _renameDevice(
                            group.key,
                            clientSessionDeviceLabel(group.primary),
                          ),
                    onDisconnectDevice:
                        widget.onDisconnectDevice == null ||
                            !group.hasOtherScreens
                        ? null
                        : () => _disconnectDevice(group),
                    onTakeControl:
                        widget.onTakeControl == null ||
                            group.hasControl ||
                            !group.hasInteractive
                        ? null
                        : () => _takeControl(group),
                    onReleaseControl:
                        widget.onReleaseControl == null || !group.hasControl
                        ? null
                        : () => _releaseControl(group),
                    onHandoff:
                        widget.onHandoff == null || widget.handoffChatId == null
                        ? null
                        : _handoff,
                    handoffChatId: widget.handoffChatId,
                    workspaceHandoffSupported: widget.workspaceHandoffSupported,
                  ),
                ),
              if (offline.isNotEmpty) ...[
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l10n.chatPresenceKnownDevices,
                  style: theme.textTheme.titleSmall,
                ),
                const SizedBox(height: AppSpacing.sm),
                for (final device in offline)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                    child: _OfflineDeviceRow(
                      device: device,
                      onRename: widget.onRenameDevice == null
                          ? null
                          : () => _renameDevice(
                              device.id,
                              clientDeviceLabel(
                                device,
                                fallback: l10n.chatPresenceUnknownDevice,
                              ),
                            ),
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
          child: Text(l10n.chatPresenceClose),
        ),
      ],
    );
  }
}

/// Устройство и его вкладки.
class _DeviceGroup extends StatelessWidget {
  const _DeviceGroup({
    required this.group,
    required this.expanded,
    required this.onToggle,
    required this.chatTitles,
    required this.onDisconnect,
    required this.onRename,
    required this.onDisconnectDevice,
    required this.onTakeControl,
    required this.onReleaseControl,
    required this.onHandoff,
    required this.handoffChatId,
    required this.workspaceHandoffSupported,
  });

  final ClientSessionDeviceGroup group;
  final bool expanded;
  final VoidCallback onToggle;
  final Map<String, String> chatTitles;

  /// Подтверждает и убирает чужой экран. null — список только для чтения.
  final Future<void> Function(ClientSessionView session)? onDisconnect;

  /// Переименовывает устройство. null — старый сервер не умеет реестр.
  final VoidCallback? onRename;

  /// Отключает остальные экраны устройства. null — действие недоступно.
  final VoidCallback? onDisconnectDevice;

  /// Делает устройство основным. null — действие недоступно или уже выбрано.
  final VoidCallback? onTakeControl;

  /// Снимает ручной выбор. null — устройство не основное.
  final VoidCallback? onReleaseControl;

  /// Просит конкретный экран продолжить чат.
  final ClientSessionHandoffAction? onHandoff;

  /// Чат, который можно открыть на другом экране.
  final String? handoffChatId;

  /// Сервер умеет переносить всю рабочую область.
  final bool workspaceHandoffSupported;

  /// Действие handoff для конкретного экрана или null.
  ///
  /// Текущий экран не предлагается, экран с тем же чатом — тоже: открывать
  /// там уже открытое незачем. Старый клиент без `handoff` в манифесте баннер
  /// подтверждения не покажет, поэтому действие скрыто, а не падает ошибкой.
  /// Перенос рабочей области предлагается только экрану с `workspace`:
  /// остальные умеют открыть лишь один чат.
  ClientSessionHandoffAction? _handoffActionFor(ClientSessionView session) {
    final request = onHandoff;
    final chatId = handoffChatId;
    if (request == null || chatId == null) return null;
    if (session.current || session.activeChatId == chatId) return null;
    if (!session.capabilities.supportsHandoff) return null;
    return (session, mode, {workspace = false}) => request(
      session,
      mode,
      workspace: workspace && session.capabilities.supportsWorkspace,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final multiple = group.sessions.length > 1;
    final name = clientSessionDeviceLabel(group.primary);
    final displayName = name.isEmpty ? l10n.chatPresenceUnknownDevice : name;
    final hasMenu =
        onRename != null ||
        onDisconnectDevice != null ||
        onTakeControl != null ||
        onReleaseControl != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InkWell(
          onTap: multiple ? onToggle : null,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.xs),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final chips = [
                  if (group.hasControl)
                    StatusChip(
                      label: l10n.chatPresenceControl,
                      tone: AppTone.info,
                      icon: Icons.pan_tool_outlined,
                    ),
                  if (group.hasActive)
                    StatusChip(
                      label: l10n.chatPresenceActiveNow,
                      tone: AppTone.success,
                    ),
                ];
                final name = Text(
                  displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: group.hasCurrent
                        ? FontWeight.w600
                        : FontWeight.w400,
                  ),
                );
                // На узком диалоге чипы не помещаются рядом с именем и
                // переполняют строку. Переносим их под имя: так подпись
                // устройства и действия остаются доступны на телефоне.
                final stacked = constraints.maxWidth < AppBreakpoints.tiny;
                return Row(
                  children: [
                    Icon(
                      clientSessionIcon(group.primary),
                      size: 20,
                      color: group.hasActive || group.hasFocused
                          ? scheme.primary
                          : scheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Expanded(
                      child: stacked
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                name,
                                if (chips.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(
                                      top: AppSpacing.xs,
                                    ),
                                    child: Wrap(
                                      spacing: AppSpacing.xs,
                                      runSpacing: AppSpacing.xs,
                                      children: chips,
                                    ),
                                  ),
                              ],
                            )
                          : name,
                    ),
                    if (!stacked) ...[
                      for (final chip in chips) ...[
                        chip,
                        const SizedBox(width: AppSpacing.xs),
                      ],
                    ],
                    MetaChip(
                      label: l10n.chatPresenceDeviceScreens(
                        group.sessions.length,
                      ),
                    ),
                    if (multiple) ...[
                      const SizedBox(width: AppSpacing.xs),
                      Icon(
                        expanded ? Icons.expand_less : Icons.expand_more,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                    ],
                    if (hasMenu)
                      _DeviceMenu(
                        onRename: onRename,
                        onDisconnect: onDisconnectDevice,
                        onTakeControl: onTakeControl,
                        onReleaseControl: onReleaseControl,
                      ),
                  ],
                );
              },
            ),
          ),
        ),
        AnimatedSize(
          duration: AppDurations.fast,
          alignment: Alignment.topCenter,
          child: expanded || !multiple
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final session in group.sessions)
                      Padding(
                        // Подпись устройства начинается после InkWell (xs),
                        // значка (20) и отступа (md): 4 + 20 + 12 = 36.
                        // Строка вкладки выравнивается по этой подписи, а не
                        // по значку устройства.
                        padding: const EdgeInsetsDirectional.only(
                          start: AppSpacing.xxl + AppSpacing.xs,
                          bottom: AppSpacing.sm,
                        ),
                        child: _SessionRow(
                          session: session,
                          chatTitle: chatTitles[session.activeChatId],
                          onDisconnect: session.current
                              ? null
                              : onDisconnect == null
                              ? null
                              : () => onDisconnect!(session),
                          onHandoff: _handoffActionFor(session),
                          workspaceHandoffSupported: workspaceHandoffSupported,
                        ),
                      ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

/// Меню устройства: выбор основного, переименование и отключение экранов.
class _DeviceMenu extends StatelessWidget {
  const _DeviceMenu({
    required this.onRename,
    required this.onDisconnect,
    required this.onTakeControl,
    required this.onReleaseControl,
  });

  final VoidCallback? onRename;
  final VoidCallback? onDisconnect;
  final VoidCallback? onTakeControl;
  final VoidCallback? onReleaseControl;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return PopupMenuButton<VoidCallback>(
      tooltip: l10n.chatPresenceDeviceActions,
      icon: const Icon(Icons.more_horiz, size: 18),
      padding: EdgeInsets.zero,
      onSelected: (action) => action(),
      itemBuilder: (context) => [
        if (onTakeControl case final take?)
          PopupMenuItem(value: take, child: Text(l10n.chatPresenceTakeControl)),
        if (onReleaseControl case final release?)
          PopupMenuItem(
            value: release,
            child: Text(l10n.chatPresenceReleaseControl),
          ),
        if (onRename case final rename?)
          PopupMenuItem(
            value: rename,
            child: Text(l10n.chatPresenceRenameDevice),
          ),
        if (onDisconnect case final disconnect?)
          PopupMenuItem(
            value: disconnect,
            child: Text(l10n.chatPresenceDisconnectDevice),
          ),
      ],
    );
  }
}

/// Строка известного устройства без живых экранов.
class _OfflineDeviceRow extends StatelessWidget {
  const _OfflineDeviceRow({required this.device, required this.onRename});

  final ClientDeviceView device;
  final VoidCallback? onRename;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final name = clientDeviceLabel(
      device,
      fallback: l10n.chatPresenceUnknownDevice,
    );
    return Row(
      children: [
        Icon(
          clientPlatformIcon(device.platform),
          size: 20,
          color: scheme.onSurfaceVariant,
        ),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
              Text(
                l10n.chatPresenceLastSeen(
                  _formatDeviceTime(context, device.lastSeenAt),
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
        if (device.current)
          MetaChip(label: l10n.chatPresenceCurrent)
        else if (onRename != null)
          IconButton(
            tooltip: l10n.chatPresenceRenameDevice,
            icon: const Icon(Icons.edit_outlined, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onRename,
          ),
      ],
    );
  }
}

/// Что именно перенести из меню экрана.
enum _HandoffChoice { open, mirror, workspace }

/// Строка сессии внутри устройства: fingerprint и состояние.
class _SessionRow extends StatelessWidget {
  const _SessionRow({
    required this.session,
    required this.workspaceHandoffSupported,
    this.chatTitle,
    this.onDisconnect,
    this.onHandoff,
  });

  final ClientSessionView session;
  final String? chatTitle;

  /// Сервер умеет переносить всю рабочую область.
  final bool workspaceHandoffSupported;

  /// Убирает этот экран. Для текущего и для списка только для чтения — null.
  final VoidCallback? onDisconnect;

  /// Открывает текущий чат на этом экране или показывает его без передачи
  /// управления. null — handoff недоступен для этого экрана.
  final ClientSessionHandoffAction? onHandoff;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final activeChatId = session.activeChatId;
    // Название может быть неизвестно: сосед открыл чат вне текущей вкладки.
    // Тогда показываем id, но не врём «чат не открыт».
    final activeChat = activeChatId == null
        ? null
        : (chatTitle ?? activeChatId);
    final presence = session.active
        ? l10n.chatPresenceActiveNow
        : session.focused
        ? l10n.chatPresenceFocused
        : l10n.chatPresenceBackground;
    final status = [
      if (session.isMonitor) l10n.chatPresenceMonitor,
      if (session.clientPlatform.isNotEmpty) session.clientPlatform,
      presence,
      if (!session.isMonitor)
        activeChat == null
            ? l10n.chatPresenceNoChat
            : l10n.chatPresenceViewing(activeChat),
      if (session.current) l10n.chatPresenceCurrent,
    ].join(' · ');
    return Row(
      // У MetaChip есть вертикальный отступ: без центрирования чип
      // оказывается ниже текста статуса. Центрируем его по блоку статуса.
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        MetaChip(
          label: '#${clientSessionShortId(session)}',
          mono: true,
          tooltip: l10n.chatPresenceSessionId(session.id),
        ),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Text(
            status,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: session.current
                  ? scheme.onSurface
                  : scheme.onSurfaceVariant,
            ),
          ),
        ),
        // Монитор не принимает handoff: он не открывает чат и не умеет
        // подтверждать передачу. Предлагать действие, которое никто не
        // обработает, хуже, чем скрыть его.
        if (onHandoff != null && !session.isMonitor)
          PopupMenuButton<_HandoffChoice>(
            tooltip: l10n.chatPresenceHandoffOpen,
            icon: const Icon(Icons.open_in_new, size: 18),
            padding: EdgeInsets.zero,
            onSelected: (choice) => unawaited(switch (choice) {
              _HandoffChoice.open => onHandoff!(
                session,
                ClientHandoffMode.move,
              ),
              _HandoffChoice.mirror => onHandoff!(
                session,
                ClientHandoffMode.mirror,
              ),
              _HandoffChoice.workspace => onHandoff!(
                session,
                ClientHandoffMode.move,
                workspace: true,
              ),
            }),
            itemBuilder: (context) => [
              PopupMenuItem(
                value: _HandoffChoice.open,
                child: Text(l10n.chatPresenceHandoffOpen),
              ),
              PopupMenuItem(
                value: _HandoffChoice.mirror,
                child: Text(
                  // Новый экран умеет остаться наблюдателем; старый только
                  // откроет чат. Один и тот же mirror-запрос, разная подпись.
                  session.capabilities.supportsFollow
                      ? l10n.chatPresenceHandoffFollow
                      : l10n.chatPresenceHandoffMirror,
                ),
              ),
              if (workspaceHandoffSupported &&
                  session.capabilities.supportsWorkspace)
                PopupMenuItem(
                  value: _HandoffChoice.workspace,
                  child: Text(l10n.chatPresenceWorkspaceHandoffOpen),
                ),
            ],
          ),
        if (onDisconnect != null)
          IconButton(
            tooltip: l10n.chatPresenceDisconnectScreen,
            icon: const Icon(Icons.link_off, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onDisconnect,
          ),
      ],
    );
  }
}

/// Диалог нового имени устройства.
///
/// Контроллер живёт вместе с маршрутом, а не до конца анимации закрытия.
class _DeviceNameDialog extends StatefulWidget {
  const _DeviceNameDialog({required this.initial});

  final String initial;

  @override
  State<_DeviceNameDialog> createState() => _DeviceNameDialogState();
}

class _DeviceNameDialogState extends State<_DeviceNameDialog> {
  late final _name = TextEditingController(text: widget.initial);
  var _error = '';

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// Сбрасывает ошибку, как только пользователь начал исправлять имя.
  void _clearError(String _) {
    if (_error.isNotEmpty) setState(() => _error = '');
  }

  void _submit() {
    final l10n = AppLocalizations.of(context);
    final value = ClientDevice.normalizeName(_name.text);
    switch (ClientDevice.validateName(value)) {
      case ClientDeviceNameProblem.empty:
        setState(() => _error = l10n.chatPresenceRenameEmpty);
        return;
      case ClientDeviceNameProblem.tooLong:
        setState(
          () => _error = l10n.chatPresenceRenameTooLong(
            ClientDevice.maxNameLength,
          ),
        );
        return;
      case null:
        Navigator.pop(context, value);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return AlertDialog(
      title: Text(
        l10n.chatPresenceRenameTitle,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      content: AppTextField(
        controller: _name,
        hint: l10n.chatPresenceRenameHint,
        error: _error.isEmpty ? null : _error,
        autofocus: true,
        onChanged: _clearError,
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.commonCancel),
        ),
        FilledButton(onPressed: _submit, child: Text(l10n.commonSave)),
      ],
    );
  }
}

/// Дата и время последней активности устройства в локальной зоне.
String _formatDeviceTime(BuildContext context, DateTime at) {
  final local = at.toLocal();
  final material = MaterialLocalizations.of(context);
  final date = material.formatShortDate(local);
  final time = material.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: true,
  );
  return '$date, $time';
}

/// Текущий экран сверху, затем активные окна, затем остальные.
int _compareSessions(ClientSessionView a, ClientSessionView b) {
  if (a.current != b.current) return a.current ? -1 : 1;
  if (a.active != b.active) return a.active ? -1 : 1;
  if (a.focused != b.focused) return a.focused ? -1 : 1;
  return a.label.compareTo(b.label);
}

/// Устройства с текущим, активным и находящимся в фокусе экраном — наверху.
int _compareGroups(ClientSessionDeviceGroup a, ClientSessionDeviceGroup b) {
  if (a.hasCurrent != b.hasCurrent) return a.hasCurrent ? -1 : 1;
  if (a.hasActive != b.hasActive) return a.hasActive ? -1 : 1;
  if (a.hasFocused != b.hasFocused) return a.hasFocused ? -1 : 1;
  final byName = clientSessionDeviceLabel(a.primary)
      .compareTo(clientSessionDeviceLabel(b.primary));
  if (byName != 0) return byName;
  return a.key.compareTo(b.key);
}
