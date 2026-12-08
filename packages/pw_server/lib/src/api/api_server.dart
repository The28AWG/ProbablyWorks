import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_device_store.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/device_push_api.dart';
import 'package:pw_agent/agent/api/device_push_store.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/devices/device_request_service.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/state/domain_change_bus.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/api_rate_limiter.dart';
import 'package:pw_server/src/api/api_router.dart';
import 'package:pw_server/src/api/client_handoff.dart';
import 'package:pw_server/src/api/client_session.dart';
import 'package:pw_server/src/api/companion_upload.dart';
import 'package:pw_server/src/api/device_pairing.dart';
import 'package:pw_server/src/api/guest_handoff.dart';
import 'package:pw_server/src/api/routes/speech_routes.dart';
import 'package:pw_server/src/api/run_control.dart';
import 'package:pw_server/src/api/support/device_support.dart';
import 'package:pw_server/src/web/companion_page.dart';
import 'package:pw_server/src/web/guest_handoff_page.dart';
import 'package:pw_server/src/web/static_web.dart';

/// Локальный HTTP API поверх агента.
///
/// По умолчанию слушает loopback. Авторизация — `Authorization: Bearer <token>`.
/// API не запускает команды само: все действия идут через [AgentApi], а значит
/// через policy и карточки подтверждения. Доменные маршруты живут в отдельных
/// классах, здесь остаются приём соединения, CORS, лимиты и разбор пути.
final class ApiServer {
  ApiServer(
    AgentApi backend,
    String token, {
    InternetAddress? address,
    int port = 7787,
    ChatApi? chat,
    DataApi? dataApi,
    HostsApi? hosts,
    ProjectsApi? projects,
    AgentSettingsApi? settingsApi,
    McpApi? mcpApi,
    PluginApi? pluginApi,
    SecurityAuditApi? securityAuditApi,
    PushApi? pushApi,
    SpeechApi? speechApi,
    ApiAccessLog? accessLog,
    StaticWeb? web,
    Set<String> allowedOrigins = const {},
    bool requireSession = true,
    int maxConcurrentRequests = 32,
    Duration requestTimeout = const Duration(minutes: 5),
    Duration speechHelloTimeout = const Duration(seconds: 5),
    Duration speechIdleTimeout = const Duration(seconds: 20),
    ApiRateLimiter? rateLimiter,
    ClientSessionRegistry? clientSessions,
    ClientHandoffRegistry? handoffs,
    DeviceRequestService? deviceRequests,
    CompanionUploadRegistry? companionUploads,
    CompanionUploadStore? companionUploadStore,
    GuestHandoffRegistry? guestHandoffs,
    RunControlRegistry? runControls,
    String? companionBaseUrl,
    String? localBootstrapToken,
    ClientDeviceStore? clientDevices,
    DevicePushStore? devicePush,
    DevicePushApi? devicePushApi,
    DomainChangeBus? domainChanges,
    DevicePairingService? pairing,
    String? instanceId,
  }) : kernel = ApiKernel(
         backend,
         token,
         address: address,
         kPort: port,
         chat: chat,
         dataApi: dataApi,
         hosts: hosts,
         projects: projects,
         settingsApi: settingsApi,
         mcpApi: mcpApi,
         pluginApi: pluginApi,
         securityAuditApi: securityAuditApi,
         pushApi: pushApi,
         speechApi: speechApi,
         accessLog: accessLog,
         web: web,
         allowedOrigins: allowedOrigins,
         requireSession: requireSession,
         maxConcurrentRequests: maxConcurrentRequests,
         requestTimeout: requestTimeout,
         speechHelloTimeout: speechHelloTimeout,
         speechIdleTimeout: speechIdleTimeout,
         rateLimiter: rateLimiter,
         clientSessions: clientSessions,
         handoffs: handoffs,
         deviceRequests: deviceRequests,
         companionUploads: companionUploads,
         companionUploadStore: companionUploadStore,
         guestHandoffs: guestHandoffs,
         runControls: runControls,
         companionBaseUrl: companionBaseUrl,
         localBootstrapToken: localBootstrapToken,
         clientDevices: clientDevices,
         devicePush: devicePush,
         devicePushApi: devicePushApi,
         domainChanges: domainChanges,
         pairing: pairing,
         instanceId: instanceId,
       ) {
    router = ApiRouter(kernel);
  }

  /// Состояние доменов, журнал и сборка ответов.
  final ApiKernel kernel;

