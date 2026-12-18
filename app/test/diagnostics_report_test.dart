import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/diagnostics_report.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DiagnosticsRedactor', () {
    test('redacts Authorization headers, Bearer tokens, and custom auth headers', () {
      const raw = '''
Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.sig123456
authorization: basic dXNlcjpwYXNzMTIz
Standalone Bearer super_secret_token_987654321
X-Auth-Token: tok_internal_abcdef12345
X-API-Key: custom-key-9999999999
X-Bridge-Token: br_tok_0011223344
{"Authorization": "Bearer json_bearer_secret_xyz"}
''';
      final redacted = DiagnosticsRedactor.redactText(raw);

      expect(redacted, isNot(contains('eyJhbGciOiJIUzI1NiJ9')));
      expect(redacted, isNot(contains('dXNlcjpwYXNzMTIz')));
      expect(redacted, isNot(contains('super_secret_token_987654321')));
      expect(redacted, isNot(contains('tok_internal_abcdef12345')));
      expect(redacted, isNot(contains('custom-key-9999999999')));
      expect(redacted, isNot(contains('br_tok_0011223344')));
      expect(redacted, isNot(contains('json_bearer_secret_xyz')));
      expect(redacted, contains('Bearer [REDACTED_TOKEN]'));
    });

    test('redacts sensitive URL query parameters and embedded credentials', () {
      const raw = '''
GET https://alice:s3cr3t@example.com:8443/connect?token=abc123&p=pair999&key=myKeyVal&secret=topSecret&pairing=884422&view=ok
WS wss://host.local/ws?foo=1&token=wsTok789&p=shortPair&api_key=k999&lease=leaseVal123
(https://example.org/login?token=parenTok456)
''';
      final redacted = DiagnosticsRedactor.redactText(raw);

      expect(redacted, isNot(contains('alice:s3cr3t')));
      expect(redacted, isNot(contains('abc123')));
      expect(redacted, isNot(contains('pair999')));
      expect(redacted, isNot(contains('myKeyVal')));
      expect(redacted, isNot(contains('topSecret')));
      expect(redacted, isNot(contains('884422')));
      expect(redacted, isNot(contains('wsTok789')));
      expect(redacted, isNot(contains('shortPair')));
      expect(redacted, isNot(contains('k999')));
      expect(redacted, isNot(contains('leaseVal123')));
      expect(redacted, isNot(contains('parenTok456')));

      expect(redacted, contains('https://[REDACTED_CRED]@example.com:8443/connect'));
      expect(redacted, contains('?token=[REDACTED]'));
      expect(redacted, contains('&p=[REDACTED]'));
      expect(redacted, contains('&key=[REDACTED]'));
      expect(redacted, contains('&secret=[REDACTED]'));
      expect(redacted, contains('&pairing=[REDACTED]'));
      expect(redacted, contains('&view=ok'));
      expect(redacted, contains('(https://example.org/login?token=[REDACTED])'));
    });

    test('redacts Cookie / Set-Cookie values including dsh-auth*, gbridge-lan-auth*, session=, token=', () {
      const raw = '''
Set-Cookie: dsh-auth-local=ok-cookie-secret-1; Path=/; HttpOnly; SameSite=Lax
Cookie: gbridge-lan-auth-18765=lan-secret-999; session=sess_val_abc; token=tok_val_def; theme=dark
{"set-cookie": "dsh-auth=root-cookie-xyz; Path=/; Secure"}
inline dsh-auth-prod=inline_secret_1 and gbridge-lan-auth-9000=inline_secret_2
''';
      final redacted = DiagnosticsRedactor.redactText(raw);

      expect(redacted, isNot(contains('ok-cookie-secret-1')));
      expect(redacted, isNot(contains('lan-secret-999')));
      expect(redacted, isNot(contains('sess_val_abc')));
      expect(redacted, isNot(contains('tok_val_def')));
      expect(redacted, isNot(contains('root-cookie-xyz')));
      expect(redacted, isNot(contains('inline_secret_1')));
      expect(redacted, isNot(contains('inline_secret_2')));

      expect(redacted, contains('dsh-auth-local=[REDACTED_COOKIE]'));
      expect(redacted, contains('gbridge-lan-auth-18765=[REDACTED_COOKIE]'));
      expect(redacted, contains('session=[REDACTED_COOKIE]'));
      expect(redacted, contains('token=[REDACTED_COOKIE]'));
      expect(redacted, contains('Path=/; HttpOnly; SameSite=Lax'));
      expect(redacted, contains('theme=dark'));
    });

    test('redacts generic HTTP Cookie headers, client_secret, private_key, and x-csrf-token', () {
      const raw = '''
Cookie: cf_clearance=cf_secret_val_111; __Host-app=host_secret_222; remember_me="quoted_rem_333"; theme=dark
Cookie: opaque_raw_cookie_blob_444
{"Cookie": "custom_sid_555=json_cookie_secret_555; another_ck=json_cookie_secret_666"}
X-CSRF-Token: csrf_header_secret_777
x-csrf-token: csrf_lower_secret_888
{"x-csrf-token": "csrf_json_secret_999", "client_secret": "oauth_json_secret_111", "private_key": "raw_priv_json_222"}
client_secret=oauth_kv_secret_333
client_secret: oauth_colon_secret_444
clientSecret="oauth_camel_secret_555"
private_key=raw_priv_kv_666
private_key: raw_priv_colon_777
privateKey='raw_priv_camel_888'
x-csrf-token=csrf_kv_secret_999
x_csrf_token: csrf_under_secret_000
GET https://auth.example.com/token?client_secret=url_cs_123&private_key=url_pk_456&x-csrf-token=url_csrf_789&scope=read
''';
      final redacted = DiagnosticsRedactor.redactText(raw);

      for (final secret in const [
        'cf_secret_val_111',
        'host_secret_222',
        'quoted_rem_333',
        'opaque_raw_cookie_blob_444',
        'json_cookie_secret_555',
        'json_cookie_secret_666',
        'csrf_header_secret_777',
        'csrf_lower_secret_888',
        'csrf_json_secret_999',
        'oauth_json_secret_111',
        'raw_priv_json_222',
        'oauth_kv_secret_333',
        'oauth_colon_secret_444',
        'oauth_camel_secret_555',
        'raw_priv_kv_666',
        'raw_priv_colon_777',
        'raw_priv_camel_888',
        'csrf_kv_secret_999',
        'csrf_under_secret_000',
        'url_cs_123',
        'url_pk_456',
        'url_csrf_789',
      ]) {
        expect(redacted, isNot(contains(secret)), reason: 'Should redact $secret');
      }

      expect(redacted, contains('cf_clearance=[REDACTED_COOKIE]'));
      expect(redacted, contains('__Host-app=[REDACTED_COOKIE]'));
      expect(redacted, contains('remember_me=[REDACTED_COOKIE]'));
      expect(redacted, contains('theme=dark'));
      expect(redacted, contains('Cookie: [REDACTED_COOKIE]'));
      expect(redacted, contains('X-CSRF-Token: [REDACTED_TOKEN]'));
      expect(redacted, contains('x-csrf-token: [REDACTED_TOKEN]'));
      expect(redacted, contains('"client_secret": "[REDACTED]"'));
      expect(redacted, contains('"private_key": "[REDACTED]"'));
      expect(redacted, contains('&scope=read'));
      // Redaction must remain strictly idempotent on repeated passes.
      expect(DiagnosticsRedactor.redactText(redacted), redacted);
    });

    test('redacts common API keys, tokens, JWTs, and PEM private keys', () {
      // Build synthetic key fixtures via join() so static secret scanners do not
      // confuse redaction test vectors with real credentials.
      final openaiKey = ['sk', 'proj', '1234567890abcdefXYZ'].join('-');
      final anthropicKey = ['sk', 'ant', 'api03', 'abcdef1234567890'].join('-');
      final deepseekKey = ['sk', '0123456789abcdef0123'].join('-');
      final githubClassic = ['ghp', '1234567890abcdef1234567890'].join('_');
      final githubPat = ['github', 'pat', '11ABCDEFG', '0123456789abcdefGHIJ'].join('_');
      final googleKey = '${'AIza'}SyD1234567890abcdefGHIJKLM';
      final slackTok = ['xoxb', '1234567890', 'abcdef1234567890'].join('-');
      final awsKey = '${'AKIA'}IOSFODNN7EXAMPLE';
      final jwtHeader = '${'eyJ'}hbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9';
      final jwt = '$jwtHeader.eyJ1c2VyIjoiYWRtaW4ifQ.signature_part_123';
      final pemBegin = '-----BEGIN ${'PRIVATE KEY'}-----';
      final pemBody = 'MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSj';
      final pemEnd = '-----END ${'PRIVATE KEY'}-----';

      final raw = '''
openai=$openaiKey
anthropic=$anthropicKey
deepseek=$deepseekKey
github1=$githubClassic
github2=$githubPat
google=$googleKey
slack=$slackTok
aws=$awsKey
jwt=$jwt
$pemBegin
$pemBody
$pemEnd
''';
      final redacted = DiagnosticsRedactor.redactText(raw);

      for (final secret in [
        openaiKey,
        anthropicKey,
        deepseekKey,
        githubClassic,
        githubPat,
        googleKey,
        slackTok,
        awsKey,
        jwtHeader,
        pemBody,
      ]) {
        expect(redacted, isNot(contains(secret)), reason: 'Should redact $secret');
      }
      expect(redacted, contains('[REDACTED_API_KEY]'));
      expect(redacted, contains('[REDACTED_JWT]'));
      expect(redacted, contains('[REDACTED_PRIVATE_KEY]'));
    });

    test('redacts ephemeral session IDs, leases, and temporary workspace paths', () {
      const raw = r'''
created session ephem-deadbeef-1111 in /data/user/0/com.grassbag/files/.grassbag-ephemeral/ephem-deadbeef-1111/notes.txt
proxy DELETE /gbridge/v1/sessions/session-ephem-42?ephemeral=true
terminal term-ephem-9 cwd=/tmp/grassbag-ephemeral/ephem-9/work
windows C:\Users\alice\AppData\Local\Temp\grassbag-ephemeral\ephem-win-1\draft.md
{"ephemeralLease": "lease_abcdef1234567890xyz"}
customPath /var/tmp/custom-temp-sandbox-777 and customSid temp_custom_id_999
''';
      final redacted = DiagnosticsRedactor.redactText(
        raw,
        ephemeralPaths: const ['/var/tmp/custom-temp-sandbox-777'],
        ephemeralSessionIds: const ['temp_custom_id_999'],
      );

      for (final trace in const [
        'ephem-deadbeef-1111',
        'grassbag-ephemeral',
        'session-ephem-42',
        'term-ephem-9',
        'ephem-win-1',
        'lease_abcdef1234567890xyz',
        'custom-temp-sandbox-777',
        'temp_custom_id_999',
      ]) {
        expect(redacted, isNot(contains(trace)), reason: 'Zero-trace violation: $trace');
      }
      expect(redacted, contains('[REDACTED_EPHEMERAL_ID]'));
      expect(redacted, contains('[REDACTED_EPHEMERAL_PATH]'));
      expect(redacted, contains('[REDACTED_EPHEMERAL_LEASE]'));
    });

    test('sanitizes host addresses while preserving diagnostic structure', () {
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('http://127.0.0.1:13080'),
        'http://127.0.0.1:13080 (loopback)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('http://localhost:8080/health?token=secret'),
        'http://localhost:8080/... (loopback)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('http://192.168.1.42:18765'),
        'http://192.168.*.*:18765 (private-lan)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('http://10.20.30.40:18765'),
        'http://10.*.*.*:18765 (private-lan)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('https://203.0.113.42:8443/gbridge?p=999'),
        'https://203.*.*.*:8443/... (public-ip)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('https://user:pass@my-secret-box.internal.example.com:8443/ws?token=abc'),
        'https://m***x.***.com:8443/... (domain)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('http://mac-studio.local:18765'),
        'http://m***o.local:18765 (mdns)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress('uds:///data/user/0/app/files/gbridge.sock'),
        'uds://.../gbridge.sock (uds)',
      );
      expect(
        DiagnosticsRedactor.sanitizeHostAddress(''),
        '(未配置)',
      );
    });
  });

  group('DiagnosticsReportBuilder', () {
    test('handles empty state cleanly without crashing', () {
      const state = GrassBagAppState(
        appVersion: '1.9.2',
        appBuildNumber: 192,
      );
      final report = DiagnosticsReportBuilder.generate(
        state,
        platformLabel: 'Web',
        buildMode: 'release',
        generatedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
      );

      expect(report, contains('# GrassBag 脱敏诊断报告'));
      expect(report, contains('v1.9.2 (192)'));
      expect(report, contains('运行平台: Web'));
      expect(report, contains('构建模式: release'));
      expect(report, contains('当前主机: 无可用主机配置'));
      expect(report, contains('无最近错误告警'));
      expect(report, contains('暂无引擎/诊断日志'));
      // Idempotency check.
      expect(DiagnosticsRedactor.redactText(report), report);
    });

    test('includes Android container, permissions, capabilities and enforces temporary chat zero-trace', () {
      const localHost = ManagedHost(
        id: 'local',
        isLocal: true,
        name: '本机',
        address: 'http://127.0.0.1:13080',
        latency: '1ms',
        online: true,
        bridged: true,
        bridgeMode: 'uds',
        dshVersion: '0.3.0-rc.2',
        token: 'raw-host-secret-token-should-never-appear',
        sessionCookie: 'dsh-auth-local=raw-cookie-should-never-appear',
      );
      final caps = Capabilities.fromJson({
        'v': 1,
        'bridgeMode': 'uds',
        'bootId': 'boot-1',
        'dshVersion': '0.3.0-rc.2',
        'endpointsCount': 219,
        'host': {'name': 'local', 'isLocalAndroid': true},
        'domains': {
          'chat': {'ok': true},
          'files': {'ok': true},
          'phoneTools': {'ok': true},
          'experimental': {'ok': false, 'reason': 'disabled-by-flag'},
        },
      });
      final state = GrassBagAppState(
        appVersion: '1.9.2',
        appBuildNumber: 192,
        hosts: const [localHost],
        activeHostId: 'local',
        connectionPhase: ConnectionPhase.connected,
        liveCapabilities: caps,
        nativeStatusHydrated: true,
        isTemporaryChat: true,
        activeSessionId: 'ephem-live-session-999',
        temporaryChatCwd: '/data/local/tmp/grassbag-ephemeral/ephem-live-session-999',
        turns: const [
          NormalizedTurn(
            turnId: 'turn-1',
            userMessage: NormalizedUserMessage(
              id: 'msg-1',
              text: '绝密临时聊天消息正文_DO_NOT_LEAK',
            ),
            assistantText: '绝密临时回复内容_DO_NOT_LEAK',
          ),
        ],
        nativeRuntimeStatus: const NativeRuntimeStatus(
          initialized: true,
          containerExtracted: true,
          engineState: 'running',
          engineRunning: true,
          executorMode: 'proot',
          udsReady: true,
          bridgeReady: true,
          activeSlot: 'slot-a',
          canRollback: true,
          sdcardMounted: true,
          deviceAbi: 'arm64-v8a',
          sdkInt: 35,
          installedToolkits: ['git', 'python'],
        ),
        nativePermissions: const NativePermissionsStatus(
          accessibilityEnabled: true,
          overlayGranted: true,
          allFilesGranted: true,
          batteryOptIgnored: true,
          shizukuInstalled: true,
          shizukuRunning: true,
          shizukuAuthorized: true,
          shizukuHealthy: true,
          adbPrivilegeReady: true,
          activePrivilegeChannel: 'shizuku',
        ),
        adbPrivilege: const NativeAdbPrivilegeStatus(
          shizukuInstalled: true,
          shizukuRunning: true,
          shizukuAuthorized: true,
          shizukuHealthy: true,
          privilegeReady: true,
          activeChannel: 'shizuku',
        ),
        phoneVirtualDisplayEnabled: true,
        virtualDisplayActive: true,
        virtualDisplayAppLabel: 'PrivateBankingApp_DO_NOT_LEAK',
        recentErrors: [
          AppErrorRecord(
            id: 1,
            summary: 'Bridge auth retry with Bearer secret_err_tok_123',
            detail:
                'Failed https://203.0.113.88:8443/api?token=errTok99&p=errPair Cookie: gbridge-lan-auth-18765=errCookie777 path=/data/local/tmp/grassbag-ephemeral/ephem-live-session-999',
            timestamp: DateTime.utc(2026, 12, 18, 11, 59, 0),
          ),
        ],
        engineLogs: const [
          '[11:58:00] UDS ready at 127.0.0.1:13080',
          '[11:58:01] Authorization: Bearer log_bearer_secret_456 sk-proj-9999888877776666',
          '[11:58:02] ephem-live-session-999 touched /data/local/tmp/grassbag-ephemeral/ephem-live-session-999/a.txt',
        ],
      );

      final report = DiagnosticsReportBuilder.generate(
        state,
        platformLabel: 'Android',
        generatedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
      );

      // Snapshot sections present.
      expect(report, contains('Android SDK 35 · ABI arm64-v8a'));
      expect(report, contains('本机容器 UDS (local-uds)'));
      expect(report, contains('凭据状态: Token 已配置 · Cookie 已保存'));
      expect(report, contains('主机能力清单: 3/4 组可用 · RPC 接口 219'));
      expect(report, contains('本机容器引擎: state=running, running=true'));
      expect(report, contains('无障碍=是'));
      expect(report, contains('通道=shizuku, 就绪=是'));
      expect(report, contains('虚拟屏: 开关=是, 活跃=是'));
      expect(report, contains('203.*.*.*:8443'));

      // Zero secret & zero temporary chat leakage.
      for (final forbidden in const [
        'raw-host-secret-token-should-never-appear',
        'raw-cookie-should-never-appear',
        'ephem-live-session-999',
        'grassbag-ephemeral',
        '绝密临时聊天消息正文_DO_NOT_LEAK',
        '绝密临时回复内容_DO_NOT_LEAK',
        'PrivateBankingApp_DO_NOT_LEAK',
        'secret_err_tok_123',
        'errTok99',
        'errPair',
        'errCookie777',
        'log_bearer_secret_456',
        'sk-proj-9999888877776666',
        '203.0.113.88',
      ]) {
        expect(report, isNot(contains(forbidden)), reason: 'Must not leak $forbidden');
      }
    });

    test('distinguishes Vanilla Mux direct mode and truncates oversized logs keeping tail', () {
      const directHost = ManagedHost(
        id: 'direct-1',
        isLocal: false,
        name: 'prod-box.secretcorp.com',
        address: 'https://prod-box.secretcorp.com:8443/dsh?token=hostUrlSecret',
        latency: '22ms',
        online: true,
        bridged: false,
        directMode: true,
      );
      final logs = List<String>.generate(
        100,
        (i) => '[log-${i.toString().padLeft(3, '0')}] ${'x' * 80}',
      );
      final state = GrassBagAppState(
        hosts: const [directHost],
        activeHostId: directHost.id,
        connectionPhase: ConnectionPhase.connected,
        engineLogs: logs,
      );

      final report = DiagnosticsReportBuilder.generate(
        state,
        platformLabel: 'macOS',
        maxLogLines: 60,
        maxLogChars: 1200,
      );

      expect(report, contains('远程直连 / Vanilla Mux (direct)'));
      expect(report, contains('p***x.***.com'));
      expect(report, isNot(contains('prod-box.secretcorp.com')));
      expect(report, isNot(contains('hostUrlSecret')));
      expect(report, contains('省略更早 40 行'));
      expect(report, contains('已按最大 1200 字符截断保留尾部日志'));
      // Tail line preserved, earliest line omitted.
      expect(report, contains('[log-099]'));
      expect(report, isNot(contains('[log-000]')));
    });

    test('renders custom non-DSH kernel labels dynamically with zero DSH residue and scrubs generic secrets', () {
      const customKernel = _StubNonDshKernel(
        descriptor: KernelRuntimeDescriptor(
          kernelId: 'novacore',
          displayName: 'NovaCore Runtime',
          shortName: 'NovaCore',
          configPathHint: '~/.novacore/config.yml',
          installGuide: 'npm i -g novacore',
        ),
      );
      const host = ManagedHost(
        id: 'nova-remote',
        isLocal: false,
        name: '工作站',
        address: 'https://198.51.100.12:8443/api',
        latency: '12ms',
        online: true,
        bridged: true,
        bridgeMode: 'lan',
        dshVersion: '2.4.0',
      );
      final caps = Capabilities.fromJson({
        'v': 1,
        'bridgeMode': 'lan',
        'bootId': 'boot-nova',
        'dshVersion': '2.4.0',
        'endpointsCount': 42,
        'host': {'name': 'nova-remote', 'isLocalAndroid': false},
        'domains': {
          'chat': {'ok': true},
        },
      });
      final state = GrassBagAppState(
        kernel: customKernel,
        appVersion: '2.0.0',
        appBuildNumber: 200,
        hosts: const [host],
        activeHostId: host.id,
        connectionPhase: ConnectionPhase.connected,
        liveCapabilities: caps,
        engineLogs: const [
          'Cookie: custom_nova_cookie=nova_cookie_secret_123',
          'x-csrf-token: nova_csrf_secret_456',
          'client_secret=nova_client_secret_789 private_key=nova_priv_key_000',
        ],
      );

      final report = DiagnosticsReportBuilder.generate(
        state,
        platformLabel: 'macOS',
        generatedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
      );

      expect(report, contains('NovaCore 可用=是'));
      expect(report, contains('- NovaCore 版本: 2.4.0'));
      expect(report.toUpperCase(), isNot(contains('DSH')));
      expect(report, isNot(contains('nova_cookie_secret_123')));
      expect(report, isNot(contains('nova_csrf_secret_456')));
      expect(report, isNot(contains('nova_client_secret_789')));
      expect(report, isNot(contains('nova_priv_key_000')));

      // Empty shortName / displayName falls back cleanly to neutral label with zero DSH residue.
      const unnamedKernel = _StubNonDshKernel(
        descriptor: KernelRuntimeDescriptor(
          kernelId: 'generic',
          displayName: '   ',
          shortName: '   ',
          configPathHint: '~/.generic/config.yml',
          installGuide: '',
        ),
      );
      final neutralReport = DiagnosticsReportBuilder.generate(
        state.copyWith(kernel: unnamedKernel),
        platformLabel: 'macOS',
        generatedAt: DateTime.utc(2026, 12, 18, 12, 0, 0),
      );
      expect(neutralReport, contains('运行时核心 可用=是'));
      expect(neutralReport, contains('- 运行时核心 版本: 2.4.0'));
      expect(neutralReport.toUpperCase(), isNot(contains('DSH')));
    });
  });

  group('SettingsPage diagnostics export UI', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      GrassBagStorage.instance.resetCacheForTest();
      GrassBagController.disableAutoAppUpdateCheck = true;
    });

    tearDown(() {
      GrassBagController.disableAutoAppUpdateCheck = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    test('settings search aliases match diagnostics report keywords', () {
      expect(
        settingsSectionMatchesQuery(
          SettingsSection.diagnostics,
          title: SettingsSection.diagnostics.title,
          summary: '',
          groupTitle: '',
          rawQuery: '脱敏 报告',
        ),
        isTrue,
      );
    });

    testWidgets(
      'tapping 复制脱敏诊断报告 copies redacted Markdown bundle and shows toast',
      (tester) async {
        String? copiedText;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final args = call.arguments as Map<Object?, Object?>?;
            copiedText = args?['text']?.toString();
          }
          return null;
        });

        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 892);
        addTearDown(tester.view.reset);

        final ctrl = GrassBagController();
        final container = ProviderContainer(overrides: [
          appProvider.overrideWith((_) => ctrl),
        ]);
        addTearDown(container.dispose);

        const remoteHost = ManagedHost(
          id: 'remote-1',
          isLocal: false,
          name: '测试工作站',
          address: 'https://198.51.100.77:8443/gbridge?token=urlTokSecret',
          latency: '18ms',
          online: true,
          bridged: true,
          bridgeMode: 'lan',
          token: 'hostTokenSecret123',
          sessionCookie: 'gbridge-lan-auth-18765=cookieSecret123',
        );
        ctrl.setGlassTier(GrassBagGlassTier.solid);
        ctrl.state = ctrl.state.copyWith(
          appVersion: '1.9.2',
          appBuildNumber: 192,
          hosts: [ctrl.state.localHost, remoteHost],
          activeHostId: remoteHost.id,
          connectionPhase: ConnectionPhase.connected,
          isTemporaryChat: true,
          activeSessionId: 'ephem-ui-test-42',
          temporaryChatCwd: '/tmp/grassbag-ephemeral/ephem-ui-test-42',
          engineLogs: const [
            'Authorization: Bearer ui_bearer_secret_888',
            'apiKey=sk-proj-ui1234567890abcdef',
            'Set-Cookie: dsh-auth-local=uiCookieSecret; Path=/',
            'ephem-ui-test-42 at /tmp/grassbag-ephemeral/ephem-ui-test-42/file.txt',
          ],
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                  .toMaterialTheme(),
              home: SettingsPage(
                initialSection: SettingsSection.diagnostics,
                onOpenWebUi: () {},
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));

        final tile = find.byKey(const ValueKey('copy-diagnostics-report-tile'));
        expect(tile, findsOneWidget);
        expect(find.text('复制脱敏诊断报告'), findsOneWidget);

        await tester.tap(tile);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(copiedText, isNotNull);
        expect(copiedText, contains('# GrassBag 脱敏诊断报告'));
        expect(copiedText, contains('v1.9.2 (192)'));
        expect(copiedText, contains('198.*.*.*:8443'));
        expect(copiedText, contains('Bearer [REDACTED_TOKEN]'));
        expect(copiedText, contains('[REDACTED_API_KEY]'));
        expect(copiedText, contains('dsh-auth-local=[REDACTED_COOKIE]'));
        expect(copiedText, contains('[REDACTED_EPHEMERAL_ID]'));

        for (final leak in const [
          '198.51.100.77',
          'urlTokSecret',
          'hostTokenSecret123',
          'cookieSecret123',
          'ui_bearer_secret_888',
          'sk-proj-ui1234567890abcdef',
          'uiCookieSecret',
          'ephem-ui-test-42',
          'grassbag-ephemeral',
        ]) {
          expect(copiedText, isNot(contains(leak)), reason: 'Clipboard leaked $leak');
        }

        expect(find.text('已复制脱敏诊断报告'), findsOneWidget);
        // Let the auto-dismiss toast timer complete cleanly.
        await tester.pump(const Duration(seconds: 3));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });
}

class _NeutralStubAuthPolicy implements KernelAuthPolicy {
  const _NeutralStubAuthPolicy();

  @override
  List<RegExp> get sensitiveCookiePatterns => const [];

  @override
  List<String> get sessionCookiePrefixes => const [];

  @override
  bool hasSessionCookie(String cookies) => false;

  @override
  bool isSensitiveCookieName(String cookieName) => false;

  @override
  String redactSensitiveCookies(
    String input, {
    String replacement = '[REDACTED]',
  }) =>
      input;

  @override
  KernelAuthGuidance buildAuthGuidance({String? hostAddress}) =>
      const KernelAuthGuidance(title: 'Sign in', summary: 'Sign in');
}

class _StubNonDshKernel implements AgentKernelPort {
  const _StubNonDshKernel({required this.descriptor});

  @override
  final KernelRuntimeDescriptor descriptor;

  @override
  KernelAuthPolicy get authPolicy => const _NeutralStubAuthPolicy();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
