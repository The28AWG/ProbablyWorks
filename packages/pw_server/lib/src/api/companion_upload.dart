import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/core/security/file_permissions.dart';
import 'package:pw_server/src/api/api_token.dart';

/// Алфавит короткого кода окна загрузки.
///
/// Без похожих символов: код сверяют глазами на телефоне и рабочем экране.
const _companionCodeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

/// Открытое окно «Добавить с телефона».
///
/// Секрет хранится только в виде хеша. [code] нужен для визуальной сверки.
/// [targets] ограничивает область записи: в режиме [CompanionUploadMode.draft]
/// это один черновик, в [CompanionUploadMode.deposit] — выбранные на рабочем
/// экране основные чаты. Даже украденная ссылка не открывает остальную историю.
final class CompanionUploadWindow {
  CompanionUploadWindow({
    required this.id,
    required this.secretHash,
    required this.code,
    required this.chatId,
    required this.chatTitle,
    required this.createdBySessionId,
    required this.createdAt,
    required this.expiresAt,
    required this.maxBytes,
    required this.maxAttachments,
    required this.allowText,
    required this.allowAttachments,
    this.mode = CompanionUploadMode.draft,
    List<CompanionUploadChat>? targets,
    this.attachmentsUsed = 0,
  }) : targets = targets ?? [CompanionUploadChat(id: chatId, title: chatTitle)];

  final String id;

  /// SHA-256 секрета в hex. Именно он лежит в реестре.
  final String secretHash;

  /// Короткий код для сверки экранов.
  final String code;

  final String chatId;

  /// Заголовок на момент открытия: телефон может не знать список чатов.
  final String chatTitle;

  /// Представление, открывшее окно. Только оно может закрыть его досрочно.
  final String createdBySessionId;

  final DateTime createdAt;
  final DateTime expiresAt;

  /// Предел одного файла.
  final int maxBytes;

  /// Сколько вложений разрешено добавить за всё окно.
  final int maxAttachments;

  final bool allowText;
  final bool allowAttachments;

  /// Режим окна. `deposit` разрешает выбрать чат из [targets] и кладёт текст
  /// цитатой, а не дописывает его в единственный черновик.
  final CompanionUploadMode mode;

  /// Чаты, в которые разрешено писать. Первый — цель по умолчанию; окно без
  /// целей закрывается, чтобы не остаться ссылкой в никуда.
  List<CompanionUploadChat> targets;

  /// Сколько вложений уже принято.
  late int attachmentsUsed;

  /// Сколько символов текста уже принято.
  var textChars = 0;

  /// Повторная отправка с тем же `clientUploadId` не создаёт второй объект.
  ///
  /// Телефон может не получить ответ на успешную загрузку и повторить её.
  /// Идентификатор приходит от страницы, а не угадывается по содержимому:
  /// пользователь вправе дважды приложить один и тот же снимок.
  final recentUploads = <String, String>{};

  /// Окно ещё действует к моменту [at].
  bool isActiveAt(DateTime at) => at.isBefore(expiresAt);

  /// Сколько вложений ещё поместится.
  int get attachmentsLeft => max(0, maxAttachments - attachmentsUsed);

  /// Есть ли [chatId] среди разрешённых целей.
  bool allowsChat(String chatId) =>
      targets.any((target) => target.id == chatId);

  /// Цель по умолчанию: первый разрешённый чат.
  CompanionUploadChat? get defaultTarget =>
      targets.isEmpty ? null : targets.first;

  /// Ключ идемпотентности с учётом чата.
  ///
  /// Один и тот же `clientUploadId` может относиться к разным целям: телефон
  /// не должен получить чужой результат только потому, что повторил id.
  static String receiptKey(String chatId, String clientUploadId) =>
      '$chatId\u0000$clientUploadId';

