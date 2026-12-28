import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/kernel/dsh/dsh_runtime_descriptor.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');

void _clearPreloadedStatics() {
  GrassBagController.preloadedInitialPrefs = null;
  GrassBagController.preloadedInitialHosts = null;
  GrassBagController.preloadedInitialHostContexts = null;
  GrassBagController.preloadedInitialStartupSnapshot = null;
}

class _FakeKernelStream implements AgentKernelStream {
  final _frames = StreamController<StreamFrame>.broadcast();
  final _phases = StreamController<ConnectionPhase>.broadcast();
  final _welcomes = StreamController<WelcomeInfo>.broadcast();
  final Set<String> subscribedChannels = <String>{};

  ConnectionPhase _phase = ConnectionPhase.disconnected;
  WelcomeInfo? _lastWelcome;
  bool disposed = false;

  @override
  Stream<StreamFrame> get frames => _frames.stream;

  @override
  Stream<ConnectionPhase> get phases => _phases.stream;

  @override
  Stream<WelcomeInfo> get welcomes => _welcomes.stream;

  @override
  ConnectionPhase get phase => _phase;

  @override
  WelcomeInfo? get lastWelcome => _lastWelcome;

  @override
  int get lastSeq => 1;

  @override
  int get reconnectAttempt => 0;

  @override
  Future<WelcomeInfo> connect() async {
    _phase = ConnectionPhase.connected;
    _phases.add(_phase);
    const info = WelcomeInfo(
      bootId: 'boot-fake-remote',
      currentSeq: 1,
      resumed: false,
      replayedCount: 0,
      heartbeatMs: 30000,
      pendingInteractions: <PendingInteraction>[],
    );
    _lastWelcome = info;
    _welcomes.add(info);
    return info;
  }

  @override
  void subscribe(String channel, {bool force = false}) {
    subscribedChannels.add(channel);
  }

  @override
  void unsubscribe(String channel) {
    subscribedChannels.remove(channel);
  }

  @override
  void sendTerminalInput(String terminalId, String data) {}

  @override
  void sendTerminalResize(String terminalId, int cols, int rows) {}

  @override
  void sendPing([String? id]) {}

  @override
  void pauseReconnect() {}

  @override
  void resumeReconnect() {}

  @override
  void reconnectNow() {}

  @override
  Future<bool> checkLiveness({
    Duration timeout = const Duration(seconds: 6),
    bool force = false,
  }) async =>
      _phase == ConnectionPhase.connected;

  @override
  Future<void> disconnect() async {
    _phase = ConnectionPhase.disconnected;
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    _phase = ConnectionPhase.disconnected;
    if (!_frames.isClosed) await _frames.close();
    if (!_phases.isClosed) await _phases.close();
    if (!_welcomes.isClosed) await _welcomes.close();
  }
}

class _FakeRemoteKernelClient implements AgentKernelClient {
  _FakeRemoteKernelClient(this.config) : endpoint = config.endpoint;

  final KernelClientConfig config;

  @override
  final HostEndpoint endpoint;

  final _FakeKernelStream _stream = _FakeKernelStream();

  @override
  AgentKernelStream get stream => _stream;

  @override
  bool get isVanillaDirect => false;

  String? _cookie;
  void Function(String cookieHeader)? _onCookieUpdated;
  bool disposed = false;
  int probeCount = 0;

  @override
  String? get cookieHeader => _cookie ?? endpoint.cookie;

  @override
  void setCookieHeader(String? cookie) {
    _cookie = cookie;
  }

  @override
  void setOnCookieUpdated(void Function(String cookieHeader)? callback) {
    _onCookieUpdated = callback;
  }

  void simulateCookieRotation(String cookie) {
    _cookie = cookie;
    _onCookieUpdated?.call(cookie);
  }

  @override
  void clearPairCode() {}

  @override
  void evictAuthCookies() {
    _cookie = null;
  }

  @override
  Map<String, String> buildAuthHeaders() => const <String, String>{};

  @override
  void resetConnectionPool() {}

  @override
  Future<bool> exchangeAuthToken([String? token]) async => true;

