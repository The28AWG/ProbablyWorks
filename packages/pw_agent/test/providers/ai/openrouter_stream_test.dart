import 'dart:convert';

import 'package:openrouter/openrouter.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/openrouter/openrouter_llm_provider.dart';
import 'package:test/test.dart';

/// Транспорт, который отдаёт заранее заданный SSE-поток.
final class _StreamTransport implements OpenRouterTransport {
  _StreamTransport(this.body);

  /// Именно `List<int>`: SSE-парсер вызывает `transform` на фактическом типе
  /// потока, и `Stream<Uint8List>` здесь падает на проверке трансформера.
  final Stream<List<int>> body;

  final List<OpenRouterRequest> requests = [];

  @override
  Future<OpenRouterHttpResult> send(OpenRouterRequest request) async {
    requests.add(request);
    return OpenRouterHttpResult(
      statusCode: 200,
      headers: const {'content-type': 'text/event-stream'},
      body: body,
    );
  }

  @override
  void close() => requests.clear();
}

OpenRouterLlmProvider _provider(_StreamTransport transport) =>
    OpenRouterLlmProvider(
      readConfig: () async => const LlmProviderConfig(
        apiKey: 'test-key',
        baseUrl: 'https://openrouter.ai/api/v1',
      ),
      clientFactory: (config) => OpenRouter(
        apiKey: config.apiKey,
        baseUrl: config.baseUrl,
        transport: transport,
      ),
    );

Stream<List<int>> _sse(List<String> events) => Stream<List<int>>.value(
  utf8.encode(events.map((event) => 'data: $event\n\n').join()),
);

const _chunk =
    '{"id":"gen-1","object":"chat.completion.chunk","created":1,'
    '"model":"test/model","choices":[{"index":0,'
    '"delta":{"content":"cut"},"finish_reason":null}]}';

const _request = LlmRequest(
  model: 'test/model',
  messages: [LlmMessage.user('Привет')],
);

void main() {
  test('a stream without finish_reason is a retryable failure', () async {
    final provider = _provider(_StreamTransport(_sse([_chunk])));

    await expectLater(
      provider.stream(_request).toList(),
      throwsA(
        isA<LlmFailure>()
            .having((failure) => failure.retryable, 'retryable', isTrue)
            .having(
              (failure) => failure.message,
              'message',
              contains('before completion'),
            ),
      ),
    );
  });

  test('a programming error is not masked as a provider failure', () async {
    Stream<List<int>> body() async* {
      yield utf8.encode('data: $_chunk\n\n');
      throw StateError('broken parser');
    }

    final provider = _provider(_StreamTransport(body()));

    await expectLater(
      provider.stream(_request).toList(),
      throwsA(isA<StateError>()),
    );
  });
}
