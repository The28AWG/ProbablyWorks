import 'dart:convert';

import 'package:openrouter/openrouter.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/openrouter/openrouter_llm_provider.dart';
import 'package:test/test.dart';

/// Транспорт, который записывает запрос и отдаёт готовый ответ Decisions.
final class _FakeTransport implements OpenRouterTransport {
  final List<OpenRouterRequest> requests = [];

  @override
  Future<OpenRouterHttpResult> send(OpenRouterRequest request) async {
    requests.add(request);
    final body = jsonEncode({
      'answers': {
        'complex': {
          'type': 'choice',
          'choice': 'yes',
          'confidence': 0.9,
          'probabilities': {'yes': 0.9, 'no': 0.1},
        },
      },
      'id': 'decision-1',
      'model': 'typesafe/jev-1.13',
      'usage': {'input_tokens': 10, 'output_tokens': 2, 'cost': 0.001},
    });
    return OpenRouterHttpResult(
      statusCode: 200,
      headers: const {'content-type': 'application/json'},
      body: Stream.value(utf8.encode(body)),
    );
  }

  @override
  void close() => requests.clear();
}

void main() {
  test('sends Decisions to the alpha route on the host root', () async {
    final transport = _FakeTransport();
    final provider = OpenRouterLlmProvider(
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

    final decision = await provider.decide(
      const LlmDecisionRequest(
        model: 'typesafe/jev-1.13',
        state: 'rename this variable',
        question: 'Is this complex?',
        yesCriteria: 'Complex.',
        noCriteria: 'Routine.',
      ),
    );

    final request = transport.requests.single;
    expect(request.url.toString(), 'https://openrouter.ai/api/alpha/decisions');
    final payload = (request.payload! as OpenRouterJson).value as Map;
    expect(payload['model'], 'typesafe/jev-1.13');
    expect(payload['session_id'], isNull);
    expect(payload['questions'], contains('complex'));
    expect(decision.value, isTrue);
    expect(decision.confidence, 0.9);
    expect(decision.usage?.promptTokens, 10);
    expect(decision.usage?.completionTokens, 2);
    expect(decision.costUsd, 0.001);
  });
}
