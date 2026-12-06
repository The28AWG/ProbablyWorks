import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/app/profiles/agent_profile.dart';
import 'package:probably_works/app/profiles/local_agent_apis.dart';
import 'package:probably_works/app/profiles/profile_service.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:probably_works/core/session/device_credential_store.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_settings_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/api/data_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/api/mcp_api.dart';
import 'package:pw_agent/agent/api/plugin_api.dart';
import 'package:pw_agent/agent/api/projects_api.dart';
import 'package:pw_agent/agent/api/push_api.dart';
import 'package:pw_agent/agent/api/security_audit_api.dart';
import 'package:pw_agent/agent/api/speech_api.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/domain/steps_display.dart';
import 'package:pw_agent/agent/policy/security_profile.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/notify/app_notifier.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/openrouter/openrouter_llm_provider.dart';

void main() {
  late AppDatabase db;
  late SettingsRepository settings;
  late MemoryClientSettings clientSettings;
  late MemorySecretStore secrets;

  setUp(() async {
    db = openInMemoryDatabase();
    settings = SettingsRepository(db);
    await settings.preload();
    clientSettings = MemoryClientSettings();
    secrets = MemorySecretStore();
  });

  tearDown(() => db.close());

  ProfileService service({
    PushApi? push,
    LocalRuntimeMode mode = LocalRuntimeMode.embedded,
  }) => ProfileService(
    clientSettings,
    secrets,
    (LocalAgentApisProvider()..set(
      LocalAgentApis(
        agent: _FakeAgentApi(),
        chat: _FakeChatApi(),
        data: _FakeDataApi(),
        hosts: _FakeHostsApi(),
        projects: _FakeProjectsApi(),
        settings: _FakeSettingsApi(),
        mcp: _FakeMcpApi(),
        plugins: _FakePluginApi(),
        audit: _FakeSecurityAuditApi(),
        push: push ?? _FakePushApi(),
        speech: _FakeSpeechApi(),
        mode: mode,
      ),
    )),
    const ClientInfo.fallback(),
    _FakeNotifier(),
  );

  test('loads local profile and persists remote profiles', () async {
    final first = service();
    await first.load();
    expect(first.profiles.single.isLocal, isTrue);

    final remote = await first.addRemote(
      name: 'Work',
      baseUri: Uri.parse('http://127.0.0.1:7787'),
      token: 'secret-token',
    );
    expect(first.byId(remote.id)?.name, 'Work');
    expect(secrets.values[agentProfileTokenKey(remote.id)], 'secret-token');

    final second = service();
    await second.load();
    expect(
      second.byId(remote.id)?.baseUri?.toString(),
      'http://127.0.0.1:7787',
    );

    await second.removeRemote(remote.id);
    expect(second.byId(remote.id), isNull);
    expect(secrets.values[agentProfileTokenKey(remote.id)], isNull);
  });

  test('local daemon profile exposes device trust actions', () async {
    final push = _FakeTrustPushApi();
    final local = service(push: push, mode: LocalRuntimeMode.localDaemon);
    await local.load();

    final profile = local.profiles.single;
    expect(local.trustApiFor(profile), same(push));
    expect(local.isDevicePaired(profile), isFalse);
  });

  test('migrates GUI secrets to local daemon once', () async {
    final host = Host(
      id: 'h1',
      name: 'server',
      kind: HostKind.ssh,
      authType: SshAuthType.password,
      createdAt: DateTime.utc(2026, 11, 12),
      updatedAt: DateTime.utc(2026, 11, 12),
    );
    final settingsApi = _MigrationSettingsApi();
    final hostsApi = _MigrationHostsApi(host);
    final provider = LocalAgentApisProvider()
      ..set(
        LocalAgentApis(
          agent: _FakeAgentApi(),
          chat: _FakeChatApi(),
          data: _FakeDataApi(),
          hosts: hostsApi,
          projects: _FakeProjectsApi(),
          settings: settingsApi,
          mcp: _FakeMcpApi(),
          plugins: _FakePluginApi(),
          audit: _FakeSecurityAuditApi(),
          push: _FakePushApi(),
          speech: _FakeSpeechApi(),
          mode: LocalRuntimeMode.localDaemon,
        ),
      );
    final service = ProfileService(
      clientSettings,
      secrets,
      provider,
      const ClientInfo.fallback(),
      _FakeNotifier(),
    );
    secrets.values[openRouterKeyName] = 'api-key';
    secrets.values[hostPasswordKey('h1')] = 'password';
    secrets.values[hostEnvironmentKey('h1')] = jsonEncode({'TOKEN': 'v'});

    await service.migrateSecretsToLocalDaemon();

    expect(settingsApi.savedKey, 'api-key');
    expect(hostsApi.savedSecret, 'password');
    expect(hostsApi.savedEnvironment, {'TOKEN': 'v'});
    expect(
      clientSettings.values[ClientSettingsKeys.daemonSecretsMigrated],
      '1',
    );

    await service.migrateSecretsToLocalDaemon();
    expect(settingsApi.saves, 1);
    expect(hostsApi.saves, 1);
  });

  test('monitor shares the device key and releases the workspace', () async {
    final handshakes = <Map<String, dynamic>>[];
    final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => httpServer.close(force: true));
    httpServer.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final response = request.response..headers.contentType = ContentType.json;
      final path = request.uri.path;
      if (path == '/api/v1/client/handshake') {
        final json = body.isEmpty
            ? const <String, dynamic>{}
            : jsonDecode(body) as Map<String, dynamic>;
        handshakes.add(json);
        response.write(
          jsonEncode({
            'sessionId': 'session-${handshakes.length}',
            'resumeSecret': 'resume',
            'instanceId': 'instance-1',
            'deviceId': 'tablet',
            'clientId': 'tablet',
            'protocol': 1,
            'mode': json['mode'] ?? 'interactive',
            'supportsMonitor': true,
            'expiresAt': DateTime.now()
                .add(const Duration(minutes: 5))
                .toUtc()
                .toIso8601String(),
            'heartbeatIntervalMs': 60000,
          }),
        );
      } else if (path == '/api/v1/client/sessions') {
        response.write(
          jsonEncode({'sessions': [], 'currentSessionId': 'session-1'}),
        );
      } else if (request.method == 'DELETE') {
        response.statusCode = HttpStatus.noContent;
      } else {
        response
          ..statusCode = HttpStatus.notFound
          ..write(
            jsonEncode({
              'error': {'code': 'not_found', 'message': 'unknown endpoint'},
            }),
          );
      }
      await response.close();
    });

    final profiles = service();
    await profiles.load();
    addTearDown(profiles.dispose);
    final remote = await profiles.addRemote(
      name: 'Tablet',
      baseUri: Uri.parse('http://127.0.0.1:${httpServer.port}'),
      token: 'token',
    );
    await SecretDeviceCredentialStore(secrets)
        .write('${remote.id}.deviceCredential', 'device-secret');

    final interactive = profiles.agentApiFor(remote);
    final monitor = profiles.createMonitorApi(remote);
    expect(monitor, isNotNull);
    addTearDown(monitor!.dispose);

    // Скрытая рабочая область больше не владеет клиентом профиля.
    expect(identical(profiles.agentApiFor(remote), interactive), isFalse);

    await monitor.refreshClientSessions();
    final monitorHandshake = handshakes.firstWhere(
      (json) => json['mode'] == 'monitor',
    );
    expect(monitorHandshake['deviceToken'], 'device-secret');
  });

  test('rejects non-http remote urls', () async {
    final api = service();
    await api.load();

    await expectLater(
      api.addRemote(
        name: 'Bad',
        baseUri: Uri.parse('ftp://example.com'),
        token: 'token',
      ),
      throwsArgumentError,
    );
  });
}

