import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/ios_ictrl_client.dart';

class _SpyHttpClient implements HttpClient {
  _SpyHttpClient(this._inner);

  final HttpClient _inner;
  int connectionTimeoutSetCount = 0;
  int findProxySetCount = 0;
  int closeCount = 0;
  int postUrlCallCount = 0;
  String Function(Uri url)? capturedFindProxy;

  @override
  Future<HttpClientRequest> postUrl(Uri url) {
    postUrlCallCount++;
    return _inner.postUrl(url);
  }

  @override
  Duration? get connectionTimeout => _inner.connectionTimeout;

  @override
  set connectionTimeout(Duration? value) {
    connectionTimeoutSetCount++;
    _inner.connectionTimeout = value;
  }

  @override
  set findProxy(String Function(Uri url)? f) {
    findProxySetCount++;
    capturedFindProxy = f;
    _inner.findProxy = f;
  }

  @override
  void close({bool force = false}) {
    closeCount++;
    _inner.close(force: force);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockIctrlServer {
  _MockIctrlServer._(this.server);

  final HttpServer server;
  final List<Map<String, dynamic>> receivedRequests = <Map<String, dynamic>>[];
  String? requiredToken;
  bool forcePairingRequired = false;

  String get baseUrl => 'http://127.0.0.1:${server.port}';

  static Future<_MockIctrlServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final mock = _MockIctrlServer._(server);
    server.listen(mock._handle);
    return mock;
  }

  Future<void> _handle(HttpRequest req) async {
    final body = await utf8.decoder.bind(req).join();
    final Map<String, dynamic> rpc = body.isNotEmpty
        ? Map<String, dynamic>.from(jsonDecode(body) as Map)
        : <String, dynamic>{};

    final authHeader = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final tokenHeader = req.headers.value('x-ictrl-token') ?? '';
    receivedRequests.add(<String, dynamic>{
      'path': req.uri.path,
      'auth': authHeader,
      'token': tokenHeader,
      'rpc': rpc,
    });

    if (requiredToken != null && tokenHeader != requiredToken) {
      req.response.statusCode = HttpStatus.unauthorized;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode(<String, dynamic>{
        'jsonrpc': '2.0',
        'id': rpc['id'],
        'error': <String, dynamic>{'code': -32001, 'message': 'Invalid pairing token'},
      }));
      await req.response.close();
      return;
    }

    final method = rpc['method']?.toString() ?? '';
    final params = rpc['params'] is Map
        ? Map<String, dynamic>.from(rpc['params'] as Map)
        : <String, dynamic>{};

    dynamic result;
    switch (method) {
      case 'health':
        result = <String, dynamic>{'status': 'ok', 'runner': 'iCTRL'};
        break;
      case 'status':
        result = <String, dynamic>{
          'running': true,
          'paired': !forcePairingRequired,
          'pairingRequired': forcePairingRequired,
          'version': '1.2.0',
          'activeBundleId': 'com.apple.mobilesafari',
        };
        break;
      case 'skill':
        result = <String, dynamic>{
          'name': 'iCTRL',
          'methods': <String>[
            'health',
            'status',
            'skill',
            'screenshot',
            'ui_tree',
            'tap',
            'double_tap',
            'long_press',
            'swipe',
            'type_text',
            'press_button',
            'launch_app',
            'open_url',
          ],
        };
        break;
      case 'screenshot':
        result = <String, dynamic>{
          'base64': 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
          'mimeType': 'image/png',
          'width': 1170,
          'height': 2532,
        };
        break;
      case 'ui_tree':
      case 'hierarchy':
        result = <String, dynamic>{
          'method': method,
          'root': <String, dynamic>{
            'type': 'Application',
            'label': 'Safari',
            'children': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'Button', 'label': '刷新', 'x': 200, 'y': 64},
            ],
          },
        };
        break;
      default:
        result = <String, dynamic>{'ok': true, 'method': method, 'echo': params};
        break;
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(<String, dynamic>{
      'jsonrpc': '2.0',
      'id': rpc['id'],
      'result': result,
    }));
    await req.response.close();
  }

  Future<void> close() => server.close(force: true);
}