  /// Композиция доменных маршрутов.
  late final ApiRouter router;

  /// Идентификатор этого запуска. Новый процесс — новый id.
  String get instanceId => kernel.instanceId;

  /// Реестр запросов к устройствам для встроенного агента и тестов.
  DeviceRequestService get deviceRequests => kernel.kDeviceRequests;

  /// Версия протокола клиентских сессий.
  static const clientProtocol = ApiKernel.clientProtocol;

  DataApi? get dataApi => kernel.dataApi;
  AgentSettingsApi? get settingsApi => kernel.settingsApi;
  McpApi? get mcpApi => kernel.mcpApi;
  PluginApi? get pluginApi => kernel.pluginApi;
  SecurityAuditApi? get securityAuditApi => kernel.securityAuditApi;
  PushApi? get pushApi => kernel.pushApi;
  SpeechApi? get speechApi => kernel.speechApi;
  ApiAccessLog? get accessLog => kernel.accessLog;
  StaticWeb? get web => kernel.web;
  Set<String> get allowedOrigins => kernel.allowedOrigins;
  bool get requireSession => kernel.requireSession;
  int get maxConcurrentRequests => kernel.maxConcurrentRequests;
  Duration get requestTimeout => kernel.requestTimeout;
  Duration get speechHelloTimeout => kernel.speechHelloTimeout;
  Duration get speechIdleTimeout => kernel.speechIdleTimeout;
  String? get companionBaseUrl => kernel.companionBaseUrl;
  String? get localBootstrapToken => kernel.localBootstrapToken;
  ClientDeviceStore? get clientDevices => kernel.clientDevices;
  DevicePushStore? get devicePush => kernel.devicePush;
  DevicePushApi? get devicePushApi => kernel.devicePushApi;
  DomainChangeBus? get domainChanges => kernel.domainChanges;

  /// Запускает сервер и возвращает фактический порт (0 превращается в выбранный ОС).
  Future<int> start() async {
    if (kernel.httpServer != null) {
      throw StateError('API server is already running');
    }
    await kernel.kLoadDevices();
    // Журнал подписывается до приёма запросов: событие, пришедшее сразу после
    // старта, должно получить номер до первого SSE-подключения. Урезанный
    // бэкенд без потока событий журнал не получит; это не мешает остальным
    // маршрутам и видно в логе.
    kernel.kJournal.clear();
    kernel.kJournalReady = false;
    try {
      kernel.kJournalSub ??= kernel.kAllEvents().listen(
        kernel.kRecordJournalEvent,
        onError: (Object error, StackTrace stack) {
          // Журнал больше не полный: продолжать его нельзя, пусть клиенты
          // перечитывают снимки через `reset`.
          kernel.kJournalReady = false;
          AppLog.root.warning('SSE journal stream failed', error, stack);
        },
      );
      kernel.kJournalReady = true;
    } on Object catch (error, stack) {
      AppLog.root.warning('SSE journal is unavailable', error, stack);
    }
    final server = await HttpServer.bind(kernel.kAddress, kernel.kPort);
    kernel.httpServer = server;
    server
      ..idleTimeout = const Duration(seconds: 30)
      ..listen(_handle);
    return server.port;
  }

