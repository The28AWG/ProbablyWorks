import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:pw_server/src/api/api_token.dart';

/// Алфавит короткого кода гостевой передачи.
///
/// Без похожих символов: код читают с чужого экрана и вводят руками на
/// исходном устройстве. 31 знак даёт около 4,95 бита на символ; шесть знаков —
/// примерно 29,7 бита энтропии. От перебора защищает ограничение попыток и то,
/// что ввод доступен только владельцу чата.
const _guestCodeAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

/// Что разрешено гостевому экрану.
///
/// `read` — только смотреть историю чата. `approve` — дополнительно
/// подтверждать или отклонять ожидающие запросы агента. Ни один режим не даёт
/// писать в чат: передача управления остаётся отдельной транзакцией handoff
/// между своими экранами.
enum GuestHandoffScope {
  read,
  approve;

  /// Разбирает значение из тела запроса. Неизвестное значение — `null`:
  /// сервер отвечает ошибкой, а не подставляет режим молча.
  static GuestHandoffScope? parse(Object? raw) {
    for (final scope in values) {
      if (scope.name == raw) return scope;
    }
    return null;
  }
}

/// Состояние гостевой передачи.
///
/// `pending` — ссылка открыта, но владелец ещё не ввёл код с чужого экрана.
/// `approved` — доступ выдан до истечения срока. Истёкшие и отозванные записи
/// удаляются из реестра: у них нет состояния, которое стоило бы показывать.
enum GuestHandoffStatus { pending, approved, expired, revoked }

/// Короткоживущий доступ к одному чату для устройства без `clientId`.
///
/// Секрет из QR в открытом виде не хранится: в реестре только SHA-256. Код
/// нужен для подтверждения на исходном устройстве, а capability — для
/// последующих запросов гостевого экрана. Секрет и capability живут в памяти
/// процесса, как `resumeSecret` клиентской сессии, и исчезают вместе с
/// перезапуском сервера.
final class GuestHandoffGrant {
  GuestHandoffGrant({
    required this.id,
    required this.secretHash,
    required this.code,
    required this.codeHash,
    required this.chatId,
    required this.chatTitle,
    required this.scope,
    required this.createdBySessionId,
    required this.createdAt,
    required this.expiresAt,
  });

  final String id;

  /// SHA-256 секрета из fragment ссылки.
  final String secretHash;

  /// Код в открытом виде. Его получает только гостевой экран по секрету;
  /// владелец чата вводит код, но не видит его заранее.
  final String code;

  /// SHA-256 нормализованного кода.
  final String codeHash;

  final String chatId;

  /// Заголовок на момент создания: гостевой экран может не знать список чатов.
  final String chatTitle;

  final GuestHandoffScope scope;

  /// Представление, открывшее доступ. Только оно подтверждает и отзывает
  /// передачу; после его исчезновения доступ закрывается.
  final String createdBySessionId;

  final DateTime createdAt;
  final DateTime expiresAt;

  GuestHandoffStatus status = GuestHandoffStatus.pending;

  /// Подпись гостевого устройства из его запроса. Не является
  /// идентификатором и не даёт прав: нужна только для сообщения владельцу.
  String targetName = '';

  /// Токен гостевого экрана. Хранится в памяти открыто: его нужно отдавать
  /// при каждом опросе статуса, иначе потерянный ответ оставил бы экран без
  /// доступа. Срок жизни — не дольше самого grant.
  String? capability;

  /// Поколение доступа. Растёт при подтверждении: по нему владелец и
  /// гостевой экран отличают выданный доступ от прежнего.
  int generation = 0;

  /// Сколько раз владелец ошибся с кодом. После предела grant закрывается:
  /// подбор кода становится бессмысленным.
  int confirmAttempts = 0;

  DateTime? approvedAt;

  /// Запись ещё действует к моменту [at] и находится в ожидании.
  bool isPendingAt(DateTime at) =>
      status == GuestHandoffStatus.pending && at.isBefore(expiresAt);

  /// Доступ выдан и ещё не истёк.
  bool isApprovedAt(DateTime at) =>
      status == GuestHandoffStatus.approved && at.isBefore(expiresAt);
}

/// Результат открытия доступа: запись реестра и секрет для QR.
///
/// Секрет не хранится в grant: после ответа сервер знает только его хеш, а
/// ссылка живёт у исходного устройства и гостя.
final class GuestHandoffStart {
  const GuestHandoffStart({required this.grant, required this.secret});

  final GuestHandoffGrant grant;
  final String secret;
}

/// Итог подтверждения кодом.
///
/// Сервер различает причины только для владельца чата: гостю все они
/// выглядят одинаковым отказом.
final class GuestHandoffConfirmResult {
  const GuestHandoffConfirmResult.accepted(this.grant) : failure = null;

  const GuestHandoffConfirmResult.rejected(this.failure) : grant = null;

  final GuestHandoffGrant? grant;

  /// `null` — код принят.
  final GuestHandoffConfirmFailure? failure;