final class _FakeAgentApi implements AgentApi {
  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in profile tests');
}

final class _FakeChatApi implements ChatApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not used in profile tests');
}

final class _FakeDataApi implements DataApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in profile test');
}

final class _FakeHostsApi implements HostsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('HostsApi is not used in profile tests');
}

final class _FakeProjectsApi implements ProjectsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ProjectsApi is not used in profile tests');
}

final class _FakeSettingsApi implements AgentSettingsApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentSettingsApi is not used in profile tests');
}

final class _FakeNotifier implements AppNotifier {
  @override
  Future<void> notify({
    required AgentNoticeKind kind,
    required String chatTitle,
    String? detail,
    String? profileId,
    String? chatId,
    String? approvalId,
    String? questionId,
    String? noticeId,
  }) => Future<void>.value();

  @override
  Future<void> cancel(String noticeId) => Future<void>.value();

  @override
  Future<void> setUnreadCount(int count) => Future<void>.value();
}

final class _FakeMcpApi implements McpApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('McpApi is not used in profile tests');
}

final class _FakePluginApi implements PluginApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('PluginApi is not used in profile tests');
}

final class _FakeSecurityAuditApi implements SecurityAuditApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('SecurityAuditApi is not used in profile tests');
}

final class _FakePushApi implements PushApi {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('PushApi is not used in profile tests');
}