  Future<void> stop() async {
    await kernel.kFlushDeviceActivity();
    for (final response in [...kernel.kClients]) {
      await response.close();
    }
    kernel.kClients.clear();
    await kernel.kSessionChangesSub.cancel();
    await kernel.kDeviceRequestSub.cancel();
    await kernel.kDomainChangesSub?.cancel();
    await kernel.kSettingsChangesSub?.cancel();
    await kernel.kJournalSub?.cancel();
    kernel.kJournalSub = null;
    kernel.kStateFlushTimer?.cancel();
    kernel.kStateFlushTimer = null;
    kernel.kPendingStateAreas.clear();
    kernel.kPendingChatChanges.clear();
    kernel.kClientSessions.dispose();
    kernel.kHandoffs.dispose();
    if (kernel.kOwnsDeviceRequests) kernel.kDeviceRequests.dispose();
    kernel.kCompanionUploads.dispose();
    kernel.kCompanionStore.dispose();
    kernel.kGuestHandoffs.dispose();
    kernel.kRunControls.dispose();
    await kernel.kStateEvents.close();
    await kernel.httpServer?.close(force: true);
    kernel.httpServer = null;
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    final stopwatch = Stopwatch()..start();
    final requestId = _requestId(request);
    response.headers.set('x-request-id', requestId);
    var audit = true;
    var auth = 'ok';
    String? token;
    String? clientSession;
    String? errorCode;
    var sse = false;
    try {
      if (_applyCors(request, response)) {
        audit = false;
        return;
      }

      // Статика публичная и не должна расходовать API rate limit или слоты
      // одновременных запросов. API-пути остаются ниже, под токеном. Страница
      // компаньона тоже публичная, но обслуживается ниже под rate limit:
      // она принимает секрет окна, а не Bearer-токен.
      if (kernel.web case final staticWeb?
          when !_isApiPath(request.uri.path) &&
              !_isCompanionPagePath(request.uri.path) &&
              !_isGuestPagePath(request.uri.path)) {
        audit = false;
        await staticWeb.serve(request, response);
        return;
      }

      final remote = request.connectionInfo?.remoteAddress.address ?? 'unknown';
      final limit = kernel.kRateLimiter.consume(remote);
      if (!limit.allowed) {
        errorCode = 'rate_limited';
        kernel.kError(
          response,
          HttpStatus.tooManyRequests,
          'rate_limited',
          'too many requests',
          requestId: requestId,
          retryAfter: limit.retryAfter,
        );
        return;
      }

      if (request.method == 'GET' && request.uri.path == '/api/v1/health') {
        audit = false;
        kernel.kJson(response, HttpStatus.ok, {
          'ok': true,
          'version': '1',
          'instanceId': instanceId,
        });
        return;
      }

      // Лёгкая страница для телефона. Bearer-токен не нужен: ссылка несёт
      // узкое одноразовое окно, а секрет лежит во фрагменте URL.
      if (request.method == 'GET' && _isCompanionPagePath(request.uri.path)) {
        audit = false;
        _serveCompanionPage(request, response);
        return;
      }

      // Гостевой экран: один чат по ссылке из QR. Bearer-токена нет, секрет
      // лежит во фрагменте и проверяется публичным маршрутом.
      if (request.method == 'GET' && _isGuestPagePath(request.uri.path)) {
        audit = false;
        _serveGuestHandoffPage(request, response);
        return;
      }

      if (kernel.kActiveRequests >= kernel.maxConcurrentRequests) {
        errorCode = 'server_busy';
        kernel.kError(
          response,
          HttpStatus.serviceUnavailable,
          'server_busy',
          'server is busy',
          requestId: requestId,
          retryAfter: const Duration(seconds: 1),
        );
        return;
      }

      kernel.kActiveRequests++;
      try {
        final header = request.headers.value(HttpHeaders.authorizationHeader);
        if (header != null && header.startsWith('Bearer ')) {
          token = ApiAccessLog.fingerprint(header.replaceFirst('Bearer ', ''));
        }
        final companionRequest = _isCompanionApiPath(request.uri.path);
        final guestRequest = _isGuestApiPath(request.uri.path);
        if (!companionRequest &&
            !guestRequest &&
            !kernel.kAuthorized(request)) {
          auth = header == null ? 'missing' : 'invalid';
          errorCode = 'unauthorized';
          response.headers.set(
            HttpHeaders.wwwAuthenticateHeader,
            'Bearer realm="probablyworks"',
          );
          kernel.kError(
            response,
            HttpStatus.unauthorized,
            'unauthorized',
            'invalid token',
            requestId: requestId,
          );
          return;
        }
        if (companionRequest) {
          auth = 'companion';
        } else if (guestRequest) {
          auth = 'guest';
        }
        final sessionHeader = request.headers.value(
          ApiKernel.kClientSessionHeader,
        );
        if (!companionRequest && !guestRequest && !_sessionExempt(request)) {
          if (sessionHeader == null || sessionHeader.isEmpty) {
            if (kernel.requireSession) {
              errorCode = 'session_required';
              kernel.kError(
                response,
                HttpStatus.badRequest,
                'session_required',
                'X-Client-Session is required',
                requestId: requestId,
              );
              return;
            }
          } else {
            final lookup = kernel.kClientSessions.touch(sessionHeader);
            if (lookup.session case final session?) {
              clientSession = session.id;
              // Монитор — доска состояния, а не второй пульт. Проверка стоит
              // до маршрута, чтобы новый изменяющий маршрут не забыл её
              // повторить: исключения — только присутствие и транспортные
              // подписки, без которых сессия не живёт и не получает поток.
              if (session.isMonitor && !_monitorMayMutate(request)) {
                throw const AgentApiException(
                  HttpStatus.forbidden,
                  'monitor_read_only',
                  'monitor mode is read-only',
                );
              }
            } else {
              errorCode = 'session_expired';
              kernel.kError(
                response,
                HttpStatus.gone,
                errorCode,
                'session is unknown or expired',
                requestId: requestId,
              );
              return;
            }
          }
        }
        sse = request.method == 'GET' && request.uri.path == '/api/v1/events';
        final streaming =
            sse ||
            (request.method == 'GET' &&
                _isRunTerminalStreamPath(request.uri.path)) ||
            (request.method == 'GET' &&
                request.uri.path == '/api/v1/speech/stream');
        if (sse) {
          _writeAccess(
            request,
            requestId: requestId,
            event: 'api.sse.open',
            auth: auth,
            token: token,
            clientSession: clientSession,
            status: HttpStatus.ok,
            durationMs: 0,
          );
        }
        await _routeWithTimeout(request, sse: streaming);
      } finally {
        kernel.kActiveRequests--;
      }
    } on TimeoutException {
      errorCode = 'request_timeout';
      kernel.kError(
        response,
        HttpStatus.gatewayTimeout,
        'request_timeout',
        'request timed out',
        requestId: requestId,
      );
    } on AgentApiException catch (error) {
      errorCode = error.code;
      kernel.kError(
        response,
        error.status,
        error.code,
        error.message,
        requestId: requestId,
      );
    } on SpeechException catch (error) {
      // Ожидаемые ошибки распознавания: неверная модель, офлайн-модель в
      // потоковом маршруте или отсутствующий рантайм — это ответ клиенту, а
      // не internal_error.
      errorCode = error.code;
      kernel.kError(
        response,
        SpeechRoutes.speechStatus(error.code),
        error.code,
        error.message,
        requestId: requestId,
      );
    } on FormatException catch (error) {
      errorCode = 'bad_json';
      kernel.kError(
        response,
        HttpStatus.badRequest,
        'bad_json',
        error.message,
        requestId: requestId,
      );
    } on Object catch (error, stack) {
      errorCode = 'internal_error';
      AppLog.root.warning('API request failed: $error', error, stack);
      kernel.kError(
        response,
        HttpStatus.internalServerError,
        'internal_error',
        'internal server error',
        requestId: requestId,
      );
    } finally {
      try {
        await response.close();
      } on Object {
        // Соединение уже закрыто клиентом (например, SSE).
      }
      if (audit) {
        _writeAccess(
          request,
          requestId: requestId,
          event: sse ? 'api.sse.close' : 'api.request',
          auth: auth,
          token: token,
          clientSession: clientSession,
          error: errorCode,
          status: response.statusCode,
          durationMs: stopwatch.elapsedMilliseconds,
        );
      }
    }
  }

