import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Алфавит одноразовых кодов сопряжения.
///
/// Без похожих символов (`0/O`, `1/I/L`): код диктуют и вводят руками. 32
/// символа — это ровно 5 бит на знак, поэтому 10 знаков дают 50 бит энтропии.
const _pairingAlphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

/// Выданное окно сопряжения.
///
/// Код показывается один раз при создании и не хранится в открытом виде: в
/// сервисе лежит только SHA-256. [id] нужен, чтобы отменить конкретное окно.
final class DevicePairingGrant {
  const DevicePairingGrant({
    required this.id,
    required this.code,
    required this.codeHash,
    required this.createdAt,
    required this.expiresAt,
  });

  final String id;

  /// Код в открытом виде. Живёт только в ответе на создание окна.
  final String code;

  /// SHA-256 кода в hex. Используется для поиска при вводе.
  final String codeHash;

  final DateTime createdAt;
  final DateTime expiresAt;

  /// Истекло ли окно к моменту [at].
  bool isExpiredAt(DateTime at) => !at.isBefore(expiresAt);
}

/// Результат успешного погашения кода.
final class DevicePairingClaim {
  const DevicePairingClaim(this.grant, this.deviceId);

  final DevicePairingGrant grant;

  /// Устройство, которое ввело код. Приходит из заголовка `X-Client-Id`.
  final String deviceId;
}

/// Одноразовые коды сопряжения устройств.
///
/// Сервис живёт в памяти процесса: перезапуск сервера инвалидирует все
/// невыданные коды. Это правильно — окно сопряжения короткое, а хранить
/// секреты в базе без нужды незачем.
final class DevicePairingService {
  DevicePairingService({
    this.ttl = const Duration(minutes: 5),
    this.maxActive = 8,
    DateTime Function()? now,
    String Function()? codeGenerator,
    String Function()? idGenerator,
  }) : _now = now ?? DateTime.now,
       _codeGenerator = codeGenerator ?? _generateCode,
       _idGenerator = idGenerator ?? _generateId;

  /// Сколько действует код с момента создания.
  final Duration ttl;

  /// Сколько окон может быть открыто одновременно.
  ///
  /// Старые окна вытесняются: пользователь обычно сопрягает одно устройство
  /// за раз, а неограниченный список стал бы способом перебора.
  final int maxActive;

  final DateTime Function() _now;
  final String Function() _codeGenerator;
  final String Function() _idGenerator;
  final Map<String, DevicePairingGrant> _grants = {};

  /// Открывает окно и возвращает код.
  ///
  /// Ранее открытые окна остаются действительными до своего срока: пользователь
  /// может начать сопряжение на двух устройствах. При переполнении удаляется
  /// самое старое окно.
  DevicePairingGrant start() {
    sweep();
    final at = _now();
    final code = _codeGenerator();
    final grant = DevicePairingGrant(
      id: _idGenerator(),
      code: code,
      codeHash: hashPairingCode(code),
      createdAt: at,
      expiresAt: at.add(ttl),
    );
    _grants[grant.id] = grant;
    while (_grants.length > maxActive) {
      final oldest = _grants.values.reduce(
        (a, b) => a.createdAt.isBefore(b.createdAt) ? a : b,
      );
      _grants.remove(oldest.id);
    }
    return grant;
  }

  /// Активные окна без открытых кодов.
  ///
  /// Отдавать сам код повторно нельзя: он показывается один раз. Список нужен
  /// интерфейсу для отмены.
  List<DevicePairingGrant> active() {
    sweep();
    return [..._grants.values]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
  }

  /// Отменяет окно по id.
  bool cancel(String id) {
    sweep();
    return _grants.remove(id) != null;
  }

  /// Погашает код и связывает его с [deviceId].
  ///
  /// Возвращает `null` для неизвестного, истёкшего или уже использованного
  /// кода: разные ответы позволили бы отличить «почти угадал» от «не угадал».
  DevicePairingClaim? claim(String code, String deviceId) {
    final key = deviceId.trim();
    if (key.isEmpty) return null;
    final match = find(code);
    if (match == null) return null;
    _grants.remove(match.id);
    return DevicePairingClaim(match, key);
  }

  /// Находит окно по коду, не гася его.
  ///
  /// Нужно, чтобы сервер мог сначала записать устройство и только потом
  /// погасить код: сбой записи не должен сжигать единственную попытку.
  /// `null` — код неизвестен или истёк; уже погашенное окно тоже не находится.
  DevicePairingGrant? find(String code) {
    sweep();
    final hash = hashPairingCode(code);
    for (final grant in _grants.values) {
      if (_constantTimeEquals(grant.codeHash, hash)) return grant;
    }
    return null;
  }

  /// Удаляет истёкшие окна.
  void sweep() {
    final at = _now();
    _grants.removeWhere((_, grant) => grant.isExpiredAt(at));
  }

  /// Нормализует код из пользовательского ввода.
  ///
  /// Пробелы, дефисы и регистр не важны: код часто переписывают с экрана.
  /// Остальные символы отбрасываются, чтобы строка не стала каналом для
  /// управления чем-то ещё.
  static String normalizeCode(String value) {
    final buffer = StringBuffer();
    for (final unit in value.toUpperCase().codeUnits) {
      // Код короткий; остальное — мусор. Ограничение не даёт огромному телу
      // заставить сервер перебирать мегабайты ради десяти знаков.
      if (buffer.length >= 32) break;
      final char = String.fromCharCode(unit);
      if (_pairingAlphabet.contains(char)) buffer.write(char);
    }
    return buffer.toString();
  }

  /// SHA-256 нормализованного кода в hex.
  static String hashPairingCode(String code) =>
      sha256.convert(utf8.encode(normalizeCode(code))).toString();

  static String _generateCode() {
    final random = Random.secure();
    final units = [
      for (var index = 0; index < 10; index++)
        _pairingAlphabet[random.nextInt(_pairingAlphabet.length)],
    ];
    return '${units.sublist(0, 5).join()}-${units.sublist(5).join()}';
  }

  static String _generateId() {
    final random = Random.secure();
    return [
      for (var index = 0; index < 16; index++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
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