  @override
  Future<HostProbeResult> probeHost({bool includeBootstrap = false}) async {
    probeCount++;
    const capsJson = <String, dynamic>{
      'v': 1,
      'bridgeVersion': '1.0.0',
      'bridgeMode': 'remote-fake',
      'dshVersion': '2.4.0',
      'bootId': 'boot-fake-remote',
      'host': {
        'name': 'Fake Remote Box',
        'platform': 'linux',
        'arch': 'x64',
        'isLocalAndroid': false,
      },
      'domains': {
        'sessions': {'ok': true},
        'workspaces': {'ok': true},
        'models': {'ok': true},
        'account': {'ok': true},
      },
    };
    final caps = Capabilities.fromJson(capsJson);
    return HostProbeFull(
      caps,
      bootstrapPayload: includeBootstrap
          ? <String, dynamic>{
              'capabilities': capsJson,
              'sessionsOk': true,
              'sessions': const [
                {
                  'sessionId': 'fake-sess-1',
                  'title': 'Fake Kernel Session',
                  'updatedAt': 1735000000000,
                  'running': false,
                },
              ],
              'workspacesOk': true,
              'workspaces': const <Map<String, dynamic>>[],
              'modelsOk': true,
              'models': const <String, dynamic>{},
            }
          : null,
    );
  }

  @override
  Future<List<SessionSummary>> listSessions({
    String? workspaceId,
    bool includeArchived = false,
  }) async =>
      const <SessionSummary>[
        SessionSummary(id: 'fake-sess-1', title: 'Fake Kernel Session'),
      ];

  @override
  Future<Map<String, dynamic>> listWorkspaces() async =>
      const <String, dynamic>{'workspaces': <Object>[]};

  @override
  Future<Map<String, dynamic>> getModels({String? sessionId}) async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getAccount({bool fast = false}) async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> listPresets() async =>
      const <String, dynamic>{'presets': <Object>[]};

  @override
  Future<Map<String, dynamic>> getPermissionsCatalog() async =>
      const <String, dynamic>{'presets': <Object>[]};

  @override
  Future<Map<String, dynamic>> listCommands({String? sessionId}) async =>
      const <String, dynamic>{'commands': <Object>[]};

  @override
  Future<List<PendingInteraction>> listPendingInteractions() async =>
      const <PendingInteraction>[];

  @override
  Future<Map<String, dynamic>> getSettingsManifest() async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getSettingsSchema({bool forceFresh = false}) async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> listMcpServers() async =>
      const <String, dynamic>{'servers': <Object>[]};

  @override
  Future<Map<String, dynamic>> listSchedules() async =>
      const <String, dynamic>{'schedules': <Object>[]};

  @override
  Future<Map<String, dynamic>> listJobs({String? sessionId}) async =>
      const <String, dynamic>{'jobs': <Object>[]};

  @override
  Future<Map<String, dynamic>> listPluginBundles() async =>
      const <String, dynamic>{'bundles': <Object>[]};

  @override
  Future<Map<String, dynamic>> listPluginEntries() async =>
      const <String, dynamic>{'entries': <Object>[]};

  @override
  Future<Map<String, dynamic>> listPluginInventory() async =>
      const <String, dynamic>{'inventory': <Object>[]};

  @override
  Future<Map<String, dynamic>> listDynamicCordis() async =>
      const <String, dynamic>{'inventory': <Object>[]};

  @override
  Future<List<SduiSurfaceMeta>> listSduiSurfaces() async =>
      const <SduiSurfaceMeta>[];

  @override
  Future<Map<String, dynamic>> getSpeechConfig() async =>
      const <String, dynamic>{};

  @override
  Future<Map<String, dynamic>> getCredentials({List<String>? refs}) async =>
      const <String, dynamic>{'credentials': <String, dynamic>{}};

  @override
  Future<Map<String, dynamic>> listProviders() async =>
      const <String, dynamic>{'providers': <Object>[]};

  @override
  Future<Map<String, dynamic>> syncMiniAppCatalog(Map<String, dynamic> catalog) async =>
      const <String, dynamic>{'ok': false, 'unsupported': true};