  /// Выполняет маршрут под общим таймаутом. SSE не ограничивается: поток
  /// живёт до отключения клиента.
  Future<void> _routeWithTimeout(
    HttpRequest request, {
    required bool sse,
  }) async {
    final route = router.route(request);
    if (sse) return route;
    try {
      await route.timeout(_routeTimeoutFor(request));
    } on TimeoutException {
      // Маршрут не отменяется силой: после ответа 504 его late-ошибка должна
      // попасть в лог, а не стать необработанным исключением.
      unawaited(
        route.catchError((Object error, StackTrace stack) {
          AppLog.root.warning('API route failed after timeout', error, stack);
        }),
      );
      rethrow;
    }
  }

  /// Таймаут одного маршрута.
  ///
  /// Перенос между хостами копирует рабочую папку целиком и может идти
  /// дольше обычного запроса. Общий лимит здесь сдвинулся бы ради одного
  /// маршрута, поэтому исключение точечное: только `POST .../host-handoff`.
  Duration _routeTimeoutFor(HttpRequest request) {
    if (request.method == 'POST' &&
        request.uri.path.endsWith('/host-handoff')) {
      const copyBudget = Duration(minutes: 20);
      return kernel.requestTimeout > copyBudget
          ? kernel.requestTimeout
          : copyBudget;
    }
    return kernel.requestTimeout;
  }

