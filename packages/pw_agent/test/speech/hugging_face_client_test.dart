import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/hugging_face_client.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:test/test.dart';

void main() {
  test('accepts owner/repo and full Hugging Face links', () async {
    final secrets = MemorySecretStore();
    await secrets.write(huggingFaceTokenKey, 'token');
    final client = HuggingFaceClient(
      secrets,
      clientFactory: () => MockClient((request) async {
        if (request.url.path.endsWith('/tree/abc')) {
          return http.Response('', 404);
        }
        expect(request.url.path, '/api/models/owner/repo');
        expect(request.headers['Authorization'], 'Bearer token');
        return http.Response(
          jsonEncode({
            'sha': 'abc',
            'siblings': [
              {'rfilename': 'model.onnx', 'size': 10},
            ],
          }),
          200,
        );
      }),
    );
    final repo = await client.inspect(
      'https://huggingface.co/owner/repo/tree/main',
    );
    expect(repo.repoId, 'owner/repo');
    expect(repo.revision, 'abc');
    expect(repo.files.single.path, 'model.onnx');
    expect(repo.files.single.sizeBytes, 10);
    client.close();
  });

  test('talks to the injected client and keeps LFS sha', () async {
    final client = HuggingFaceClient(
      MemorySecretStore(),
      clientFactory: () => MockClient((request) async {
        if (request.url.path.endsWith('/tree/abc')) {
          return http.Response('', 404);
        }
        return http.Response(
          jsonEncode({
            'sha': 'abc',
            'siblings': [
              {
                'rfilename': 'a.onnx',
                'lfs': {'sha256': 'sha-a', 'size': 7},
              },
              {'rfilename': 'tokens.txt', 'size': 3},
            ],
          }),
          200,
        );
      }),
    );
    final repo = await client.inspect('owner/repo');
    expect(repo.revision, 'abc');
    expect(repo.files.first.sha256, 'sha-a');
    expect(repo.files.first.sizeBytes, 7);
    expect(repo.files.last.sha256, isNull);
    client.close();
  });

  test('rejects a repository without a pinned revision', () async {
    final client = HuggingFaceClient(
      MemorySecretStore(),
      clientFactory: () =>
          MockClient((_) async => http.Response('{"siblings":[]}', 200)),
    );
    addTearDown(client.close);
    await expectLater(
      client.inspect('owner/repo'),
      throwsA(
        isA<SpeechException>().having(
          (error) => error.code,
          'code',
          'huggingface_bad_response',
        ),
      ),
    );
  });

  test('lists every tree page at the pinned revision', () async {
    final requests = <Uri>[];
    final secrets = MemorySecretStore();
    await secrets.write(huggingFaceTokenKey, 'private-repo-test');
    final client = HuggingFaceClient(
      secrets,
      clientFactory: () => MockClient((request) async {
        requests.add(request.url);
        expect(request.headers['Authorization'], 'Bearer private-repo-test');
        if (!request.url.path.endsWith('/tree/abc')) {
          return http.Response('{"sha":"abc"}', 200);
        }
        if (!request.url.queryParameters.containsKey('cursor')) {
          return http.Response(
            '[{"type":"file","path":"weights.onnx","lfs":{"oid":"hash","size":20}}]',
            200,
            headers: {
              'link':
                  '<${request.url}>; rel="first", '
                  '<?recursive=true&cursor=two>; rel="next"',
            },
          );
        }
        return http.Response(
          '[{"type":"file","path":"tokens.txt","size":3}]',
          200,
        );
      }),
    );
    addTearDown(client.close);
    final repo = await client.inspect('owner/repo');
    expect(requests, hasLength(3));
    expect(requests.last.queryParameters['cursor'], 'two');
    expect(repo.revision, 'abc');
    expect(repo.files.map((file) => file.path), ['tokens.txt', 'weights.onnx']);
    expect(repo.files.last.sha256, 'hash');
  });

  test(
    'rejects incomplete trees and does not forward credentials off-site',
    () async {
      for (final next in [
        '?recursive=true',
        'https://other.invalid/private',
        '?cursor=broken',
      ]) {
        final client = HuggingFaceClient(
          MemorySecretStore(),
          clientFactory: () => MockClient((request) async {
            expect(request.url.host, 'huggingface.co');
            if (!request.url.path.contains('/tree/')) {
              return http.Response('{"sha":"abc","siblings":[]}', 200);
            }
            if (request.url.queryParameters.containsKey('cursor')) {
              return http.Response('', 503);
            }
            return http.Response(
              '[]',
              200,
              headers: {'link': '<$next>; rel="next"'},
            );
          }),
        );
        addTearDown(client.close);
        await expectLater(
          client.inspect('owner/repo'),
          throwsA(
            isA<SpeechException>().having(
              (e) => e.code,
              'code',
              next == '?cursor=broken'
                  ? 'huggingface_failed'
                  : 'huggingface_bad_response',
            ),
          ),
        );
      }
    },
  );

  test('rejects a malformed repository id', () async {
    final client = HuggingFaceClient(MemorySecretStore());
    await expectLater(
      client.inspect('owner'),
      throwsA(
        isA<SpeechException>().having(
          (error) => error.code,
          'code',
          'huggingface_bad_repo',
        ),
      ),
    );
    client.close();
  });
}