  @override
  Future<void> dispose() async {
    disposed = true;
    await _stream.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<Map<String, dynamic>>.value(
        const <String, dynamic>{},
      );
}

class _FakeRemoteKernelAdapter extends DshKernelAdapter {
  _FakeRemoteKernelAdapter({
    String kernelId = 'fake-remote',
    bool supportsLocalContainer = false,
  }) : super(
          descriptor: KernelRuntimeDescriptor(
            kernelId: kernelId,
            displayName: 'Fake Remote Kernel',
            shortName: 'FakeRemote',
            configPathHint: '~/.fake-remote/config.yaml',
            installGuide: 'fake-remote serve',
            defaultPort: 8642,
            supportsLocalContainer: supportsLocalContainer,
          ),
          capabilities: const KernelCapabilities(
            streamingFollow: true,
            memoryManagement: true,
            skillsManagement: true,
            messagingGateway: true,
            runtimeProfiles: true,
            envSecretsManagement: true,
            passwordAuth: true,
            browserPkceAuth: true,
          ),
        );

  final List<KernelClientConfig> createdConfigs = <KernelClientConfig>[];
  final List<_FakeRemoteKernelClient> createdClients = <_FakeRemoteKernelClient>[];
  final List<KernelHostDiagnosisRequest> diagnosedRequests =
      <KernelHostDiagnosisRequest>[];

  @override
  AgentKernelClient createClient(KernelClientConfig config) {
    createdConfigs.add(config);
    final client = _FakeRemoteKernelClient(config);
    createdClients.add(client);
    return client;
  }