/// Push API, который одновременно умеет доверие устройств.
///
/// Нужен, чтобы проверить локальный daemon-профиль: он ходит в API демона и
/// должен показывать те же действия сопряжения, что и удалённый профиль.
final class _FakeTrustPushApi implements PushApi, DeviceTrustApi {
  @override
  bool get supportsDeviceTrust => true;

  @override
  DeviceTrustState get trustState => const DeviceTrustState();

  @override
  Stream<DeviceTrustState> get trustChanges => const Stream.empty();

  @override
  Stream<DevicePairingEvent> get pairingEvents => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('trust API is not used in this test');
}

final class _MigrationSettingsApi implements AgentSettingsApi {
  String? savedKey;
  var saves = 0;

  @override
  Future<AgentSettingsSnapshot> load() async => AgentSettingsSnapshot(
    defaultModel: 'm',
    titleModel: '',
    memoryModel: '',
    dictationModel: '',
    subagentModel: '',
    fallbackModel: '',
    defaultReasoning: ReasoningPreference.auto,
    memoryReasoning: ReasoningPreference.auto,
    dictationReasoning: ReasoningPreference.auto,
    subagentReasoning: ReasoningPreference.auto,
    fallbackReasoning: ReasoningPreference.auto,
    defaultPolicy: 'ask',
    denylist: const [],
    securityProfile: const SecurityProfile(),
    limits: const AppLimits(),
    pinnedModels: const [],
    stepsDisplay: const StepsDisplay(),
    catalog: ModelCatalogState(
      models: const [],
      providers: const [openRouterDescriptor],
      providerStatuses: {
        openRouterProviderId: LlmProviderStatus(
          id: openRouterProviderId,
          apiKeySet: savedKey != null,
        ),
      },
    ),
  );

  @override
  Future<LlmProviderStatus> saveProviderApiKey(
    String providerId,
    String key,
  ) async {
    saves++;
    savedKey = key;
    return LlmProviderStatus(
      id: providerId,
      apiKeySet: true,
      apiKeyTail: 'tail',
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in migration test');
}

final class _MigrationHostsApi implements HostsApi {
  _MigrationHostsApi(this.host);

  final Host host;
  String? savedSecret;
  Map<String, String>? savedEnvironment;
  var saves = 0;

  @override
  Future<List<Host>> hosts() async => [host];

  @override
  Future<void> saveHost(
    Host host, {
    String? secret,
    String? privateKeyPem,
    Map<String, String>? environment,
    int? expectedRevision,
  }) async {
    saves++;
    savedSecret = secret;
    savedEnvironment = environment;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('not used in migration test');
}

final class _FakeSpeechApi implements SpeechApi {
  @override
  Future<SpeechCatalog> speechCatalog() async =>
      const SpeechCatalog(models: [], selectedId: null);

  @override
  Future<SpeechRepository> inspectSpeechRepository(String repo) async =>
      SpeechRepository(repoId: repo, revision: 'main', files: const []);

  @override
  Future<void> saveSpeechModel(SpeechModelManifest manifest) =>
      Future<void>.value();

  @override
  Future<void> validateSpeechModel(String id) => Future<void>.value();

  @override
  Future<void> installSpeechModel(String id) => Future<void>.value();

  @override
  Future<void> cancelSpeechModelInstall(String id) => Future<void>.value();

  @override
  Future<void> removeSpeechModel(String id) => Future<void>.value();

  @override
  Future<void> selectSpeechModel(String id) => Future<void>.value();

  @override
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  }) async => '';

  @override
  Future<DictationEditResult> editDictation(
    DictationEditRequest request,
  ) async => DictationEditResult(
    text: request.text,
    changed: false,
    decision: DictationDecision(
      id: 'noop',
      rawText: request.transcript,
      kind: DictationEditKind.noop,
      status: DictationEditStatus.applied,
      createdAt: DateTime.utc(2026, 12, 6),
    ),
  );

  @override
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  }) => throw UnimplementedError();
}