  /// Запоминает результат загрузки для идемпотентного повтора.
  void rememberUpload(
    String clientUploadId,
    String attachmentId, {
    String? chatId,
  }) {
    if (clientUploadId.isEmpty) return;
    final key = chatId == null
        ? clientUploadId
        : receiptKey(chatId, clientUploadId);
    recentUploads[key] = attachmentId;
    // Окно короткое, а память процесса не должна расти от долгой сессии.
    while (recentUploads.length > 32) {
      recentUploads.remove(recentUploads.keys.first);
    }
  }
}

/// Результат открытия окна: запись реестра и секрет для QR.
///
/// Секрет не хранится в окне: после ответа сервер знает только его хеш, а
/// ссылка живёт у рабочего экрана и телефона.
final class CompanionUploadStart {
  const CompanionUploadStart({required this.window, required this.secret});

  final CompanionUploadWindow window;
  final String secret;
}

/// Реестр окон загрузки. Живёт в памяти процесса, как handoff и сопряжение.
final class CompanionUploadRegistry {
  CompanionUploadRegistry({
    this.ttl = const Duration(minutes: 10),
    this.sweepInterval = const Duration(seconds: 30),
    this.maxActive = 8,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _sweepTimer = Timer.periodic(sweepInterval, (_) => sweep());
  }

  /// Сколько действует окно. Десять минут — достаточно, чтобы сфотографировать
  /// ошибку, но слишком мало, чтобы ссылка осталась живой до завтра.
  final Duration ttl;

  final Duration sweepInterval;

  /// Сколько окон может быть открыто одновременно.
  final int maxActive;

  final DateTime Function() _now;
  final Map<String, CompanionUploadWindow> _windows = {};
  Timer? _sweepTimer;

  /// Вызывается, когда окно истекло или было вытеснено новым. Сервер
  /// сообщает рабочему экрану, чтобы диалог с QR не висел с неработающей
  /// ссылкой.
  void Function(List<CompanionUploadWindow> expired)? onExpired;

  DateTime get now => _now();

  /// Открывает окно. При переполнении вытесняет самое старое: пользователь
  /// обычно начинает загрузку с одного устройства за раз.
  CompanionUploadStart start({
    required String chatId,
    required String chatTitle,
    required String sessionId,
    required int maxBytes,
    required int maxAttachments,
    required bool allowText,
    required bool allowAttachments,
    CompanionUploadMode mode = CompanionUploadMode.draft,
    List<CompanionUploadChat>? targets,
    int initialAttachments = 0,
  }) {
    sweep();
    final at = now;
    final secret = ApiTokenStore.generateApiToken();
    final window = CompanionUploadWindow(
      id: ApiTokenStore.generateApiToken(),
      secretHash: hashSecret(secret),
      code: _generateCode(),
      chatId: chatId,
      chatTitle: chatTitle,
      createdBySessionId: sessionId,
      createdAt: at,
      expiresAt: at.add(ttl),
      maxBytes: maxBytes,
      maxAttachments: maxAttachments,
      allowText: allowText,
      allowAttachments: allowAttachments,
      mode: mode,
      targets: targets,
      attachmentsUsed: initialAttachments,
    );
    _windows[window.id] = window;
    // Переполнение закрывает самое старое окно так же, как истечение: ссылка
    // перестаёт работать, и рабочий экран должен убрать QR. Оставлять его
    // молча живым нельзя — телефон получит отказ.
    final evicted = <CompanionUploadWindow>[];
    while (_windows.length > maxActive) {
      final oldest = _windows.values.reduce(
        (a, b) => a.createdAt.isBefore(b.createdAt) ? a : b,
      );
      _windows.remove(oldest.id);
      evicted.add(oldest);
    }
    if (evicted.isNotEmpty) onExpired?.call(evicted);
    return CompanionUploadStart(window: window, secret: secret);
  }

  /// Ищет окно по секрету из страницы телефона.
  ///
  /// Неизвестный, истёкший и уже закрытый секрет неразличимы: страница
  /// получает один и тот же отказ.
  CompanionUploadWindow? find(String secret) {
    sweep();
    final key = secret.trim();
    if (key.isEmpty) return null;
    final hash = hashSecret(key);
    for (final window in _windows.values) {
      if (_constantTimeEquals(window.secretHash, hash)) return window;
    }
    return null;
  }

  CompanionUploadWindow? byId(String id) {
    sweep();
    return _windows[id];
  }

  /// Закрывает окно по id, если его открыло [sessionId].
  ///
  /// Возвращает `null`, если окна нет или оно чужое: другой экран не может
  /// отменить чужую загрузку.
  CompanionUploadWindow? revoke(String id, String sessionId) {
    final window = _windows[id];
    if (window == null || window.createdBySessionId != sessionId) return null;
    _windows.remove(id);
    return window;
  }

  /// Закрывает окно по секрету со страницы телефона.
  CompanionUploadWindow? complete(String secret) {
    final window = find(secret);
    if (window == null) return null;
    _windows.remove(window.id);
    return window;
  }

  /// Убирает окна исчезнувшего представления.
  List<CompanionUploadWindow> cleanupSession(String sessionId) {
    final removed = <CompanionUploadWindow>[];
    for (final entry in [..._windows.entries]) {
      if (entry.value.createdBySessionId != sessionId) continue;
      _windows.remove(entry.key);
      removed.add(entry.value);
    }
    return removed;
  }

  /// Убирает удалённый чат из целей окна.
  ///
  /// Окно с одной целью закрывается целиком: писать больше некуда. Окно с
  /// несколькими целями продолжает работать, а удалённый чат исчезает из
  /// [CompanionUploadWindow.targets]: следующий `claim` уже не покажет мёртвую
  /// цель. Уже открытая страница телефона получит `chat_not_found`, пока не
  /// перезагрузится, — поток в браузер без запроса не идёт.
  List<CompanionUploadWindow> cleanupChat(String chatId) {
    final removed = <CompanionUploadWindow>[];
    for (final entry in [..._windows.entries]) {
      final window = entry.value;
      if (!window.allowsChat(chatId)) continue;
      window.targets = [
        for (final target in window.targets)
          if (target.id != chatId) target,
      ];
      if (window.targets.isNotEmpty) continue;
      _windows.remove(entry.key);
      removed.add(window);
    }
    return removed;
  }

  /// Убирает истёкшие окна и сообщает о них.
  void sweep() {
    final at = now;
    final expired = <CompanionUploadWindow>[];
    for (final entry in [..._windows.entries]) {
      if (entry.value.isActiveAt(at)) continue;
      _windows.remove(entry.key);
      expired.add(entry.value);
    }
    if (expired.isEmpty) return;
    onExpired?.call(expired);
  }

  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    _windows.clear();
  }