  /// Ставит CORS-заголовки только для разрешённых origin. Preflight
  /// завершается здесь и не требует токена: браузер ещё не отправил его.
  bool _applyCors(HttpRequest request, HttpResponse response) {
    final origin = request.headers.value('origin');
    if (origin == null || !kernel.allowedOrigins.contains(origin)) return false;
    response.headers
      ..set('Access-Control-Allow-Origin', origin)
      ..set('Vary', 'Origin')
      ..set(
        'Access-Control-Allow-Methods',
        'GET, POST, PUT, PATCH, DELETE, OPTIONS',
      )
      ..set(
        'Access-Control-Allow-Headers',
        'Authorization, Content-Type, x-request-id, Last-Event-ID, '
            'x-client-id, x-client-app, x-client-package, x-client-version, '
            'x-client-build, x-client-platform, x-client-name, '
            'x-client-session, x-handoff-grant',
      )
      ..set('Access-Control-Expose-Headers', 'x-request-id, x-sse-replay')
      ..set('Access-Control-Max-Age', '600');
    if (request.method != 'OPTIONS') return false;
    response.statusCode = HttpStatus.noContent;
    return true;
  }

  String _requestId(HttpRequest request) {
    final supplied = request.headers.value('x-request-id');
    if (supplied != null && ApiKernel.kRequestIdPattern.hasMatch(supplied)) {
      return supplied;
    }
    return _newRequestId();
  }

  /// Пути API никогда не отдаются статикой, даже если файл с таким именем
  /// случайно оказался в kernel.web-каталоге.
  static bool _isApiPath(String path) =>
      path == '/api' || path.startsWith('/api/');

  /// Поток PTY живёт, пока команда выполняется, и не должен упираться в
  /// общий таймаут HTTP-запроса.
  static bool _isRunTerminalStreamPath(String path) {
    final segments = path.split('/');
    return segments.length == 8 &&
        segments[1] == 'api' &&
        segments[2] == 'v1' &&
        segments[3] == 'chats' &&
        segments[5] == 'runs' &&
        segments[7] == 'terminal';
  }

  /// Лёгкая страница «Добавить с телефона».
  static bool _isCompanionPagePath(String path) =>
      path == '/companion' || path == '/companion/';

  /// Публичные маршруты страницы компаньона.
  ///
  /// Только они обходятся без Bearer-токена. Неизвестный путь под тем же
  /// префиксом остаётся обычным API-маршрутом и требует токен.
  static bool _isCompanionApiPath(String path) =>
      path == '/api/v1/companion/claim' ||
      path == '/api/v1/companion/upload' ||
      path == '/api/v1/companion/text' ||
      path == '/api/v1/companion/deposit' ||
      path == '/api/v1/companion/complete';

  /// Лёгкая страница гостевого экрана.
  static bool _isGuestPagePath(String path) =>
      path == '/handoff' || path == '/handoff/';

  /// Публичные маршруты гостевого экрана.
  ///
  /// Только они обходятся без Bearer-токена и клиентской сессии. Всё остальное
  /// под тем же префиксом остаётся API и требует обычной авторизации.
  static bool _isGuestApiPath(String path) =>
      path == '/api/v1/handoff/claim' ||
      path == '/api/v1/handoff/status' ||
      path == '/api/v1/handoff/chat' ||
      path.startsWith('/api/v1/handoff/approvals/');

  /// Отдаёт страницу компаньона без кеширования.
  void _serveCompanionPage(HttpRequest request, HttpResponse response) {
    final language = request.headers.value(HttpHeaders.acceptLanguageHeader);
    final russian = language != null && language.toLowerCase().startsWith('ru');
    response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('referrer-policy', 'no-referrer')
      ..headers.set('x-content-type-options', 'nosniff')
      ..headers.set('x-frame-options', 'DENY')
      ..write(CompanionPage.render(russian: russian));
  }

  /// Отдаёт страницу гостевого экрана без кеширования.
  ///
  /// Страница не должна попадать в кеш и в историю: по ссылке можно открыть
  /// один чат, а после истечения доступа она уже бесполезна.
  void _serveGuestHandoffPage(HttpRequest request, HttpResponse response) {
    final language = request.headers.value(HttpHeaders.acceptLanguageHeader);
    final russian = language != null && language.toLowerCase().startsWith('ru');
    response
      ..statusCode = HttpStatus.ok
      ..headers.contentType = ContentType.html
      ..headers.set(HttpHeaders.cacheControlHeader, 'no-store')
      ..headers.set('referrer-policy', 'no-referrer')
      ..headers.set('x-content-type-options', 'nosniff')
      ..headers.set('x-frame-options', 'DENY')
      ..write(GuestHandoffPage.render(russian: russian));
  }

