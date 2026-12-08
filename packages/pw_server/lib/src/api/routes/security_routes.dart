import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/core/security/security_audit.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/settings_support.dart';

/// Аудит безопасности по запросу из интерфейса.
///
/// Класс не импортирует другие маршруты: общее состояние доступно через [ApiKernel].
final class SecurityRoutes {
  SecurityRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  Future<void> securityAudit(HttpRequest request) async {
    final report = await kernel.kRequireSecurityAuditApi().run(
      mode: SecurityRunMode.headless,
    );
    kernel.kJson(request.response, HttpStatus.ok, securityReportToJson(report));
  }
}