  /// SHA-256 секрета в hex.
  static String hashSecret(String secret) =>
      sha256.convert(utf8.encode(secret.trim())).toString();

  static String _generateCode() {
    final random = Random.secure();
    final units = [
      for (var index = 0; index < 6; index++)
        _companionCodeAlphabet[random.nextInt(_companionCodeAlphabet.length)],
    ];
    return '${units.sublist(0, 3).join()}-${units.sublist(3).join()}';
  }

  static bool _constantTimeEquals(String left, String right) {
    if (left.length != right.length) return false;
    var diff = 0;
    for (var index = 0; index < left.length; index++) {
      diff |= left.codeUnitAt(index) ^ right.codeUnitAt(index);
    }
    return diff == 0;
  }
}

/// Хранилище байтов, загруженных с телефона.
///
/// Черновик и сообщение ссылаются на содержимое по id: байты не попадают в
/// JSON и не раздувают SSE. После перезапуска демона файловое хранилище
/// сохраняет загрузки, поэтому черновик не превращается в битую ссылку.
abstract interface class CompanionUploadStore {
  /// Кладёт байты и возвращает id.
  Future<String> put(Uint8List bytes);

  /// Читает содержимое или `null`, если оно истекло или удалено.
  Future<Uint8List?> read(String id);

  /// Удаляет содержимое.
  Future<void> delete(String id);

