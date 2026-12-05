/// Клиент Hugging Face для выбора файлов модели.
///
/// Агент сам ходит в HF: токен закрытых репозиториев не попадает в браузер.
/// Список файлов нужен интерфейсу, чтобы сопоставить роли и показать размер.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/security/secret_store.dart';

/// Запрашивает репозиторий Hugging Face.
final class HuggingFaceClient {
  HuggingFaceClient(this._secrets, {http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;

  static const _endpoint = 'https://huggingface.co';

  final SecretStore _secrets;
  final http.Client Function() _clientFactory;
  http.Client? _client;

  /// Возвращает ревизию и список файлов репозитория.
  Future<SpeechRepository> inspect(String input) async {
    final repoId = _parseRepoId(input);
    final token = await _secrets.read(huggingFaceTokenKey);
    final uri = Uri.parse('$_endpoint/api/models/$repoId?blobs=true');
    final response = await _get(uri, token);
    _checkStatus(response, repoId);
    final decoded = _decode(response);
    if (decoded is! Map) {
      throw const SpeechException(
        'huggingface_bad_response',
        'Hugging Face returned an unexpected response',
      );
    }
    final sha = decoded['sha'];
    if (sha is! String || sha.isEmpty) {
      // Ревизия — часть манифеста: без commit SHA нельзя обещать, что файлы
      // не изменятся. Не подменяем её плавающей веткой.
      throw const SpeechException(
        'huggingface_bad_response',
        'Hugging Face did not return a repository revision',
      );
    }
    final revision = sha;
    final files = await _tree(repoId, revision, token);
    final listed =
        (files ??
              <SpeechRepositoryFile>[
                for (final item in decoded['siblings'] as List? ?? const [])
                  if (item is Map) ?_file(item, 'rfilename'),
              ])
          ..sort((a, b) => a.path.compareTo(b.path));
    return SpeechRepository(repoId: repoId, revision: revision, files: listed);
  }

  Future<http.Response> _get(Uri uri, String? token) async {
    try {
      final request = http.Request('GET', uri);
      request.headers['Accept'] = 'application/json';
      if (token != null && token.isNotEmpty) {
        request.headers['Authorization'] = 'Bearer $token';
      }
      final streamed = await _clientOrCreate()
          .send(request)
          .timeout(const Duration(seconds: 30));
      return await http.Response.fromStream(streamed)
          .timeout(const Duration(seconds: 30));
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot inspect Hugging Face repo', error, stack);
      Error.throwWithStackTrace(
        SpeechException(
          'huggingface_unavailable',
          'cannot reach Hugging Face: $error',
        ),
        stack,
      );
    }
  }

  static void _checkStatus(http.Response response, String repoId) {
    if (response.statusCode == HttpStatus.unauthorized ||
        response.statusCode == HttpStatus.forbidden) {
      throw const SpeechException(
        'huggingface_auth',
        'Hugging Face rejected the token or the repository is private',
      );
    }
    if (response.statusCode == HttpStatus.notFound) {
      throw SpeechException(
        'huggingface_not_found',
        'repository $repoId was not found',
      );
    }
    if (response.statusCode != HttpStatus.ok) {
      throw SpeechException(
        'huggingface_failed',
        'Hugging Face returned HTTP ${response.statusCode}',
      );
    }
  }

  static Object? _decode(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException catch (error, stack) {
      Error.throwWithStackTrace(
        SpeechException(
          'huggingface_bad_response',
          'cannot parse Hugging Face response: ${error.message}',
        ),
        stack,
      );
    }
  }

  static SpeechRepositoryFile? _file(Map item, String pathKey) {
    final path = item[pathKey];
    if (path is! String || path.isEmpty || path.endsWith('/')) return null;
    final lfs = item['lfs'];
    final size = (lfs is Map ? lfs['size'] : null) ?? item['size'];
    final hash = lfs is Map ? lfs['oid'] ?? lfs['sha256'] : null;
    return SpeechRepositoryFile(
      path: path,
      sizeBytes: size is num ? size.toInt() : 0,
      sha256: hash is String ? hash : null,
    );
  }

  Future<List<SpeechRepositoryFile>?> _tree(
    String repoId,
    String revision,
    String? token,
  ) async {
    final first = Uri.parse(
      '$_endpoint/api/models/$repoId/tree/$revision?recursive=true',
    );
    final files = <SpeechRepositoryFile>[];
    final visited = <Uri>{};
    Uri? page = first;
    while (page != null) {
      // Курсор задаёт сервер. Никогда не пересылаем токен на другой origin,
      // а циклическая ссылка не должна оставлять диалог в вечной загрузке.
      if (page.scheme != first.scheme ||
          page.authority != first.authority ||
          page.path != first.path ||
          !visited.add(page)) {
        throw const SpeechException(
          'huggingface_bad_response',
          'invalid repository pagination link',
        );
      }
      final response = await _get(page, token);
      // Старый endpoint может предоставлять только siblings. Если же дерево
      // уже началось, ошибка следующей страницы — это не полный список.
      if (page == first && response.statusCode == HttpStatus.notFound) {
        return null;
      }
      _checkStatus(response, repoId);
      final rows = _decode(response);
      if (rows is! List) {
        throw const SpeechException(
          'huggingface_bad_response',
          'expected a repository tree page',
        );
      }
      for (final row in rows) {
        if (row is! Map || row['type'] != 'file') continue;
        if (_file(row, 'path') case final file?) files.add(file);
      }
      page = _nextPage(page, response.headers['link']);
    }
    return files;
  }

  static Uri? _nextPage(Uri page, String? header) {
    if (header == null) return null;
    for (final link in RegExp(r'<([^>]+)>([^<]*)').allMatches(header)) {
      if (RegExp(
        r';\s*rel\s*=\s*(?:"next"|next)\s*(?:[,;]|$)',
        caseSensitive: false,
      ).hasMatch(link[2]!)) {
        return page.resolve(link[1]!);
      }
    }
    return null;
  }

  /// Принимает `owner/repo`, полную ссылку HF или `owner/repo/tree/main`.
  static String _parseRepoId(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      throw const SpeechException(
        'huggingface_bad_repo',
        'repository id is empty',
      );
    }
    if (value.contains('://')) {
      final uri = Uri.tryParse(value);
      if (uri != null) {
        final segments = uri.pathSegments;
        if (segments.length >= 2) {
          value = '${segments.first}/${segments[1]}';
        }
      }
    }
    value = value.replaceFirst(RegExp(r'^/+'), '');
    final slash = value.split('/');
    final owner = slash.first;
    if (slash.length < 2 ||
        owner.isEmpty ||
        slash[1].isEmpty ||
        !RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(owner) ||
        !RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(slash[1])) {
      throw SpeechException(
        'huggingface_bad_repo',
        'expected repository id like owner/repo, got "$input"',
      );
    }
    return '$owner/${slash[1]}';
  }

  http.Client _clientOrCreate() => _client ??= _clientFactory();

  /// Освобождает соединения с Hugging Face.
  void close() {
    _client?.close();
    _client = null;
  }
}
