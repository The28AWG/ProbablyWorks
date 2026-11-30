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

  test('updates the manifest with the server capability revision', () async {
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

    // Рукопожатие отвечает ревизией 3; следующее изменение должно быть 4,
    // иначе сервер счёл бы его устаревшим.
    await api.refreshClientSessions();
    await api.updateCapabilities(
      const DeviceCapabilities(diffView: true, maxPayload: 8192),
    );

    final update = client.requests
        .where((request) => request.url.path == '/api/v1/client/capabilities')
        .single;
    final body = jsonDecode((update as http.Request).body) as Map;
    expect(body['capabilitiesRevision'], 4);
    expect((body['capabilities'] as Map)['diffView'], isTrue);
    expect((body['capabilities'] as Map)['maxPayload'], 8192);
    expect(api.capabilities?.diffView, isTrue);
    expect(api.supportsCapabilitiesUpdate, isTrue);
  });
  test('keeps the capabilities revision across a client restart', () async {
    final store = MemoryClientSessionStore();
    final firstClient = _HandshakeClient();
    final first = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:1'),
      token: 'token',
      client: firstClient,
      sessionStore: store,
      capabilities: const DeviceCapabilities(diffView: true),
    );
    addTearDown(first.dispose);

    await first.refreshClientSessions();
    await first.updateCapabilities(
      const DeviceCapabilities(terminal: true, maxPayload: 4096),
    );
    expect(store.read('default.capabilitiesRevision'), '4');

    // Новый экземпляр после перезагрузки начинает с сохранённого номера, а не
    // с нуля: иначе сервер счёл бы его текущий манифест запоздавшим.
    final secondClient = _HandshakeClient();
    final second = RemoteAgentApi(
      baseUri: Uri.parse('http://127.0.0.1:1'),
      token: 'token',
      client: secondClient,
      sessionStore: store,
      capabilities: first.capabilities,
    );
    addTearDown(second.dispose);

    await second.refreshClientSessions();
    final handshake = secondClient.requests
        .where((request) => request.url.path == '/api/v1/client/handshake')
        .single;
    final body = jsonDecode((handshake as http.Request).body) as Map;
    expect(body['capabilitiesRevision'], 4);
  });

  test(
    'does not replace the window manifest with the handshake echo',
    () async {
      final client = _HandshakeClient(
        handshakeCapabilities: const DeviceCapabilities(
          diffView: true,
          maxPayload: 8192,
        ).toJson(),
      );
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

      expect(api.capabilities?.approvalActions, isTrue);
      expect(api.capabilities?.diffView, isFalse);
      expect(api.capabilities?.maxPayload, 4096);
    },
  );
}

/// Клиент, который отвечает на рукопожатие и пустой снимок сессий.
final class _HandshakeClient extends http.BaseClient {
  _HandshakeClient({this.handshakeCapabilities});

  final requests = <http.BaseRequest>[];

  /// Манифест, который сервер вернёт в рукопожатии. Null — без эха.
  final Map<String, Object?>? handshakeCapabilities;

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
        'capabilitiesRevision': 3,
        if (handshakeCapabilities != null)
          'capabilities': handshakeCapabilities,
        'supportsCapabilitiesUpdate': true,
      }),
      '/api/v1/client/sessions' => jsonEncode({
        'sessions': <Object>[],
        'presenceRevision': 0,
      }),
      '/api/v1/client/capabilities' => () {
        final sent = jsonDecode((request as http.Request).body) as Map;
        return jsonEncode({
          'accepted': true,
          'capabilitiesRevision': sent['capabilitiesRevision'],
          'capabilities': sent['capabilities'],
        });
      }(),
      _ => '{}',
    };
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
}