  /// Убирает старые записи.
  void sweep();

  /// Освобождает ресурсы.
  void dispose();
}

/// Хранилище в памяти: используется в тестах и узких запусках без каталога.
final class MemoryCompanionUploadStore implements CompanionUploadStore {
  MemoryCompanionUploadStore({
    this.ttl = const Duration(days: 7),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration ttl;
  final DateTime Function() _now;
  final Map<String, _StoredCompanionUpload> _entries = {};

  @override
  Future<String> put(Uint8List bytes) async {
    sweep();
    final id = ApiTokenStore.generateApiToken();
    _entries[id] = _StoredCompanionUpload(bytes, _now());
    return id;
  }

  @override
  Future<Uint8List?> read(String id) async {
    final entry = _entries[id];
    if (entry == null) return null;
    if (_isExpired(entry.at)) {
      _entries.remove(id);
      return null;
    }
    entry.at = _now();
    return entry.bytes;
  }

  @override
  Future<void> delete(String id) async {
    _entries.remove(id);
  }

  @override
  void sweep() {
    _entries.removeWhere((_, entry) => _isExpired(entry.at));
  }

  @override
  void dispose() => _entries.clear();

  bool _isExpired(DateTime at) => !_now().isBefore(at.add(ttl));
}

final class _StoredCompanionUpload {
  _StoredCompanionUpload(this.bytes, this.at);

  final Uint8List bytes;
  DateTime at;
}

/// Файловое хранилище загрузок в каталоге данных приложения.
///
/// Имя файла — случайный id; исходное имя от пользователя не используется,
/// поэтому `../` и другие странности не превращаются в путь.
final class FileCompanionUploadStore implements CompanionUploadStore {
  FileCompanionUploadStore(
    this.directory, {
    this.ttl = const Duration(days: 7),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Directory directory;
  final Duration ttl;
  final DateTime Function() _now;
  bool _created = false;

  Future<void> _ensure() async {
    if (_created) return;
    if (!directory.existsSync()) {
      await directory.create(recursive: true);
      FilePermissions.directory(directory);
    }
    _created = true;
  }

  @override
  Future<String> put(Uint8List bytes) async {
    sweep();
    await _ensure();
    final id = ApiTokenStore.generateApiToken();
    final file = _fileFor(id);
    if (file == null) throw const FileSystemException('bad upload id');
    await file.writeAsBytes(bytes, flush: true);
    FilePermissions.file(file);
    return id;
  }

  @override
  Future<Uint8List?> read(String id) async {
    await _ensure();
    final file = _fileFor(id);
    if (file == null || !file.existsSync()) return null;
    final stat = file.statSync();
    if (_isExpired(stat.modified)) {
      await _delete(file);
      return null;
    }
    try {
      final bytes = await file.readAsBytes();
      // Продлеваем жизнь вложению, пока оно нужно открытому черновику.
      await file.setLastModified(_now());
      return bytes;
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> delete(String id) async {
    final file = _fileFor(id);
    if (file != null && file.existsSync()) await _delete(file);
  }

  @override
  void sweep() {
    if (!directory.existsSync()) return;
    for (final entity in directory.listSync()) {
      if (entity is! File) continue;
      try {
        if (_isExpired(entity.statSync().modified)) {
          entity.deleteSync();
        }
      } on FileSystemException {
        // Файл уже удалён или занят: следующий sweep повторит попытку.
      }
    }
  }

  @override
  void dispose() {
    // Файлы переживают остановку демона: на них ссылаются черновики.
    // Сбрасываем только признак созданного каталога.
    _created = false;
  }

  bool _isExpired(DateTime at) => !_now().isBefore(at.add(ttl));

  File? _fileFor(String id) {
    // Id — 32 случайных байта в base64url без padding. Проверка не даёт
    // подставить путь или имя служебного файла.
    if (!RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(id)) return null;
    return File(p.join(directory.path, '$id.bin'));
  }

  Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      // Параллельный sweep уже удалил файл.
    }
  }
}
