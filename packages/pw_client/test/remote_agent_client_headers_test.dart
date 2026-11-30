import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_client/pw_client.dart';
import 'package:test/test.dart';

final class _CapturingClient extends http.BaseClient {
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    return http.StreamedResponse(Stream.value(const <int>[]), 200);
  }
}

void main() {
  test('sends client metadata and a request id with every request', () async {
    final client = _CapturingClient();
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:1'),
      token: 'token',
      client: client,
      clientHeaders: const {
        'x-client-app': 'ProbablyWorks',
        'x-client-version': '1.2.3',
        'x-client-build': '42',
      },
    );
    addTearDown(api.dispose);

    await api.checkConnection();

    final request = client.requests.single;
    expect(request.headers['x-client-app'], 'ProbablyWorks');
    expect(request.headers['x-client-version'], '1.2.3');
    expect(request.headers['x-client-build'], '42');
    expect(request.headers['x-request-id'], isNotEmpty);
  });

  test('sends the device capabilities manifest in the handshake', () async {
    final client = _HandshakeClient();
    final api = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:1'),
      token: 'token',
      client: client,
      capabilities: const DeviceCapabilities(
        approvalActions: true,
        maxPayload: 4096,
      ),
    );
    addTearDown(api.dispose);

    await api.refreshClientSessions();

    final handshake = client.requests
        .where((request) => request.url.path == '/api/v1/client/handshake')
        .single;
    final body = jsonDecode((handshake as http.Request).body) as Map;
    expect(body['capabilities'], {
      'diffView': false,
      'terminal': false,
      'camera': false,
      'voice': false,
      'approvalActions': true,
      'readState': false,
      'handoff': false,
      'workspace': false,
      'follow': false,
      'maxPayload': 4096,
    });
  });
}

/// Клиент, который отвечает на рукопожатие и пустой снимок сессий.
final class _HandshakeClient extends http.BaseClient {
  final requests = <http.BaseRequest>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request);
    final path = request.url.path;
    final body = switch (path) {
      '/api/v1/client/handshake' => jsonEncode({
        'sessionId': 'session-1',
        'resumeSecret': 'secret-1',
        'protocol': 1,
        'presenceRevision': 0,
      }),
      '/api/v1/client/sessions' => jsonEncode({
        'sessions': <Object>[],
        'presenceRevision': 0,
      }),
      _ => '{}',
    };
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
}
