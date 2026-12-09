import 'dart:convert';
import 'dart:io';

import 'package:characters/characters.dart';

/// Ручная проверка контракта OpenRouter.
///
/// Скрипт скачивает `openapi.json` и проверяет маршруты, которые использует
/// приложение:
/// - чат: `/chat/completions` на версии `/api/v1`;
/// - Decisions: `/api/alpha/decisions` с operation server `https://openrouter.ai`.
///
/// Запуск из корня репозитория:
/// `dart run tool/ci/check_openrouter_api.dart`.
///
/// В CI и `tool/ci/check_local.sh` скрипт не входит: внешний API и сеть не
/// должны блокировать каждый коммит. Запускайте вручную при обновлении пакета
/// `openrouter` или перед изменением интеграции, как проверку зависимостей.
Future<void> main(List<String> args) async {
  final url = _urlArgument(args);
  final Map<String, Object?> spec;
  try {
    spec = await _fetchSpec(url);
  } on Object catch (error) {
    stderr
      ..writeln('Не удалось прочитать $url: $error')
      ..writeln('Проверьте сеть и повторите запуск.');
    exit(2);
  }

  final problems = checkOpenRouterSpec(spec);
  if (problems.isEmpty) {
    stdout.writeln('OpenRouter API совпадает с ожидаемым контрактом.');
    return;
  }
  stderr.writeln('OpenRouter API изменился:');
  for (final problem in problems) {
    stderr.writeln('- $problem');
  }
  stderr
    ..writeln()
    ..writeln(
      'Обновите провайдер, тест и docs/agent/LLM_PROVIDERS.md, '
      'затем эту проверку и PW-028 в docs/agent/ISSUES.md.',
    );
  exit(1);
}

/// Проверяет OpenAPI-документ и возвращает найденные расхождения.
///
/// Выделена отдельно, чтобы проверку можно было прогнать на сохранённом
/// `openapi.json` без сети.
List<String> checkOpenRouterSpec(Map<String, Object?> spec) {
  final problems = <String>[];
  final paths = spec['paths'];
  if (paths is! Map) return ['в openapi.json нет paths'];

  final chat = paths['/chat/completions'];
  if (chat is! Map) {
    problems.add('нет пути /chat/completions');
  } else {
    final servers = _serversOf(spec, chat);
    if (!servers.any(_isV1Server)) {
      problems.add(
        'чат больше не на /api/v1: '
        '${_endpoint(servers, '/chat/completions')}',
      );
    }
  }

  final decisions = paths['/api/alpha/decisions'];
  if (decisions is! Map) {
    problems.add('нет пути /api/alpha/decisions');
  } else {
    final servers = _serversOf(spec, decisions);
    if (!servers.any(_isOpenRouterRoot)) {
      problems.add(
        'Decisions больше не на корне openrouter.ai: '
        '${_endpoint(servers, '/api/alpha/decisions')}',
      );
    }
  }
  return problems;
}

/// Адрес OpenAPI-документа; `--url` нужен для локального файла или прокси.
String _urlArgument(List<String> args) {
  final index = args.indexOf('--url');
  if (index == -1) return 'https://openrouter.ai/openapi.json';
  if (index + 1 >= args.length) {
    stderr.writeln('Использование: dart run ... [--url <openapi.json>]');
    exit(2);
  }
  return args[index + 1];
}

Future<Map<String, Object?>> _fetchSpec(String url) async {
  final uri = Uri.parse(url);
  if (uri.scheme.isEmpty || uri.scheme == 'file') {
    return _decodeSpec(await File(uri.toFilePath()).readAsString());
  }
  final client = HttpClient();
  try {
    final request = await client.getUrl(uri);
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    return _decodeSpec(await response.transform(utf8.decoder).join());
  } finally {
    client.close(force: true);
  }
}

Map<String, Object?> _decodeSpec(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! Map<String, Object?>) {
    throw const FormatException('openapi.json is not a JSON object');
  }
  return decoded;
}

/// Серверы операции: operation > path item > корень документа.
List<String> _serversOf(Map<String, Object?> spec, Map<Object?, Object?> path) {
  final operation = path['post'];
  final operationServers = operation is Map
      ? _servers(operation['servers'])
      : null;
  if (operationServers != null) return operationServers;
  final pathServers = _servers(path['servers']);
  if (pathServers != null) return pathServers;
  return _servers(spec['servers']) ?? const [];
}

List<String>? _servers(Object? raw) {
  if (raw is! List) return null;
  return [
    for (final item in raw)
      if (item is Map && item['url'] is String) item['url'] as String,
  ];
}

bool _isV1Server(String url) {
  final normalized = url.endsWith('/')
      ? url.characters.getRange(0, url.length - 1).string
      : url;
  return normalized.endsWith('/api/v1');
}

bool _isOpenRouterRoot(String url) {
  final normalized = url.endsWith('/')
      ? url.characters.getRange(0, url.length - 1).string
      : url;
  return normalized == 'https://openrouter.ai';
}

String _endpoint(List<String> servers, String path) {
  if (servers.isEmpty) return path;
  return '${servers.first}$path';
}
