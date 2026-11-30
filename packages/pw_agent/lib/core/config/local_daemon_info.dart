import 'dart:convert';

/// Версия протокола локального демона.
const localDaemonProtocol = 1;

/// Данные, которые демон публикует для локального GUI.
///
/// Файл с этими данными имеет права `0600`. Токен нужен для доступа к
/// loopback API; если он не помещается в файл, GUI читает его из OS-keyring.
final class LocalDaemonInfo {
  const LocalDaemonInfo({
    required this.pid,
    required this.port,
    this.token = '',
    this.localToken = '',
    required this.startedAt,
    this.protocol = localDaemonProtocol,
  });

  factory LocalDaemonInfo.fromJson(Map<String, dynamic> json) =>
      LocalDaemonInfo(
        protocol: json['protocol'] is num
            ? (json['protocol'] as num).toInt()
            : 0,
        pid: json['pid'] is num ? (json['pid'] as num).toInt() : 0,
        port: json['port'] is num ? (json['port'] as num).toInt() : 0,
        token: '${json['token'] ?? ''}',
        localToken: '${json['localToken'] ?? ''}',
        startedAt:
            DateTime.tryParse('${json['startedAt'] ?? ''}')?.toUtc() ??
            DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      );

  final int protocol;
  final int pid;
  final int port;

  /// Токен API. Пустая строка означает, что токен лежит в keyring.
  final String token;

  /// Токен локального bootstrap политики подтверждений.
  ///
  /// Отдельный от [token]: API-токен знает любое подключённое устройство, а
  /// этот токен остаётся в `daemon.json` на машине агента и доказывает, что
  /// запрос пришёл от приложения рядом с демоном. Через SSH-туннель или
  /// reverse proxy адрес запроса тоже выглядит локальным, поэтому без токена
  /// bootstrap запрещён.
  final String localToken;

  final DateTime startedAt;

  bool get isValid => protocol == localDaemonProtocol && pid > 0 && port > 0;

  LocalDaemonInfo copyWith({
    int? protocol,
    int? pid,
    int? port,
    String? token,
    String? localToken,
    DateTime? startedAt,
  }) => LocalDaemonInfo(
    protocol: protocol ?? this.protocol,
    pid: pid ?? this.pid,
    port: port ?? this.port,
    token: token ?? this.token,
    localToken: localToken ?? this.localToken,
    startedAt: startedAt ?? this.startedAt,
  );

  Map<String, Object?> toJson() => {
    'protocol': protocol,
    'pid': pid,
    'port': port,
    if (token.isNotEmpty) 'token': token,
    if (localToken.isNotEmpty) 'localToken': localToken,
    'startedAt': startedAt.toUtc().toIso8601String(),
  };

  String encode() => jsonEncode(toJson());

  static LocalDaemonInfo? decode(String raw) {
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return null;
      final info = LocalDaemonInfo.fromJson(Map<String, dynamic>.from(json));
      return info.isValid ? info : null;
    } on FormatException {
      return null;
    }
  }
}