  @override
  Future<KernelHostDiagnosis> diagnoseHost(
    KernelHostDiagnosisRequest request,
  ) async {
    diagnosedRequests.add(request);
    final caps = Capabilities.fromJson(const <String, dynamic>{
      'v': 1,
      'bridgeVersion': '1.0.0',
      'dshVersion': '2.4.0',
      'host': {'name': 'Fake Remote Gateway', 'platform': 'linux', 'arch': 'x64'},
      'domains': {'sessions': {'ok': true}},
    });
    return KernelHostDiagnosis(
      probe: HostProbeFull(caps),
      latencyMs: 18,
      capturedCookie: 'fake_session=ok',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagController.allowLoopbackRemoteForTest = true;
    _clearPreloadedStatics();
    KernelRegistry.resetForTest();
    GrassBagNativeBridge.instance.resetForTest();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  tearDown(() {
    _clearPreloadedStatics();
    KernelRegistry.resetForTest();
    GrassBagNativeBridge.instance.resetForTest();
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.allowLoopbackRemoteForTest = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
  });

  group('KernelRegistry registration, resolution & local-container guard', () {
    test('resolves built-in dsh, registers custom kernels, and falls back gracefully on unknown IDs', () {
      expect(KernelRegistry.defaultKernel, same(DshKernelAdapter.instance));
      expect(KernelRegistry.isRegistered('dsh'), isTrue);
      expect(KernelRegistry.isRegistered('DSH'), isTrue);
      expect(KernelRegistry.resolve('dsh'), same(DshKernelAdapter.instance));
      expect(KernelRegistry.resolve(null), same(DshKernelAdapter.instance));
      expect(KernelRegistry.resolve('   '), same(DshKernelAdapter.instance));
      expect(KernelRegistry.resolve('unknown-future-kernel'), same(DshKernelAdapter.instance));
      expect(KernelRegistry.isRegistered('unknown-future-kernel'), isFalse);

      final fake = _FakeRemoteKernelAdapter(kernelId: 'fake-remote');
      KernelRegistry.register(fake);
      expect(KernelRegistry.isRegistered('fake-remote'), isTrue);
      expect(KernelRegistry.isRegistered('  FAKE-REMOTE '), isTrue);
      expect(KernelRegistry.resolve('fake-remote'), same(fake));
      expect(KernelRegistry.registeredKernelIds, containsAll(['dsh', 'fake-remote']));

      KernelRegistry.unregister('fake-remote');
      expect(KernelRegistry.isRegistered('fake-remote'), isFalse);
      expect(KernelRegistry.resolve('fake-remote'), same(DshKernelAdapter.instance));

      // Built-in dsh cannot be left missing after unregister
      KernelRegistry.unregister('dsh');
      expect(KernelRegistry.resolve('dsh'), same(DshKernelAdapter.instance));
    });

    test('isLocalKernelAllowed reads supportsLocalContainer and permanently forbids hermes local mode', () {
      expect(KernelRegistry.isLocalKernelAllowed('dsh'), isTrue);
      expect(KernelRegistry.isLocalKernelAllowed('hermes'), isFalse);
      expect(KernelRegistry.isLocalKernelAllowed('HERMES'), isFalse);
      expect(KernelRegistry.isLocalKernelAllowed('  Hermes  '), isFalse);

      final remoteOnly = _FakeRemoteKernelAdapter(
        kernelId: 'remote-only',
        supportsLocalContainer: false,
      );
      KernelRegistry.register(remoteOnly);
      expect(KernelRegistry.isLocalKernelAllowed('remote-only'), isFalse);

      // Even if a misconfigured adapter tried to claim supportsLocalContainer=true under 'hermes',
      // the hard invariant MUST still return false.
      final rogueHermes = _FakeRemoteKernelAdapter(
        kernelId: 'hermes',
        supportsLocalContainer: true,
      );
      KernelRegistry.register(rogueHermes, kernelId: 'hermes');
      expect(KernelRegistry.isLocalKernelAllowed('hermes'), isFalse);
    });
  });

  group('ManagedHost multi-kernel schema, backward compatibility & local-hermes invariant', () {
    test('legacy JSON without kernelId/authMode deserializes cleanly with defaults', () {
      final host = ManagedHost.fromJson(const <String, dynamic>{
        'id': 'rem-legacy-1',
        'isLocal': false,
        'name': 'Legacy PC',
        'address': 'https://legacy.example.com',
        'dshVersion': '0.3.0',
      });
      expect(host.kernelId, 'dsh');
      expect(host.authMode, 'auto');
      expect(host.authUsername, isNull);
      expect(host.activeProfile, isNull);
      expect(host.coreVersion, '0.3.0');
      expect(host.coreLatestVersion, '0.3.0');
    });

    test('round-trips non-sensitive fields in JSON and never serializes vaulted secrets', () {
      const host = ManagedHost(
        id: 'rem-multi-1',
        isLocal: false,
        kernelId: 'hermes',
        authMode: 'password',
        authUsername: 'alice',
        activeProfile: 'work',
        name: 'Remote Hermes',
        address: 'https://gw.example.com',
        latency: '12ms',
        online: false,
        bridged: false,
        dshVersion: '1.2.3',
        token: 'secret-token',
        sessionCookie: 'secret-cookie',
        refreshToken: 'secret-refresh',
        loginId: 'secret-login-id',
        authMeta: '{"exp":999999}',
      );

      final json = host.toJson();
      expect(json['kernelId'], 'hermes');
      expect(json['authMode'], 'password');
      expect(json['authUsername'], 'alice');
      expect(json['activeProfile'], 'work');
      expect(json.containsKey('token'), isFalse);
      expect(json.containsKey('sessionCookie'), isFalse);
      expect(json.containsKey('refreshToken'), isFalse);
      expect(json.containsKey('loginId'), isFalse);
      expect(json.containsKey('authMeta'), isFalse);
      expect(jsonEncode(json), isNot(contains('secret-')));

      final restored = ManagedHost.fromJson(json);
      expect(restored.kernelId, 'hermes');
      expect(restored.authMode, 'password');
      expect(restored.authUsername, 'alice');
      expect(restored.activeProfile, 'work');
      expect(restored.coreVersion, '1.2.3');
      expect(restored.token, isNull);
      expect(restored.refreshToken, isNull);
      expect(restored.loginId, isNull);
      expect(restored.authMeta, isNull);

      for (final mode in const ['auto', 'token', 'cookie', 'password', 'browser', 'portal', 'none']) {
        expect(ManagedHost.normalizeAuthMode(mode), mode);
      }
      expect(ManagedHost.normalizeAuthMode('bogus-mode'), 'auto');
    });

    test('strictly blocks isLocal == true && kernelId == hermes across constructor, fromJson, copyWith and controller guard', () {
      expect(
        () => ManagedHost(
          id: 'local',
          isLocal: true,
          kernelId: 'hermes',
          name: 'Invalid Local',
          address: '本机',
          latency: '本地',
          online: false,
          bridged: false,
        ),
        throwsAssertionError,
      );

      final sanitized = ManagedHost.fromJson(const <String, dynamic>{
        'id': 'local',
        'isLocal': true,
        'kernelId': 'hermes',
        'name': 'Corrupted Local',
        'address': '本机',
      });
      expect(sanitized.isLocal, isTrue);
      expect(sanitized.kernelId, 'dsh');

      const localHost = ManagedHost(
        id: 'local',
        isLocal: true,
        name: '本机',
        address: '本机',
        latency: '本地',
        online: false,
        bridged: false,
      );
      expect(
        () => localHost.copyWith(kernelId: 'hermes'),
        throwsArgumentError,
      );
      expect(
        GrassBagController.canUseKernelForHost(isLocal: true, kernelId: 'hermes'),
        isFalse,
      );
      expect(
        GrassBagController.canUseKernelForHost(isLocal: false, kernelId: 'hermes'),
        isTrue,
      );
      expect(
        GrassBagController.canUseKernelForHost(isLocal: true, kernelId: 'dsh'),
        isTrue,
      );
    });
  });

  group('Dynamic state.kernel switching & pluggable AgentKernelClient factory', () {
    test('initial state and switchHost bind state.kernel dynamically and instantiate client via target kernel factory without GbridgeClient', () async {
      final fakeAdapter = _FakeRemoteKernelAdapter(kernelId: 'fake-remote');
      KernelRegistry.register(fakeAdapter);

      // 1. Cold-start preloaded host with kernelId='fake-remote' binds state.kernel on Frame 0!
      GrassBagController.preloadedInitialPrefs = const <String, dynamic>{
        'activeHostId': 'rem-fake-1',
      };
      GrassBagController.preloadedInitialHosts = const <Map<String, dynamic>>[
        <String, dynamic>{
          'id': 'rem-fake-1',
          'isLocal': false,
          'kernelId': 'fake-remote',
          'authMode': 'password',
          'authUsername': 'tester',
          'activeProfile': 'staging',
          'name': 'Fake Remote Host',
          'address': 'https://fake-remote.example.com',
        },
      ];

      final bootController = GrassBagController();
      expect(bootController.state.activeHostId, 'rem-fake-1');
      expect(bootController.state.kernel, same(fakeAdapter));
      bootController.dispose();
      _clearPreloadedStatics();

      // 2. Runtime host switching: start on 'local' (dsh) -> switch to 'fake-remote' -> switch back to 'local'
      final controller = GrassBagController();
      addTearDown(controller.dispose);
      expect(controller.state.kernel, same(DshKernelAdapter.instance));

      final added = controller.addRemoteHost(
        'https://fake-remote.example.com',
        name: 'Fake Remote Host',
        kernelId: 'fake-remote',
        authMode: 'browser',
        authUsername: 'alice',
        activeProfile: 'prod',
        refreshToken: 'ref-tok-1',
        loginId: 'login-id-1',
        authMeta: '{"scope":"admin"}',
        autoProbe: false,
        silent: true,
      );
      expect(added, isNotNull);
      expect(added!.kernelId, 'fake-remote');

      await controller.switchHost(added.id, awaitConnect: true, announce: false);

      expect(controller.state.activeHostId, added.id);
      expect(controller.state.kernel, same(fakeAdapter));
      expect(fakeAdapter.createdClients, isNotEmpty);
      expect(controller.liveClient, isNotNull);
      expect(controller.liveClient, isA<_FakeRemoteKernelClient>());
      expect(controller.liveClient, isNot(isA<GbridgeClient>()));
      expect(controller.state.connectionPhase, ConnectionPhase.connected);

      final usedConfig = fakeAdapter.createdConfigs.last;
      expect(usedConfig.authMode, 'browser');
      expect(usedConfig.authUsername, 'alice');
      expect(usedConfig.activeProfile, 'prod');
      expect(usedConfig.refreshToken, 'ref-tok-1');
      expect(usedConfig.loginId, 'login-id-1');
      expect(usedConfig.authMeta, '{"scope":"admin"}');

      // Diagnose remote host with explicit kernelId routes through fakeAdapter.diagnoseHost
      final diag = await controller.diagnoseRemoteHost(
        'https://fake-remote.example.com',
        kernelId: 'fake-remote',
      );
      expect(fakeAdapter.diagnosedRequests, hasLength(1));
      expect(diag.kind, RemoteDiagnosisKind.readyGbridge);
      expect(diag.capturedCookie, 'fake_session=ok');

      // Switching back to local restores DSH kernel and disposes previous fake client
      final previousClient = fakeAdapter.createdClients.last;
      await controller.switchHost('local', announce: false);
      expect(controller.state.activeHostId, 'local');
      expect(controller.state.kernel, same(DshKernelAdapter.instance));
      expect(previousClient.disposed, isTrue);
    });
  });

  group('Native Vault extended credential keys & removeRemoteHost cleanup', () {
    test('hydrates Active-Host-First batch with 5 vault keys, persists via vault.put, and cleans all 5 keys on removeRemoteHost', () async {
      final vaultStore = <String, String>{
        'host_token_rem-vault-1': 'tok-123',
        'host_cookie_rem-vault-1': 'sid=abc',
        'host_refresh_rem-vault-1': 'ref-456',
        'host_login_id_rem-vault-1': 'login-789',
        'host_auth_meta_rem-vault-1': '{"issuer":"remote"}',
      };
      final batchCalls = <List<String>>[];
      final putCalls = <String, String>{};
      final deletedKeys = <String>[];

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (MethodCall call) async {
        switch (call.method) {
          case 'vault.getBatch':
            final rawKeys = (call.arguments as Map)['keys'] as List<dynamic>;
            final keys = rawKeys.map((e) => e.toString()).toList(growable: false);
            batchCalls.add(keys);
            return <String, String>{
              for (final k in keys)
                if (vaultStore.containsKey(k)) k: vaultStore[k]!,
            };
          case 'vault.put':
            final args = call.arguments as Map;
            final k = args['key'].toString();
            final v = args['value'].toString();
            vaultStore[k] = v;
            putCalls[k] = v;
            return true;
          case 'vault.delete':
            final k = (call.arguments as Map)['key'].toString();
            vaultStore.remove(k);
            deletedKeys.add(k);
            return true;
          case 'vault.get':
            final k = (call.arguments as Map)['key'].toString();
            return vaultStore[k];
          default:
            return null;
        }
      });

      final fakeAdapter = _FakeRemoteKernelAdapter(kernelId: 'fake-remote');
      KernelRegistry.register(fakeAdapter);

      SharedPreferences.setMockInitialValues(<String, Object>{
        'grassbag_app_prefs_v2': jsonEncode(const <String, dynamic>{
          'activeHostId': 'rem-vault-1',
        }),
        'grassbag_saved_hosts_v2': jsonEncode(const <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'rem-vault-1',
            'isLocal': false,
            'kernelId': 'fake-remote',
            'authMode': 'browser',
            'authUsername': 'vault-user',
            'name': 'Vault Host',
            'address': 'https://vault.example.com',
          },
        ]),
      });
      GrassBagStorage.instance.resetCacheForTest();

      final controller = GrassBagController();
      addTearDown(controller.dispose);
      for (var i = 0; i < 40 && !controller.state.startupStorageHydrated; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      expect(
        batchCalls.any(
          (keys) =>
              keys.contains('host_token_rem-vault-1') &&
              keys.contains('host_cookie_rem-vault-1') &&
              keys.contains('host_refresh_rem-vault-1') &&
              keys.contains('host_login_id_rem-vault-1') &&
              keys.contains('host_auth_meta_rem-vault-1'),
        ),
        isTrue,
      );
      final hydratedHost =
          controller.state.hosts.firstWhere((h) => h.id == 'rem-vault-1');
      expect(hydratedHost.token, 'tok-123');
      expect(hydratedHost.sessionCookie, 'sid=abc');
      expect(hydratedHost.refreshToken, 'ref-456');
      expect(hydratedHost.loginId, 'login-789');
      expect(hydratedHost.authMeta, '{"issuer":"remote"}');
      expect(controller.state.kernel, same(fakeAdapter));

      // Verify persistHostAuthSecrets updates vault (never SharedPreferences)
      await controller.persistHostAuthSecrets(
        'rem-vault-1',
        refreshToken: 'ref-rotated',
        loginId: 'login-rotated',
        authMeta: '{"rot":2}',
      );
      expect(putCalls['host_refresh_rem-vault-1'], 'ref-rotated');
      expect(putCalls['host_login_id_rem-vault-1'], 'login-rotated');
      expect(putCalls['host_auth_meta_rem-vault-1'], '{"rot":2}');

      final prefs = await SharedPreferences.getInstance();
      final savedHostsRaw = prefs.getString('grassbag_saved_hosts_v2') ?? '';
      expect(savedHostsRaw, isNot(contains('ref-rotated')));
      expect(savedHostsRaw, isNot(contains('login-rotated')));
      expect(savedHostsRaw, isNot(contains('tok-123')));

      // Verify removeRemoteHost deletes all 5 vault keys
      controller.removeRemoteHost('rem-vault-1');
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(
        deletedKeys,
        containsAll(<String>[
          'host_token_rem-vault-1',
          'host_cookie_rem-vault-1',
          'host_refresh_rem-vault-1',
          'host_login_id_rem-vault-1',
          'host_auth_meta_rem-vault-1',
        ]),
      );
      expect(vaultStore, isEmpty);
    });
  });

