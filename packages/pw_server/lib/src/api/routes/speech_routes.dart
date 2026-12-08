import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/client_session.dart';

/// Маршруты диктовки: каталог моделей, правка текста и поток распознавания.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class SpeechRoutes {
  SpeechRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// HTTP-код для доменной ошибки распознавания.
  ///
  /// Клиент показывает код, поэтому `model_missing` и `unsupported` должны
  /// отличаться от общей ошибки транскрипции.
  static int speechStatus(String code) => switch (code) {
    'unknown_model' ||
    'model_missing' ||
    'huggingface_not_found' => HttpStatus.notFound,
    'model_not_ready' => HttpStatus.conflict,
    'incomplete_manifest' ||
    'invalid_model_id' ||
    'streaming_model_required' ||
    'huggingface_bad_repo' ||
    'huggingface_bad_response' => HttpStatus.badRequest,
    'validation_failed' ||
    'transcription_failed' => HttpStatus.unprocessableEntity,
    'edit_too_large' => HttpStatus.unprocessableEntity,
    'edit_failed' => HttpStatus.badGateway,
    'edit_unavailable' => HttpStatus.serviceUnavailable,
    'huggingface_auth' => HttpStatus.badGateway,
    'huggingface_unavailable' ||
    'huggingface_failed' => HttpStatus.serviceUnavailable,
    'unsupported' => HttpStatus.notImplemented,
    _ => HttpStatus.internalServerError,
  };

  Future<void> routeSpeech(HttpRequest request, List<String> rest) async {
    final api = kernel.speechApi;
    if (api == null) {
      throw const AgentApiException(
        HttpStatus.notImplemented,
        'speech_unsupported',
        'speech recognition is not available on this agent',
      );
    }
    if (rest.isEmpty && request.method == 'GET') {
      return _speechCatalog(request, api);
    }
    if (rest.length == 1 &&
        rest.first == 'hugging-face' &&
        request.method == 'POST') {
      final body = await kernel.kBody(request);
      final repo = kernel.kString(body, 'repo');
      final repository = await api.inspectSpeechRepository(repo);
      return kernel.kJson(request.response, HttpStatus.ok, repository.toJson());
    }
    if (rest.length == 1 &&
        rest.first == 'models' &&
        request.method == 'POST') {
      final body = await kernel.kBody(request);
      final raw = body['manifest'] is Map ? body['manifest'] : body;
      if (raw is! Map) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_manifest',
          'speech model manifest is required',
        );
      }
      final manifest = SpeechModelManifest.forInstallation(
        Map<String, dynamic>.from(raw),
      );
      if (manifest.id.isEmpty || !manifest.isComplete) {
        throw const AgentApiException(
          HttpStatus.badRequest,
          'bad_manifest',
          'model id and all required files are required',
        );
      }
      await api.saveSpeechModel(manifest);
      return kernel.kJson(request.response, HttpStatus.created, {
        'id': manifest.id,
      });
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'validate' &&
        request.method == 'POST') {
      await api.validateSpeechModel(rest[1]);
      return kernel.kJson(request.response, HttpStatus.accepted, {
        'started': true,
        'id': rest[1],
      });
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'install' &&
        request.method == 'POST') {
      await api.installSpeechModel(rest[1]);
      return kernel.kJson(request.response, HttpStatus.accepted, {
        'started': true,
        'id': rest[1],
      });
    }
    if (rest.length == 3 &&
        rest.first == 'models' &&
        rest[2] == 'cancel' &&
        request.method == 'POST') {
      await api.cancelSpeechModelInstall(rest[1]);
      return kernel.kJson(request.response, HttpStatus.ok, {'cancelled': true});
    }
    if (rest.length == 2 &&
        rest.first == 'models' &&
        request.method == 'DELETE') {
      await api.removeSpeechModel(rest[1]);
      return kernel.kJson(request.response, HttpStatus.ok, {'removed': true});
    }
    if (rest.length == 1 && rest.first == 'model' && request.method == 'PUT') {
      final body = await kernel.kBody(request);
      final id = kernel.kString(body, 'id');
      await api.selectSpeechModel(id);
      return kernel.kJson(request.response, HttpStatus.ok, {'selectedId': id});
    }
    if (rest.length == 1 &&
        rest.first == 'transcribe' &&
        request.method == 'POST') {
      return _speechTranscribe(request, api);
    }
    if (rest.length == 1 && rest.first == 'edit' && request.method == 'POST') {
      return _speechEdit(request, api);
    }
    if (rest.length == 1 && rest.first == 'stream' && request.method == 'GET') {
      return _speechStream(request, api);
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown speech endpoint',
    );
  }

  Future<void> _speechCatalog(HttpRequest request, SpeechApi api) async {
    final catalog = await api.speechCatalog();
    kernel.kJson(request.response, HttpStatus.ok, {
      'supported': catalog.supported,
      'supportsModelManifests': catalog.supportsModelManifests,
      'supportsDictationEditing': catalog.supportsDictationEditing,
      'selectedId': catalog.selectedId,
      'error': catalog.error,
      'models': [
        for (final model in catalog.models)
          {
            'id': model.id,
            'title': model.title,
            'kind': model.kind.name,
            'family': model.manifest.family.name,
            'modelType': model.manifest.modelType,
            'languages': model.languages,
            'sizeBytes': model.sizeBytes,
            'status': model.status.name,
            'installed': model.installed,
            'installing': model.installing,
            'validating': model.validating,
            'filesComplete': model.filesComplete,
            'receivedBytes': model.receivedBytes,
            'error': model.error,
            'validationError': model.validationError,
            'validationLog': model.validationLog,
            'manifest': model.manifest.toJson(),
          },
      ],
    });
  }

  Future<void> _speechTranscribe(HttpRequest request, SpeechApi api) async {
    final model = request.uri.queryParameters['model'];
    if (model == null || model.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_model',
        'query parameter "model" is required',
      );
    }
    final sampleRate = _speechSampleRate(request);
    final bytes = await kernel.kReadBytes(request);
    final text = await api.transcribeSpeech(
      modelId: model,
      pcm16: bytes,
      sampleRate: sampleRate,
    );
    kernel.kJson(request.response, HttpStatus.ok, {'text': text});
  }

  /// Применяет новую фразу к черновику поля ввода.
  ///
  /// Редактор живёт на агенте: модель и ключи провайдера не покидают хост.
  /// Клиент присылает текущий черновик и историю решений, потому что сессией
  /// владеет экран, а не сервер.
  Future<void> _speechEdit(HttpRequest request, SpeechApi api) async {
    final body = await kernel.kBody(request);
    final DictationEditRequest edit;
    try {
      edit = DictationEditRequest.fromJson(body);
    } on FormatException catch (error, stack) {
      Error.throwWithStackTrace(
        AgentApiException(
          HttpStatus.badRequest,
          'bad_dictation_edit',
          error.message,
        ),
        stack,
      );
    }
    if (edit.text.length > DictationEditLimits.maxTextChars) {
      throw const AgentApiException(
        HttpStatus.unprocessableEntity,
        'edit_too_large',
        'the draft is too large for a voice edit',
      );
    }
    if (edit.transcript.length > DictationEditLimits.maxTranscriptChars) {
      throw const AgentApiException(
        HttpStatus.unprocessableEntity,
        'edit_too_large',
        'the transcript is too large for a voice edit',
      );
    }
    final result = await api.editDictation(edit);
    kernel.kJson(request.response, HttpStatus.ok, result.toJson());
  }

  /// Частота записи из запроса.
  ///
  /// Значение уходит в нативный декодер и в размер буфера тишины при
  /// завершении потока, поэтому мусор и отрицательные числа отсекаются на
  /// входе, а не падают внутри worker-изолята.
  int _speechSampleRate(HttpRequest request) {
    final raw = request.uri.queryParameters['sampleRate'];
    if (raw == null || raw.isEmpty) return 16000;
    final sampleRate = int.tryParse(raw);
    if (sampleRate == null || sampleRate < 8000 || sampleRate > 48000) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_sample_rate',
        'sampleRate must be between 8000 and 48000',
      );
    }
    return sampleRate;
  }

  Future<void> _speechStream(HttpRequest request, SpeechApi api) async {
    final model = request.uri.queryParameters['model'];
    if (model == null || model.isEmpty) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'missing_model',
        'query parameter "model" is required',
      );
    }
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'websocket_required',
        'speech stream requires a WebSocket upgrade',
      );
    }
    final sampleRate = _speechSampleRate(request);
    final socket = await WebSocketTransformer.upgrade(
      request,
      protocolSelector: (protocols) =>
          protocols.contains('pw-speech-v1') ? 'pw-speech-v1' : null,
    );
    unawaited(_pumpSpeechSocket(socket, api, model, sampleRate));
  }

  /// Читает текстовый JSON-фрейм потока диктовки.
  Map<String, dynamic>? _decodeSpeechFrame(Object? message) {
    if (message is! String) return null;
    try {
      final decoded = jsonDecode(message);
      return decoded is Map ? Map<String, dynamic>.from(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  /// Ведёт прикладной протокол поверх WebSocket.
  ///
  /// Первый текстовый фрейм — `hello` с id клиентской сессии. Только после
  /// проверки сессии открывается модель и отправляется `ready`. Клиент может
  /// прислать `session` с новым id после повторного рукопожатия, не разрывая
  /// поток. Бинарные кадры — PCM16LE, `stop` завершает распознавание, а
  /// `cancel` закрывает без результата. Если после `ready` нет ни одного
  /// фрейма дольше [kernel.speechIdleTimeout], сокет закрывается с `idle_timeout`.
  Future<void> _pumpSpeechSocket(
    WebSocket socket,
    SpeechApi api,
    String model,
    int sampleRate,
  ) async {
    SpeechStreamHandle? handle;
    StreamSubscription<SpeechStreamEvent>? events;
    String? deviceKey;
    String? wsSessionId;
    Timer? hello;
    Timer? idle;

    void send(Map<String, Object?> message) {
      if (socket.readyState == WebSocket.open) socket.add(jsonEncode(message));
    }

    void sendError(String code, String message) {
      send({'type': 'error', 'code': code, 'message': message});
    }

    Future<void> closeWith(int code, String reason) async {
      if (socket.readyState == WebSocket.open) {
        await socket.close(code, reason);
      }
    }

    void resetIdle() {
      idle?.cancel();
      idle = Timer(kernel.speechIdleTimeout, () {
        sendError('idle_timeout', 'no frames received');
        unawaited(closeWith(ApiKernel.kSpeechCloseIdle, 'idle_timeout'));
      });
    }

    hello = Timer(kernel.speechHelloTimeout, () {
      sendError('hello_timeout', 'hello frame is required');
      unawaited(closeWith(ApiKernel.kSpeechCloseBadRequest, 'hello_timeout'));
    });

    try {
      await for (final message in socket) {
        if (handle == null) {
          hello?.cancel();
          hello = null;
          final decoded = _decodeSpeechFrame(message);
          final sessionId = decoded?['sessionId'];
          final protocol = decoded?['protocol'];
          if (decoded == null ||
              decoded['type'] != 'hello' ||
              (protocol != null &&
                  (protocol is! num ||
                      protocol.toInt() != ApiKernel.kSpeechProtocol)) ||
              sessionId is! String ||
              sessionId.isEmpty) {
            sendError('bad_hello', 'first frame must be hello');
            await closeWith(ApiKernel.kSpeechCloseBadRequest, 'bad_hello');
            return;
          }
          final lookup = kernel.kClientSessions.touch(sessionId);
          final session = lookup.session;
          if (session == null) {
            final code = lookup.problem == ClientSessionProblem.expired
                ? 'session_expired'
                : 'session_unknown';
            sendError(code, 'client session is not active');
            await closeWith(ApiKernel.kSpeechCloseSession, code);
            return;
          }
          deviceKey = ClientSessionRegistry.deviceKeyOf(session);
          try {
            handle = await api.openSpeechStream(model, sampleRate: sampleRate);
          } on SpeechException catch (error) {
            sendError(error.code, error.message);
            await closeWith(WebSocketStatus.internalServerError, error.code);
            return;
          } on Object catch (error, stack) {
            AppLog.root.warning('cannot open speech stream', error, stack);
            sendError('recognition_failed', '$error');
            await closeWith(
              WebSocketStatus.internalServerError,
              'recognition_failed',
            );
            return;
          }
          if (socket.readyState != WebSocket.open) return;
          final stream = handle;
          events = stream.events.listen(
            (event) {
              if (socket.readyState != WebSocket.open) return;
              socket.add(
                jsonEncode({
                  'type': switch (event.type) {
                    SpeechStreamEventType.partial => 'partial',
                    SpeechStreamEventType.segmentFinal => 'segment',
                    SpeechStreamEventType.finalText => 'final',
                    SpeechStreamEventType.error => 'error',
                  },
                  'text': event.text,
                  'message': event.error,
                }),
              );
            },
            onError: (Object error) {
              sendError('recognition_failed', '$error');
            },
          );
          wsSessionId = 'ws-${kernel.kNewRequestId()}';
          send({
            'type': 'ready',
            'protocol': ApiKernel.kSpeechProtocol,
            'wsSessionId': wsSessionId,
            'idleTimeoutMs': kernel.speechIdleTimeout.inMilliseconds,
          });
          resetIdle();
          continue;
        }

        resetIdle();
        if (message is List<int>) {
          handle.addPcm16(Uint8List.fromList(message));
          continue;
        }
        if (message is! String) continue;
        final decoded = _decodeSpeechFrame(message);
        if (decoded == null) continue;
        switch (decoded['type']) {
          case 'session':
            final nextSessionId = decoded['sessionId'];
            if (nextSessionId is! String || nextSessionId.isEmpty) {
              sendError('bad_session', 'sessionId is required');
              await closeWith(ApiKernel.kSpeechCloseBadRequest, 'bad_session');
              return;
            }
            final lookup = kernel.kClientSessions.touch(nextSessionId);
            final session = lookup.session;
            if (session == null) {
              final code = lookup.problem == ClientSessionProblem.expired
                  ? 'session_expired'
                  : 'session_unknown';
              sendError(code, 'client session is not active');
              await closeWith(ApiKernel.kSpeechCloseSession, code);
              return;
            }
            final nextDeviceKey = ClientSessionRegistry.deviceKeyOf(session);
            if (deviceKey != null && nextDeviceKey != deviceKey) {
              sendError(
                'session_mismatch',
                'session belongs to another device',
              );
              await closeWith(
                ApiKernel.kSpeechCloseSession,
                'session_mismatch',
              );
              return;
            }
            deviceKey = nextDeviceKey;
            send({
              'type': 'session-ok',
              'sessionId': session.id,
              'wsSessionId': wsSessionId,
            });
          case 'stop':
            idle?.cancel();
            final text = await handle.finish();
            if (socket.readyState == WebSocket.open) {
              socket.add(jsonEncode({'type': 'final', 'text': text}));
              await socket.close(WebSocketStatus.normalClosure);
            }
            return;
          case 'cancel':
            idle?.cancel();
            await handle.cancel();
            await closeWith(WebSocketStatus.normalClosure, 'cancelled');
            return;
        }
      }
    } on Object catch (error, stack) {
      AppLog.root.warning('speech websocket failed', error, stack);
    } finally {
      hello?.cancel();
      idle?.cancel();
      await events?.cancel();
      await handle?.cancel();
    }
  }
}