  bool get accepted => grant != null;
}

/// Почему подтверждение не состоялось.
enum GuestHandoffConfirmFailure {
  /// Запись неизвестна, уже закрыта или принадлежит другому экрану.
  unavailable,

  /// Введён неверный код.
  wrongCode,

  /// Попытки кончились, ссылка закрыта.
  attemptsExhausted,
}

/// Реестр гостевых передач. Живёт только в памяти процесса.
///
/// Как сессии и handoff, передачи не переживают перезапуск: после restart
/// клиент получает новый `instanceId` и обязан выдать новую ссылку.
final class GuestHandoffRegistry {
  GuestHandoffRegistry({
    this.ttl = const Duration(minutes: 15),
    this.sweepInterval = const Duration(seconds: 30),
    this.maxPending = 8,
    this.maxConfirmAttempts = 5,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now {
    _sweepTimer = Timer.periodic(sweepInterval, (_) => sweep());
  }

  /// Сколько действует ссылка.
  ///
  /// Пятнадцати минут достаточно, чтобы показать чат на телевизоре или
  /// компьютере коллеги, и мало, чтобы ссылка осталась живой до завтра.
  final Duration ttl;

  final Duration sweepInterval;

  /// Сколько ожидающих ссылок можно открыть одновременно.
  ///
  /// Подтверждённые доступы не вытесняются: пользователь может открыть новый
  /// QR, не закрывая уже показываемый экран.
  final int maxPending;

  /// Предел ошибок с кодом на одну ссылку.
  final int maxConfirmAttempts;

  final DateTime Function() _now;
  final Map<String, GuestHandoffGrant> _grants = {};
  Timer? _sweepTimer;

  /// Вызывается, когда ссылка истекла, вытеснена или закрыта превышением
  /// попыток. Сервер сообщает исходному экрану, чтобы диалог с QR не висел с
  /// неработающей ссылкой.
  void Function(List<GuestHandoffGrant> grants, String reason)? onClosed;

  DateTime get now => _now();

  /// Открывает ссылку и возвращает секрет для QR.
  GuestHandoffStart start({
    required String chatId,
    required String chatTitle,
    required String sessionId,
    required GuestHandoffScope scope,
  }) {
    sweep();
    final at = now;
    final secret = ApiTokenStore.generateApiToken();
    final code = _generateCode();
    final grant = GuestHandoffGrant(
      id: ApiTokenStore.generateApiToken(),
      secretHash: hashSecret(secret),
      code: code,
      codeHash: hashGuestCode(code),
      chatId: chatId,
      chatTitle: chatTitle,
      scope: scope,
      createdBySessionId: sessionId,
      createdAt: at,
      expiresAt: at.add(ttl),
    );
    _grants[grant.id] = grant;
    final evicted = <GuestHandoffGrant>[];
    var pending = _grants.values
        .where((item) => item.status == GuestHandoffStatus.pending)
        .length;
    while (pending > maxPending) {
      final oldest = _grants.values
          .where((item) => item.status == GuestHandoffStatus.pending)
          .reduce((a, b) => a.createdAt.isBefore(b.createdAt) ? a : b);
      _grants.remove(oldest.id);
      oldest.status = GuestHandoffStatus.expired;
      evicted.add(oldest);
      pending--;
    }
    if (evicted.isNotEmpty) onClosed?.call(evicted, 'expired');
    return GuestHandoffStart(grant: grant, secret: secret);
  }

  /// Находит запись по секрету из fragment. Неизвестный и истёкший секрет
  /// неразличимы: гость получает один и тот же отказ.
  GuestHandoffGrant? find(String secret) {
    sweep();
    final key = secret.trim();
    if (key.isEmpty) return null;
    final hash = hashSecret(key);
    for (final grant in _grants.values) {
      if (_constantTimeEquals(grant.secretHash, hash)) return grant;
    }
    return null;
  }

  /// Запись по id. Секрет при этом не нужен: id есть только у владельца.
  GuestHandoffGrant? byId(String id) {
    sweep();
    return _grants[id];
  }

  /// Находит действующий доступ по capability гостевого экрана.
  GuestHandoffGrant? byCapability(String token) {
    sweep();
    final key = token.trim();
    if (key.isEmpty) return null;
    for (final grant in _grants.values) {
      final capability = grant.capability;
      if (capability == null || grant.status != GuestHandoffStatus.approved) {
        continue;
      }
      if (_constantTimeEquals(capability, key)) return grant;
    }
    return null;
  }

  /// Запоминает подпись гостевого экрана при первом открытии ссылки.
  ///
  /// Имя не влияет на доступ и не может перезаписать уже известное: экран,
  /// который первым открыл ссылку, и остаётся подписью.
  void rememberTarget(GuestHandoffGrant grant, String name) {
    final cleaned = name.trim();
    if (cleaned.isEmpty || grant.targetName.isNotEmpty) return;
    grant.targetName = cleaned.length <= 80
        ? cleaned
        : String.fromCharCodes(cleaned.codeUnits.take(80));
  }

  /// Подтверждает доступ кодом с исходного устройства.
  ///
  /// Подтвердить может только представление, открывшее ссылку. Повторное
  /// подтверждение уже принятой записи идемпотентно: гостевой экран мог не
  /// получить ответ и повторить опрос.
  GuestHandoffConfirmResult confirm({
    required String id,
    required String code,
    required String sessionId,
  }) {
    sweep();
    final grant = _grants[id];
    if (grant == null || grant.createdBySessionId != sessionId) {
      return const GuestHandoffConfirmResult.rejected(
        GuestHandoffConfirmFailure.unavailable,
      );
    }
    if (grant.status == GuestHandoffStatus.approved) {
      return GuestHandoffConfirmResult.accepted(grant);
    }
    if (!grant.isPendingAt(now)) {
      _grants.remove(id);
      return const GuestHandoffConfirmResult.rejected(
        GuestHandoffConfirmFailure.unavailable,
      );
    }
    final matches = _constantTimeEquals(grant.codeHash, hashGuestCode(code));
    if (!matches) {
      grant.confirmAttempts++;
      if (grant.confirmAttempts >= maxConfirmAttempts) {
        _grants.remove(id);
        grant.status = GuestHandoffStatus.expired;
        onClosed?.call([grant], 'attempts_exhausted');
        return const GuestHandoffConfirmResult.rejected(
          GuestHandoffConfirmFailure.attemptsExhausted,
        );
      }
      return const GuestHandoffConfirmResult.rejected(
        GuestHandoffConfirmFailure.wrongCode,
      );
    }
    grant
      ..status = GuestHandoffStatus.approved
      ..approvedAt = now
      ..generation += 1
      ..capability = ApiTokenStore.generateApiToken();
    return GuestHandoffConfirmResult.accepted(grant);
  }

  /// Отзывает ссылку или уже выданный доступ.
  ///
  /// Возвращает `null`, если запись неизвестна или принадлежит другому
  /// представлению: чужой экран не может закрыть чужой доступ.
  GuestHandoffGrant? revoke(String id, String sessionId) {
    final grant = _grants[id];
    if (grant == null || grant.createdBySessionId != sessionId) return null;
    _grants.remove(id);
    grant.status = GuestHandoffStatus.revoked;
    return grant;
  }

  /// Закрывает всё, что связано с исчезнувшим исходным представлением.
  List<GuestHandoffGrant> cleanupSession(String sessionId) {
    final closed = <GuestHandoffGrant>[];
    for (final entry in [..._grants.entries]) {
      if (entry.value.createdBySessionId != sessionId) continue;
      _grants.remove(entry.key);
      entry.value.status = GuestHandoffStatus.revoked;
      closed.add(entry.value);
    }
    return closed;
  }

  /// Закрывает доступы к удалённому чату.
  List<GuestHandoffGrant> cleanupChat(String chatId) {
    final closed = <GuestHandoffGrant>[];
    for (final entry in [..._grants.entries]) {
      if (entry.value.chatId != chatId) continue;
      _grants.remove(entry.key);
      entry.value.status = GuestHandoffStatus.revoked;
      closed.add(entry.value);
    }
    return closed;
  }

  /// Убирает истёкшие ссылки и сообщает о них.
  void sweep() {
    final at = now;
    final expired = <GuestHandoffGrant>[];
    for (final entry in [..._grants.entries]) {
      if (at.isBefore(entry.value.expiresAt)) continue;
      _grants.remove(entry.key);
      entry.value.status = GuestHandoffStatus.expired;
      expired.add(entry.value);
    }
    if (expired.isEmpty) return;
    onClosed?.call(expired, 'expired');
  }

  /// Останавливает таймер. Данные не нужны: реестр живёт вместе с сервером.
  void dispose() {
    _sweepTimer?.cancel();
    _sweepTimer = null;
    _grants.clear();
  }

  /// SHA-256 секрета в hex.
  static String hashSecret(String secret) =>
      sha256.convert(utf8.encode(secret.trim())).toString();

  /// SHA-256 нормализованного кода в hex.
  static String hashGuestCode(String code) =>
      sha256.convert(utf8.encode(normalizeCode(code))).toString();

  /// Нормализует код из пользовательского ввода.
  ///
  /// Пробелы, дефисы и регистр не важны: код переписывают с экрана. Остальные
  /// символы отбрасываются, чтобы строка не стала каналом для чего-то ещё.
  static String normalizeCode(String value) {
    final buffer = StringBuffer();
    for (final unit in value.toUpperCase().codeUnits) {
      if (buffer.length >= 32) break;
      final char = String.fromCharCode(unit);
      if (_guestCodeAlphabet.contains(char)) buffer.write(char);
    }
    return buffer.toString();
  }

  static String _generateCode() {
    final random = Random.secure();
    final units = [
      for (var index = 0; index < 6; index++)
        _guestCodeAlphabet[random.nextInt(_guestCodeAlphabet.length)],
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