  group('KernelCapabilities extended neutral capability flags', () {
    const newFlagKeys = <String>[
      'memoryManagement',
      'skillsManagement',
      'messagingGateway',
      'runtimeProfiles',
      'envSecretsManagement',
      'gitReviewWorkbench',
      'hostTerminal',
      'voiceRealtime',
      'botScreen',
      'globalUsageInsights',
      'passwordAuth',
      'browserPkceAuth',
      'portalCloudAuth',
      'groupChats',
    ];

    test('all 14 future capability flags default to false in DSH/minimal/default and true in full()', () {
      const defaults = KernelCapabilities();
      const minimal = KernelCapabilities.minimal();
      const full = KernelCapabilities.full();
      const dsh = kDshRuntimeCapabilities;

      for (final key in newFlagKeys) {
        expect(defaults.toMap()[key], isFalse, reason: 'default.$key must be false');
        expect(minimal.toMap()[key], isFalse, reason: 'minimal.$key must be false');
        expect(dsh.toMap()[key], isFalse, reason: 'DSH.$key must stay false for zero regression');
        expect(
          DshKernelAdapter.instance.capabilities.toMap()[key],
          isFalse,
          reason: 'DshKernelAdapter.$key must stay false',
        );
        expect(full.toMap()[key], isTrue, reason: 'full.$key must be true');
      }

      final toggled = dsh.copyWith(
        memoryManagement: true,
        skillsManagement: true,
        messagingGateway: true,
        runtimeProfiles: true,
        envSecretsManagement: true,
        gitReviewWorkbench: true,
        hostTerminal: true,
        voiceRealtime: true,
        botScreen: true,
        globalUsageInsights: true,
        passwordAuth: true,
        browserPkceAuth: true,
        portalCloudAuth: true,
        groupChats: true,
      );
      expect(toggled, equals(full));
      expect(toggled.hashCode, equals(full.hashCode));
      expect(toggled, isNot(equals(dsh)));
    });
  });

