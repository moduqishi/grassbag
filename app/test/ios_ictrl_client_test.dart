import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/ios_ictrl_client.dart';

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