void main() {
  group('IosIctrlClient JSON-RPC 2.0 protocol & methods', () {
    late _MockIctrlServer server;
    late IosIctrlClient client;

    setUp(() async {
      server = await _MockIctrlServer.start();
      server.requiredToken = 'pair-secret-42';
      client = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: server.baseUrl,
          pairingToken: 'pair-secret-42',
        ),
      );
    });

    tearDown(() async {
      client.close(force: true);
      await server.close();
    });

    test('probes health, status, skill with pairing headers', () async {
      final health = await client.health();
      expect(health.ok, isTrue);
      expect(health.data?['runner'], 'iCTRL');

      final status = await client.status();
      expect(status.ok, isTrue);
      expect(status.data?.reachable, isTrue);
      expect(status.data?.paired, isTrue);
      expect(status.data?.version, '1.2.0');

      final skill = await client.skill();
      expect(skill.ok, isTrue);
      expect(skill.data?['methods'], contains('screenshot'));

      expect(server.receivedRequests.first['auth'], 'Bearer pair-secret-42');
      expect(server.receivedRequests.first['token'], 'pair-secret-42');
    });

    test('supports screenshot, uiTree, hierarchy, gestures, typeText, pressButton, launchApp, openUrl', () async {
      final shot = await client.screenshot(format: 'png');
      expect(shot.ok, isTrue);
      expect(shot.data?.mimeType, 'image/png');
      expect(shot.data?.width, 1170);

      final tree = await client.uiTree(maxDepth: 5);
      expect(tree.ok, isTrue);
      expect(tree.data?['method'], 'ui_tree');

      final hier = await client.hierarchy(maxDepth: 3);
      expect(hier.ok, isTrue);
      expect(hier.data?['method'], 'hierarchy');

      final tap = await client.tap(120, 240);
      expect(tap.ok, isTrue);
      expect((tap.data?['echo'] as Map)['x'], 120.0);

      final dtap = await client.doubleTap(50, 60);
      expect(dtap.ok, isTrue);
      expect(dtap.data?['method'], 'double_tap');

      final lp = await client.longPress(80, 90, durationMs: 900);
      expect(lp.ok, isTrue);
      expect((lp.data?['echo'] as Map)['durationMs'], 900);

      final sw = await client.swipe(10, 500, 10, 100, durationMs: 250);
      expect(sw.ok, isTrue);
      expect((sw.data?['echo'] as Map)['y2'], 100.0);

      final typed = await client.typeText('hello grassbag', submit: true);
      expect(typed.ok, isTrue);
      expect((typed.data?['echo'] as Map)['submit'], isTrue);

      final btn = await client.pressButton(IosHardwareButton.home);
      expect(btn.ok, isTrue);
      expect((btn.data?['echo'] as Map)['button'], 'home');

      final launch = await client.launchApp('com.apple.mobilesafari');
      expect(launch.ok, isTrue);
      expect((launch.data?['echo'] as Map)['bundleId'], 'com.apple.mobilesafari');

      final open = await client.openUrl('https://example.com/docs');
      expect(open.ok, isTrue);
      expect((open.data?['echo'] as Map)['url'], 'https://example.com/docs');
    });

    test('detects pairing token mismatch gracefully', () async {
      final badClient = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: server.baseUrl,
          pairingToken: 'wrong-token',
        ),
      );
      addTearDown(() => badClient.close(force: true));

      final health = await badClient.health();
      expect(health.ok, isFalse);
      expect(health.errorCode, 'pairing_unauthorized');
      expect(health.guidance, contains('配对'));

      final st = await badClient.status();
      expect(st.ok, isTrue);
      expect(st.data?.reachable, isTrue);
      expect(st.data?.paired, isFalse);
      expect(st.data?.needsPairing, isTrue);
    });
  });

  group('Graceful degradation when iCTRL is not running', () {
    test('returns Chinese guidance instead of throwing when unreachable', () async {
      final unused = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final port = unused.port;
      await unused.close(force: true);

      final client = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:$port',
          timeout: const Duration(seconds: 2),
        ),
      );
      addTearDown(() => client.close(force: true));

      final health = await client.health();
      expect(health.ok, isFalse);
      expect(health.errorCode, 'ictrl_not_running');
      expect(health.guidance, contains('iCTRL'));
      expect(health.guidance, contains('快捷指令'));

      final st = await client.status();
      expect(st.ok, isTrue);
      expect(st.data?.reachable, isFalse);
      expect(st.data?.paired, isFalse);
    });

    test('blocks non-loopback endpoint by default (SSRF fail-closed)', () async {
      final client = IosIctrlClient(
        config: const IosIctrlConfig(baseUrl: 'http://192.168.1.50:8200'),
      );
      addTearDown(() => client.close(force: true));

      final res = await client.health();
      expect(res.ok, isFalse);
      expect(res.errorCode, 'invalid_endpoint');
    });

    test('rejects empty-host and userInfo endpoint URLs fail-closed', () async {
      final invalidCases = <IosIctrlConfig>[
        const IosIctrlConfig(baseUrl: 'http:///rpc'),
        const IosIctrlConfig(baseUrl: 'https:///rpc', allowNonLoopback: true),
        const IosIctrlConfig(baseUrl: 'http://:8200', allowNonLoopback: true),
        const IosIctrlConfig(baseUrl: 'https://', allowNonLoopback: true),
        const IosIctrlConfig(baseUrl: 'http://user:pass@127.0.0.1:8200'),
        const IosIctrlConfig(baseUrl: 'http://token@localhost:8200'),
        const IosIctrlConfig(baseUrl: 'http://user:pass@[::1]:8200'),
        const IosIctrlConfig(
          baseUrl: 'https://admin:secret@192.168.1.50:8200',
          allowNonLoopback: true,
        ),
      ];

      for (final cfg in invalidCases) {
        final client = IosIctrlClient(config: cfg);
        addTearDown(() => client.close(force: true));

        final res = await client.health();
        expect(
          res.ok,
          isFalse,
          reason: 'Expected ${cfg.baseUrl} to be rejected',
        );
        expect(
          res.errorCode,
          'invalid_endpoint',
          reason: 'Expected invalid_endpoint for ${cfg.baseUrl}',
        );
      }
    });
  });

  group('IosPhoneSafetyGate fail-closed security', () {
    late _MockIctrlServer server;

    setUp(() async {
      server = await _MockIctrlServer.start();
    });

    tearDown(() async {
      await server.close();
    });

    test('blocks dangerous URL schemes and unlisted schemes', () async {
      final client = IosIctrlClient(config: IosIctrlConfig(baseUrl: server.baseUrl));
      addTearDown(() => client.close(force: true));

      for (final badUrl in <String>[
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:text/html,<script>alert(1)</script>',
        'vbscript:msgbox(1)',
        'itms-services://?action=download-manifest',
        'custom-evil://pwn',
        'https://example.com/\r\nInjected',
      ]) {
        final res = await client.openUrl(badUrl);
        expect(res.ok, isFalse, reason: 'Expected $badUrl to be blocked');
        expect(res.errorCode, startsWith('safety_blocked:'));
      }
      expect(server.receivedRequests, isEmpty);
    });

    test('hard-blocks financial/payment/settings Bundle IDs', () async {
      final client = IosIctrlClient(config: IosIctrlConfig(baseUrl: server.baseUrl));
      addTearDown(() => client.close(force: true));

      for (final bundle in <String>[
        'com.alipay.iphoneclient',
        'com.apple.Passbook',
        'com.apple.Preferences',
        'com.icbc.iphoneclient',
        'com.demo.mobilebank',
      ]) {
        final res = await client.launchApp(bundle);
        expect(res.ok, isFalse, reason: 'Expected $bundle to be blocked');
        expect(res.errorCode, 'safety_blocked:protected_bundle_id');
      }
      expect(server.receivedRequests, isEmpty);
    });

    test('fails closed on high-risk keywords without confirmation hook, and honors hook decision', () async {
      final failClosedClient = IosIctrlClient(config: IosIctrlConfig(baseUrl: server.baseUrl));
      addTearDown(() => failClosedClient.close(force: true));

      final blockedPay = await failClosedClient.tap(100, 200, elementLabel: '立即支付 ¥199');
      expect(blockedPay.ok, isFalse);
      expect(blockedPay.errorCode, 'safety_blocked:confirmation_unavailable');

      final blockedDelete = await failClosedClient.typeText('确认删除全部聊天记录');
      expect(blockedDelete.ok, isFalse);
      expect(blockedDelete.errorCode, 'safety_blocked:confirmation_unavailable');
      expect(server.receivedRequests, isEmpty);

      var promptCount = 0;
      final confirmedClient = IosIctrlClient(
        config: IosIctrlConfig(baseUrl: server.baseUrl),
        safetyGate: IosPhoneSafetyGate(
          onConfirmHighRisk: (decision) async {
            promptCount++;
            return decision.actionType == 'type_text';
          },
        ),
      );
      addTearDown(() => confirmedClient.close(force: true));

      final allowed = await confirmedClient.typeText('发送消息给张三');
      expect(allowed.ok, isTrue);
      expect(promptCount, 1);

      final rejected = await confirmedClient.tap(50, 50, elementLabel: '删除账号');
      expect(rejected.ok, isFalse);
      expect(rejected.errorCode, 'safety_blocked:user_rejected');
      expect(promptCount, 2);
    });

    test('blocks percent-encoded Chinese high-risk keywords and malformed percent-encoding (fail-closed)', () async {
      final gate = IosPhoneSafetyGate();
      final client = IosIctrlClient(
        config: IosIctrlConfig(baseUrl: server.baseUrl),
        safetyGate: gate,
      );
      addTearDown(() => client.close(force: true));

      // Percent-encoded high-risk Chinese keywords (%E8%BD%AC%E8%B4%A6 = 转账, %E6%94%AF%E4%BB%98 = 支付)
      for (final encodedHighRiskUrl in <String>[
        'https://example.com/%E8%BD%AC%E8%B4%A6',
        'https://example.com/action?op=%E8%BD%AC%E8%B4%A6',
        'https://example.com/action?q=%E6%94%AF%E4%BB%98&q=safe',
        'https://example.com/page#%E8%BD%AC%E8%B4%A6',
        'shortcuts://run-shortcut?name=%E8%BD%AC%E8%B4%A6',
      ]) {
        final decision = gate.evaluateUrl(encodedHighRiskUrl);
        expect(
          decision.requiresConfirmation,
          isTrue,
          reason: 'Expected $encodedHighRiskUrl to require confirmation',
        );
        expect(decision.code, 'high_risk_url_keyword');

        final res = await client.openUrl(encodedHighRiskUrl);
        expect(res.ok, isFalse);
        expect(res.errorCode, 'safety_blocked:confirmation_unavailable');
      }

      // Malformed / invalid percent-encoding must fail closed with block.
      for (final malformedUrl in <String>[
        'https://example.com/%ZZ',
        'https://example.com/abc%2',
        'https://example.com/trailing%',
        'https://example.com/%E8%BD',
        'https://example.com/?q=%FF%FE',
        'shortcuts://run-shortcut?name=%ZZ',
      ]) {
        final decision = gate.evaluateUrl(malformedUrl);
        expect(
          decision.isBlocked,
          isTrue,
          reason: 'Expected malformed URL $malformedUrl to be blocked',
        );
        expect(decision.code, 'invalid_url_encoding');

        final res = await client.openUrl(malformedUrl);
        expect(res.ok, isFalse);
        expect(res.errorCode, 'safety_blocked:invalid_url_encoding');
      }

      expect(server.receivedRequests, isEmpty);
    });
  });

  group('IosIctrlClient transport hardening (redirect, size cap, total timeout)', () {
    test('blocks 307 redirect fail-closed without following or leaking tokens', () async {
      final sinkServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var sinkHitCount = 0;
      sinkServer.listen((req) async {
        sinkHitCount++;
        req.response.statusCode = HttpStatus.ok;
        req.response.write('{"jsonrpc":"2.0","id":"1","result":{"leaked":true}}');
        await req.response.close();
      });
      addTearDown(() => sinkServer.close(force: true));

      final redirectServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      redirectServer.listen((req) async {
        await req.drain<void>();
        req.response.statusCode = HttpStatus.temporaryRedirect;
        req.response.headers.set(
          HttpHeaders.locationHeader,
          'http://127.0.0.1:${sinkServer.port}/rpc',
        );
        await req.response.close();
      });
      addTearDown(() => redirectServer.close(force: true));

      final client = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:${redirectServer.port}',
          pairingToken: 'super-secret-token',
        ),
      );
      addTearDown(() => client.close(force: true));

      final res = await client.health();
      expect(res.ok, isFalse);
      expect(res.errorCode, 'ictrl_redirect_blocked');
      expect(res.httpStatus, HttpStatus.temporaryRedirect);
      expect(sinkHitCount, 0);
    });

    test('aborts oversized response bodies with response_too_large (default 16 MiB & streaming cap)', () async {
      expect(const IosIctrlConfig().maxResponseBytes, 16 * 1024 * 1024);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/rpc-header') {
          // Advertises > 16 MiB Content-Length on default config.
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentLength = (16 * 1024 * 1024) + 1024;
          try {
            req.response.add(List<int>.filled(1024, 0x61));
            await req.response.flush();
          } catch (_) {}
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }

        // Chunked streaming response (unknown contentLength) exceeding configured cap.
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.chunkedTransferEncoding = true;
        final chunk = List<int>.filled(4096, 0x61);
        try {
          for (var i = 0; i < 64; i++) {
            req.response.add(chunk);
            await req.response.flush();
          }
          await req.response.close();
        } catch (_) {
          // Client aborts connection once byte cap is exceeded.
        }
      });
      addTearDown(() => server.close(force: true));

      final defaultClient = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          rpcPath: '/rpc-header',
        ),
      );
      addTearDown(() => defaultClient.close(force: true));

      final headerOversized = await defaultClient.health();
      expect(headerOversized.ok, isFalse);
      expect(headerOversized.errorCode, 'response_too_large');

      final cappedClient = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          rpcPath: '/rpc-stream',
          maxResponseBytes: 16 * 1024,
        ),
      );
      addTearDown(() => cappedClient.close(force: true));

      final streamOversized = await cappedClient.health();
      expect(streamOversized.ok, isFalse);
      expect(streamOversized.errorCode, 'response_too_large');
    });

    test('enforces single monotonic total timeout budget across headers and body and aborts cleanly', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        await req.drain<void>();
        if (req.uri.path == '/rpc-stall') {
          // Never responds until server closes.
          await Future<void>.delayed(const Duration(seconds: 5));
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        // Two phases each shorter than 300ms (180ms + 220ms = 400ms > 300ms total budget).
        await Future<void>.delayed(const Duration(milliseconds: 180));
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.chunkedTransferEncoding = true;
        try {
          req.response.write('{"jsonrpc":"2.0","id":"1","result":{');
          await req.response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 220));
          req.response.write('"status":"ok"}}');
          await req.response.close();
        } catch (_) {
          // Expected when client aborts on total timeout.
        }
      });
      addTearDown(() => server.close(force: true));

      final client = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          rpcPath: '/rpc-slow',
          timeout: const Duration(milliseconds: 300),
        ),
      );
      addTearDown(() => client.close(force: true));

      final sw = Stopwatch()..start();
      final res = await client.health();
      sw.stop();

      expect(res.ok, isFalse);
      expect(res.errorCode, 'ictrl_timeout');
      // Must abort around the single 300ms budget rather than allowing 2x/3x timeout.
      expect(sw.elapsedMilliseconds, lessThan(550));

      final stallClient = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:${server.port}',
          rpcPath: '/rpc-stall',
          timeout: const Duration(milliseconds: 150),
        ),
      );
      addTearDown(() => stallClient.close(force: true));

      final stallSw = Stopwatch()..start();
      final stallRes = await stallClient.health();
      stallSw.stop();
      expect(stallRes.ok, isFalse);
      expect(stallRes.errorCode, 'ictrl_timeout');
      expect(stallSw.elapsedMilliseconds, lessThan(450));
    });

    test('configures DIRECT loopback proxy policy and timeout on owned HttpClient', () {
      final rawInner = HttpClient();
      final ownedSpy = _SpyHttpClient(rawInner);
      final client = HttpOverrides.runZoned(
        () => IosIctrlClient(
          config: const IosIctrlConfig(timeout: Duration(seconds: 7)),
        ),
        createHttpClient: (_) => ownedSpy,
      );
      addTearDown(() => client.close(force: true));

      expect(ownedSpy.connectionTimeout, const Duration(seconds: 7));
      expect(ownedSpy.connectionTimeoutSetCount, 1);
      expect(ownedSpy.findProxySetCount, 1);
      final findProxy = ownedSpy.capturedFindProxy;
      expect(findProxy, isNotNull);

      for (final loopbackUri in <Uri>[
        Uri.parse('http://127.0.0.1:8200/rpc'),
        Uri.parse('http://127.42.1.9:8200/rpc'),
        Uri.parse('http://127.1:8200/rpc'),
        Uri.parse('http://0x7f000001:8200/rpc'),
        Uri.parse('http://2130706433:8200/rpc'),
        Uri.parse('http://0177.0.0.1:8200/rpc'),
        Uri.parse('http://localhost:8200/rpc'),
        Uri.parse('http://ictrl.localhost:8200/rpc'),
        Uri.parse('http://sub.ictrl.localhost.:8200/rpc'),
        Uri.parse('http://ip6-localhost:8200/rpc'),
        Uri.parse('http://ip6-loopback:8200/rpc'),
        Uri.parse('http://ip6-localhost.:8200/rpc'),
        Uri.parse('http://[::1]:8200/rpc'),
        Uri.parse('http://[::]:8200/rpc'),
        Uri.parse('http://0.0.0.0:8200/rpc'),
        Uri.parse('http://0:8200/rpc'),
        Uri.parse('http://[::ffff:127.0.0.1]:8200/rpc'),
        Uri.parse('http://[::ffff:127.2.3.4]:8200/rpc'),
        Uri.parse('http://[::127.0.0.1]:8200/rpc'),
        Uri.parse('http://[::ffff:0:127.0.0.1]:8200/rpc'),
        Uri.parse('http://[64:ff9b::127.0.0.1]:8200/rpc'),
        Uri.parse('http://[::ffff:0.0.0.0]:8200/rpc'),
      ]) {
        expect(
          findProxy!(loopbackUri),
          'DIRECT',
          reason: 'Expected DIRECT for loopback URI $loopbackUri',
        );
      }

      for (final nonLoopbackUri in <Uri>[
        Uri.parse('http://192.168.1.50:8200/rpc'),
        Uri.parse('https://example.com/rpc'),
        Uri.parse('http://notlocalhost:8200/rpc'),
        Uri.parse('http://[::ffff:192.168.1.1]:8200/rpc'),
      ]) {
        expect(
          findProxy!(nonLoopbackUri),
          HttpClient.findProxyFromEnvironment(nonLoopbackUri),
          reason: 'Expected environment proxy resolution for $nonLoopbackUri',
        );
      }

      client.updateConfig(const IosIctrlConfig(timeout: Duration(seconds: 21)));
      expect(ownedSpy.connectionTimeout, const Duration(seconds: 21));
      expect(ownedSpy.connectionTimeoutSetCount, 2);
    });

    test('does not mutate externally injected HttpClient timeout or findProxy on init or updateConfig', () {
      final rawExternal = HttpClient()
        ..connectionTimeout = const Duration(seconds: 33);
      addTearDown(() => rawExternal.close(force: true));
      final externalSpy = _SpyHttpClient(rawExternal);

      final client = IosIctrlClient(
        config: const IosIctrlConfig(timeout: Duration(seconds: 5)),
        httpClient: externalSpy,
      );

      expect(externalSpy.connectionTimeout, const Duration(seconds: 33));
      expect(externalSpy.connectionTimeoutSetCount, 0);
      expect(externalSpy.findProxySetCount, 0);

      client.updateConfig(const IosIctrlConfig(timeout: Duration(seconds: 9)));
      expect(externalSpy.connectionTimeout, const Duration(seconds: 33));
      expect(externalSpy.connectionTimeoutSetCount, 0);

      client.close(force: true);
      expect(externalSpy.closeCount, 0);
    });
  });

  group('IosIctrlClient SSRF, cloud metadata, URL safety & DNS fail-closed hardening', () {
    test('blocks cloud metadata and link-local endpoints regardless of allowNonLoopback', () async {
      final blockedUrls = <String>[
        'http://169.254.169.254:8200',
        'http://169.254.0.1:8200',
        'http://169.254.43518:8200',
        'http://0xa9fea9fe:8200',
        'http://2852039166:8200',
        'http://100.100.100.200:8200',
        'http://[fe80::1]:8200',
        'http://[fec0::1]:8200',
        'http://[fd00:ec2::254]:8200',
        'http://[::ffff:169.254.169.254]:8200',
        'http://[::169.254.169.254]:8200',
        'http://[::ffff:0:169.254.169.254]:8200',
        'http://[64:ff9b::169.254.169.254]:8200',
        'http://[64:ff9b:1::169.254.169.254]:8200',
        'http://metadata.google.internal:8200',
        'http://sub.metadata.google.internal:8200',
        'http://metadata.goog:8200',
        'http://metadata.goog.:8200',
        'http://metadata.azure.internal:8200',
        'http://instance-data:8200',
        'http://instance-data.ec2.internal:8200',
        'http://metadata.tencentyun.com:8200',
        'http://device.local:8200',
      ];

      final rawHttp = HttpClient();
      addTearDown(() => rawHttp.close(force: true));
      final spy = _SpyHttpClient(rawHttp);

      for (final allowNonLoopback in <bool>[false, true]) {
        for (final url in blockedUrls) {
          var resolverCalls = 0;
          final client = IosIctrlClient(
            config: IosIctrlConfig(
              baseUrl: url,
              pairingToken: 'secret-token',
              allowNonLoopback: allowNonLoopback,
            ),
            httpClient: spy,
            hostResolver: (_) async {
              resolverCalls++;
              return <InternetAddress>[InternetAddress('192.168.1.50')];
            },
          );

          final res = await client.health();
          expect(
            res.ok,
            isFalse,
            reason: 'Expected $url (allowNonLoopback=$allowNonLoopback) to be blocked',
          );
          expect(
            res.errorCode,
            'invalid_endpoint',
            reason: 'Expected invalid_endpoint for $url',
          );
          expect(resolverCalls, 0);
        }
      }
      expect(spy.postUrlCallCount, 0);
    });

    test('blocks backslashes, control chars, internal whitespace, and empty-userinfo @host', () async {
      final rawHttp = HttpClient();
      addTearDown(() => rawHttp.close(force: true));
      final spy = _SpyHttpClient(rawHttp);

      final invalidConfigs = <IosIctrlConfig>[
        const IosIctrlConfig(baseUrl: r'http://127.0.0.1\@evil.com:8200'),
        const IosIctrlConfig(
          baseUrl: r'https://example.com\@169.254.169.254:8200',
          allowNonLoopback: true,
        ),
        const IosIctrlConfig(baseUrl: 'http://127.0.0.1:8200\r\nX-Injected: 1'),
        const IosIctrlConfig(baseUrl: 'http://127.0.0.1:8200\x00'),
        const IosIctrlConfig(baseUrl: '\thttp://127.0.0.1:8200'),
        const IosIctrlConfig(baseUrl: 'http://127.0.0.1 :8200'),
        const IosIctrlConfig(baseUrl: 'http://127.0.0.1:8200/rpc extra'),
        const IosIctrlConfig(baseUrl: 'http://@127.0.0.1:8200'),
        const IosIctrlConfig(
          baseUrl: 'https://@remote.example.com:8200',
          allowNonLoopback: true,
        ),
        const IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:8200',
          rpcPath: '/rpc\r\nInjected',
        ),
        const IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:8200',
          rpcPath: r'/rpc\evil',
        ),
        const IosIctrlConfig(
          baseUrl: 'http://127.0.0.1:8200',
          rpcPath: '/rpc path',
        ),
      ];

      for (final cfg in invalidConfigs) {
        final client = IosIctrlClient(config: cfg, httpClient: spy);
        final res = await client.health();
        expect(
          res.ok,
          isFalse,
          reason: 'Expected ${cfg.baseUrl} (${cfg.rpcPath}) to be rejected',
        );
        expect(res.errorCode, 'invalid_endpoint');
      }
      expect(spy.postUrlCallCount, 0);
    });

    test('fails closed with ictrl_blocked_host when remote domain DNS resolves to link-local/metadata or fails', () async {
      final rawHttp = HttpClient();
      addTearDown(() => rawHttp.close(force: true));
      final spy = _SpyHttpClient(rawHttp);

      final blockedResolutions = <String, List<InternetAddress>>{
        'ipv4-imds': <InternetAddress>[InternetAddress('169.254.169.254')],
        'ipv4-alibaba-imds': <InternetAddress>[InternetAddress('100.100.100.200')],
        'ipv6-link-local': <InternetAddress>[InternetAddress('fe80::1')],
        'ipv6-aws-imds': <InternetAddress>[InternetAddress('fd00:ec2::254')],
        'ipv6-mapped-imds': <InternetAddress>[InternetAddress('::ffff:169.254.169.254')],
        'ipv6-nat64-imds': <InternetAddress>[InternetAddress('64:ff9b::169.254.169.254')],
        'mixed-lan-and-imds': <InternetAddress>[
          InternetAddress('192.168.1.50'),
          InternetAddress('169.254.169.254'),
        ],
        'empty-dns': <InternetAddress>[],
      };

      for (final entry in blockedResolutions.entries) {
        String? lookedUpHost;
        final client = IosIctrlClient(
          config: const IosIctrlConfig(
            baseUrl: 'https://ictrl-remote.example.com:8200',
            pairingToken: 'top-secret-token',
            allowNonLoopback: true,
          ),
          httpClient: spy,
          hostResolver: (host) async {
            lookedUpHost = host;
            return entry.value;
          },
        );

        final res = await client.health();
        expect(res.ok, isFalse, reason: 'Case ${entry.key} must be blocked');
        expect(
          res.errorCode,
          'ictrl_blocked_host',
          reason: 'Case ${entry.key} must return ictrl_blocked_host',
        );
        expect(lookedUpHost, 'ictrl-remote.example.com');
      }

      // DNS lookup throwing exception must also fail closed with ictrl_blocked_host.
      final throwingClient = IosIctrlClient(
        config: const IosIctrlConfig(
          baseUrl: 'https://nxdomain.example.com:8200',
          pairingToken: 'top-secret-token',
          allowNonLoopback: true,
        ),
        httpClient: spy,
        hostResolver: (_) async => throw const SocketException('Failed host lookup'),
      );
      final throwRes = await throwingClient.health();
      expect(throwRes.ok, isFalse);
      expect(throwRes.errorCode, 'ictrl_blocked_host');
      expect(spy.postUrlCallCount, 0);
    });

    test('skips DNS hostResolver for loopback and IP literal endpoints, and allows safe resolved remote domain', () async {
      final server = await _MockIctrlServer.start();
      addTearDown(() => server.close());

      // Loopback hostname with allowNonLoopback: true should not invoke hostResolver.
      var loopbackResolverCalls = 0;
      final loopbackClient = IosIctrlClient(
        config: IosIctrlConfig(
          baseUrl: 'http://localhost:${server.server.port}',
          allowNonLoopback: true,
        ),
        hostResolver: (_) async {
          loopbackResolverCalls++;
          return const <InternetAddress>[];
        },
      );
      addTearDown(() => loopbackClient.close(force: true));
      final loopbackRes = await loopbackClient.health();
      expect(loopbackRes.ok, isTrue);
      expect(loopbackResolverCalls, 0);

      // Safe remote domain resolution passes DNS check and proceeds to HTTP transport.
      final rawHttp = HttpClient();
      addTearDown(() => rawHttp.close(force: true));
      final spy = _SpyHttpClient(rawHttp);
      var remoteResolverCalls = 0;
      final safeRemoteClient = IosIctrlClient(
        config: const IosIctrlConfig(
          baseUrl: 'http://safe-remote.invalid:8200',
          allowNonLoopback: true,
          timeout: Duration(milliseconds: 200),
        ),
        httpClient: spy,
        hostResolver: (host) async {
          remoteResolverCalls++;
          expect(host, 'safe-remote.invalid');
          return <InternetAddress>[InternetAddress('192.168.1.50')];
        },
      );
      final safeRes = await safeRemoteClient.health();
      expect(remoteResolverCalls, 1);
      expect(spy.postUrlCallCount, 1);
      expect(safeRes.errorCode, isNot('ictrl_blocked_host'));
    });
  });

  group('IosShortcutUrlBuilder anti-injection & encoding', () {
    test('strictly encodes Chinese names and special query chars to prevent injection', () {
      final uri = IosShortcutUrlBuilder.build(
        name: '早安播报 & 日程=汇总',
        inputText: 'a=1&input=clipboard&text=evil#frag',
      );
      expect(uri.scheme, 'shortcuts');
      expect(uri.host, 'run-shortcut');
      expect(uri.queryParameters['name'], '早安播报 & 日程=汇总');
      expect(uri.queryParameters['input'], 'text');
      expect(uri.queryParameters['text'], 'a=1&input=clipboard&text=evil#frag');
      expect(uri.toString(), isNot(contains('&input=clipboard')));
      expect(uri.toString(), isNot(contains('+')));
    });

    test('encodes spaces as %20 (RFC-3986) instead of + and encodes reserved delimiters', () {
      final uri = IosShortcutUrlBuilder.build(
        name: 'Daily Brief + Weather',
        inputText: 'hello world + a&b=c#d',
      );
      final raw = uri.toString();
      expect(raw, contains('name=Daily%20Brief%20%2B%20Weather'));
      expect(raw, contains('text=hello%20world%20%2B%20a%26b%3Dc%23d'));
      expect(raw, isNot(contains('+')));
      expect(uri.queryParameters['name'], 'Daily Brief + Weather');
      expect(uri.queryParameters['text'], 'hello world + a&b=c#d');

      expect(
        IosShortcutUrlBuilder.percentEncodeQueryValue('AZaz09-._~'),
        'AZaz09-._~',
      );
      expect(
        IosShortcutUrlBuilder.percentEncodeQueryValue('a b+c&d=e#f'),
        'a%20b%2Bc%26d%3De%23f',
      );
    });

    test('rejects empty name, control chars, and scheme prefixes', () {
      expect(() => IosShortcutUrlBuilder.build(name: '   '), throwsArgumentError);
      expect(() => IosShortcutUrlBuilder.build(name: 'bad\nname'), throwsArgumentError);
      expect(() => IosShortcutUrlBuilder.build(name: 'javascript://x'), throwsArgumentError);
      expect(
        () => IosShortcutUrlBuilder.build(name: 'ok', inputText: 'bad\x00null'),
        throwsArgumentError,
      );
    });
  });

  group('IosCoordinateNormalizer', () {
    test('normalizes portrait and landscape coordinates accurately', () {
      final portrait = IosDeviceDisplayMetrics.fromDeviceInfo(<String, dynamic>{
        'logicalWidth': 390,
        'logicalHeight': 844,
        'scale': 3,
        'orientation': 'portrait',
      });
      final center = IosCoordinateNormalizer.normalizedToLogical(0.5, 0.5, portrait);
      expect(center.x, 195.0);
      expect(center.y, 422.0);

      final fromPx = IosCoordinateNormalizer.physicalToLogical(585, 1266, portrait);
      expect(fromPx.x, 195.0);
      expect(fromPx.y, 422.0);

      final landscape = IosDeviceDisplayMetrics.fromDeviceInfo(<String, dynamic>{
        'logicalWidth': 390,
        'logicalHeight': 844,
        'scale': 3,
        'orientation': 'landscapeLeft',
      });
      final landCenter = IosCoordinateNormalizer.normalizedToLogical(0.5, 0.5, landscape);
      expect(landCenter.x, 422.0);
      expect(landCenter.y, 195.0);
    });
  });
}