  String? _clientHeader(HttpRequest request, String name) =>
      kernel.kClientHeader(request, name);

  String _newRequestId() => kernel.kNewRequestId();

  void _writeAccess(
    HttpRequest request, {
    required String requestId,
    required String event,
    required String auth,
    required int status,
    required int durationMs,
    String? token,
    String? clientSession,
    String? error,
  }) {
    final log = kernel.accessLog;
    if (log == null) return;
    final clientId = _clientId(request);
    log.write({
      'ts': DateTime.now().toUtc().toIso8601String(),
      'event': event,
      'requestId': requestId,
      'method': request.method,
      'path': request.uri.path,
      'status': status,
      'durationMs': durationMs,
      'remote': request.connectionInfo?.remoteAddress.address ?? '',
      'clientApp': _clientHeader(request, 'x-client-app'),
      'clientPackage': _clientHeader(request, 'x-client-package'),
      'clientVersion': _clientHeader(request, 'x-client-version'),
      'clientBuild': _clientHeader(request, 'x-client-build'),
      'clientPlatform': _clientHeader(request, 'x-client-platform'),
      'instanceId': instanceId,
      'deviceId': _deviceId(request),
      'clientId': clientId.isEmpty ? null : ApiAccessLog.fingerprint(clientId),
      'clientSession': clientSession == null
          ? null
          : ApiAccessLog.fingerprint(clientSession),
      'auth': auth,
      'token': token,
      'error': error,
    });
  }

  /// Health, проверка демона и рукопожатие не могут требовать сессию:
  /// health открыт, probe и handshake работают по Bearer-токену.
  bool _sessionExempt(HttpRequest request) =>
      (request.method == 'GET' && request.uri.path == '/api/v1/health') ||
      (request.method == 'GET' && request.uri.path == '/api/v1/client/probe') ||
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/handshake') ||
      // Погашение кода сопряжения не может требовать сессию: устройство
      // приходит без неё именно потому, что ещё не допущено. Запрос всё равно
      // требует Bearer-токен, как и рукопожатие.
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/pairing/claim') ||
      // Снятие требования одноразовым ключом работает без сессии: именно
      // когда все ключи устройств потеряны, сессию создать нечем.
      (request.method == 'POST' &&
          request.uri.path == '/api/v1/client/trust/recover') ||
      // WebSocket браузера не умеет присылать X-Client-Session. Поток
      // диктовки авторизуется Bearer-токеном через subprotocol, а сессию
      // проверяет прикладной hello-фрейм до открытия модели.
      (request.method == 'GET' && request.uri.path == '/api/v1/speech/stream');

  /// Разрешено ли монитору менять запрос.
  ///
  /// Чтение открыто всегда. Из записи остаются только продление присутствия,
  /// подписки на тяжёлые события, обновление собственного манифеста и закрытие
  /// сессии: без них монитор либо истечёт, либо начнёт получать лишний трафик.
  /// Всё остальное меняет общее состояние и отклоняется кодом
  /// `monitor_read_only`; манифест — описание интерфейса, а не данные агента.
  static bool _monitorMayMutate(HttpRequest request) {
    if (request.method == 'GET' || request.method == 'HEAD') return true;
    final path = request.uri.path;
    if (request.method == 'DELETE' && path == '/api/v1/client/session') {
      return true;
    }
    return request.method == 'PUT' &&
        (path == '/api/v1/client/session' ||
            path == '/api/v1/client/subscriptions' ||
            // Манифест — описание интерфейса, а не общее состояние: доска
            // тоже может потерять или получить поверхность без права записи.
            path == '/api/v1/client/capabilities');
  }

  /// Стабильный id установки из `X-Client-Id`.
  ///
  /// Заголовок необязателен: старый клиент присылает только отпечаток
  /// `X-Client-*`, и тогда группировка идёт по `deviceId`. Значение
  /// ограничиваем безопасным набором символов, чтобы оно не ломало JSON и
  /// подписи интерфейса.
  String _clientId(HttpRequest request) => kernel.kClientId(request);

  /// Короткий отпечаток `X-Client-*`.
  ///
  /// Это не стабильный идентификатор устройства: две вкладки одного браузера
  /// обычно дают один отпечаток, а обновление приложения его меняет. Нужен
  /// только для группировки сессий и журнала.
  String _deviceId(HttpRequest request) => kernel.kDeviceId(request);
}