  group('Static decoupling guard: zero concrete GbridgeClient coupling in decoupled app/lib files', () {
    String readAppFile(String relPath) {
      final direct = File(relPath);
      if (direct.existsSync()) return direct.readAsStringSync();
      final fromRoot = File('app/$relPath');
      if (fromRoot.existsSync()) return fromRoot.readAsStringSync();
      fail('File not found: $relPath');
    }

    test('app_state, terminal_page, and live_port_proxy_* program strictly against AgentKernelClient', () {
      for (final relPath in const <String>[
        'lib/state/app_state.dart',
        'lib/ui/terminal/terminal_page.dart',
        'lib/ui/common/live_port_proxy_io.dart',
        'lib/ui/common/live_port_proxy_stub.dart',
      ]) {
        final src = readAppFile(relPath);
        expect(
          src.contains('GbridgeClient'),
          isFalse,
          reason: '$relPath must program against AgentKernelClient, not GbridgeClient',
        );
        expect(
          src.contains('GbridgeHttpTransport'),
          isFalse,
          reason: '$relPath must not directly reference GbridgeHttpTransport',
        );
      }
      final appStateSrc = readAppFile('lib/state/app_state.dart');
      expect(appStateSrc.contains('kernel/dsh/'), isFalse);
      expect(appStateSrc.contains('kernel/kernel_registry.dart'), isTrue);
    });
  });
}
