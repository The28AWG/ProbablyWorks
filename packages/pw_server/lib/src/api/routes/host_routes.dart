import 'dart:async';
import 'dart:io';

import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/chat_support.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Хосты: список, сохранение, проверка и доверие рабочей папке.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class HostRoutes {
  HostRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> hosts(HttpRequest request) async {
    final hosts = await (kernel.kHostsApi?.hosts() ?? kernel.kBackend.hosts());
    kernel.kJson(request.response, HttpStatus.ok, {
      'hosts': [for (final host in hosts) hostJson(host)],
    });
  }

  Future<void> saveHost(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    final api = kernel.kRequireHostsApi();
    final host = hostFromJson(id, body);
    final existing = (await api.hosts())
        .where((item) => item.id == id)
        .firstOrNull;
    final environment = stringMap(body['environment']);
    await api.saveHost(
      // Без environment сохраняем прежние переменные: редактирование хоста
      // не должно их стирать.
      existing == null || environment != null
          ? host
          : host.copyWith(environment: existing.environment),
      secret: body['secret'] as String?,
      privateKeyPem: body['privateKeyPem'] as String?,
      environment: environment,
      expectedRevision: kernel.kExpectedRevisionOf(body),
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  Future<void> testHost(HttpRequest request, String id) async {
    final body = await kernel.kBody(request);
    await kernel.kRequireHostsApi().testHost(hostFromJson(id, body));
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }

  /// Один каталог Host для файлового менеджера. Путь передаётся в query,
  /// чтобы имена с пробелами и `?` не нужно было кодировать в теле GET.
  Future<void> browseDirectory(HttpRequest request, String id) async {
    final path = request.uri.queryParameters['path'];
    final directory = await kernel.kRequireHostsApi().browseDirectory(
      id,
      path: path,
    );
    kernel.kJson(request.response, HttpStatus.ok, {
      'directory': directory.toJson(),
    });
  }

  Future<void> trustHost(HttpRequest request, String hostId) async {
    final body = await kernel.kBody(request);
    final workspace = kernel.kString(body, 'workspace');
    await kernel.kRequireChatApi().settings.setTrusted(
      hostId,
      workspace,
      trusted: body['trusted'] != false,
    );
    kernel.kJson(request.response, HttpStatus.noContent, {});
  }
}
