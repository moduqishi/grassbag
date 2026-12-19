import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/archive_zlib_io.dart';
import 'package:grassbag/ui/common/live_port_preview_sheet.dart';
import 'package:grassbag/ui/common/live_port_proxy_io.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

class _FakeLivePortWebViewController implements WebViewController {
  _FakeLivePortWebViewController({
    this.throwSyncOnRemove = false,
    this.throwAsyncOnRemove = false,
    this.throwSyncOnLoad = false,
    this.throwAsyncOnLoad = false,
  });

  final bool throwSyncOnRemove;
  final bool throwAsyncOnRemove;
  final bool throwSyncOnLoad;
  final bool throwAsyncOnLoad;
  final List<String> removedChannels = <String>[];
  final List<Uri> loadedUris = <Uri>[];

  @override
  Future<void> removeJavaScriptChannel(String javaScriptChannelName) {
    removedChannels.add(javaScriptChannelName);
    if (throwSyncOnRemove) {
      throw StateError('sync remove error');
    }
    if (throwAsyncOnRemove) {
      return Future<void>.error(StateError('async remove error'));
    }
    return Future<void>.value();
  }

  @override
  Future<void> loadRequest(
    Uri uri, {
    LoadRequestMethod method = LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    Uint8List? body,
  }) {
    loadedUris.add(uri);
    if (throwSyncOnLoad) {
      throw StateError('sync load error');
    }
    if (throwAsyncOnLoad) {
      return Future<void>.error(StateError('async load error'));
    }
    return Future<void>.value();
  }

  @override
  Future<void> reload() => Future<void>.value();

  @override
  Future<void> runJavaScript(String javaScript) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Widget _wrapLivePortBody({
  required bool isDark,
  required double width,
  required double height,
  required Widget child,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  return ProviderScope(
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      builder: (context, inner) => GrassBagGlassTierScope(
        tier: GrassBagGlassTier.liquid,
        child: inner ?? const SizedBox.shrink(),
      ),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: width,
            height: height,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: child,
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('sanitizeLivePortProxyLocation', () {
    const proxyPort = 43210;

    test('blocks dangerous schemes, CRLF injection, protocol-relative, and external origins', () {
      expect(sanitizeLivePortProxyLocation(null, proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('   ', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('javascript:alert(1)', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('JAVASCRIPT:alert(1)', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('file:///etc/passwd', proxyPort: proxyPort), isNull);
      expect(
        sanitizeLivePortProxyLocation('data:text/html,<script>alert(1)</script>', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('intent://scan/#Intent;scheme=zxing;end', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('blob:http://127.0.0.1:5173/abc', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('foo\r\nSet-Cookie: a=b', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('/ok\nX-Injected: 1', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('/ok%0d%0aSet-Cookie:a=b', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('/ok\x00evil', proxyPort: proxyPort),
        isNull,
      );
      expect(sanitizeLivePortProxyLocation('//evil.com', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('//evil.com/phish', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('/%2fevil.com', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation(r'/\evil.com', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('/%5cevil.com', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('https://evil.com/login', proxyPort: proxyPort), isNull);
      expect(sanitizeLivePortProxyLocation('http://example.com:5173/', proxyPort: proxyPort), isNull);
      expect(
        sanitizeLivePortProxyLocation('http://127.0.0.1@evil.com:5173/', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('http://user:pass@127.0.0.1:5173/', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation('http://127.0.0.1:5173//evil.com', proxyPort: proxyPort),
        isNull,
      );
      expect(
        sanitizeLivePortProxyLocation(
          'http://127.0.0.1:9999/internal',
          proxyPort: proxyPort,
          targetPort: 5173,
        ),
        isNull,
      );
      expect(sanitizeLivePortProxyLocation('/app/index.html', proxyPort: 0), isNull);
      expect(sanitizeLivePortProxyLocation('/app/index.html', proxyPort: 70000), isNull);
    });

    test('preserves safe relative paths and rewrites loopback target URLs to proxyPort', () {
      expect(
        sanitizeLivePortProxyLocation('/app/index.html', proxyPort: proxyPort),
        '/app/index.html',
      );
      expect(
        sanitizeLivePortProxyLocation('/app/index.html?tab=1&x=2#top', proxyPort: proxyPort),
        '/app/index.html?tab=1&x=2#top',
      );
      expect(
        sanitizeLivePortProxyLocation('./login?next=/home', proxyPort: proxyPort),
        './login?next=/home',
      );
      expect(
        sanitizeLivePortProxyLocation(
          'http://127.0.0.1:5173/app/index.html?tab=1#top',
          proxyPort: proxyPort,
        ),
        'http://127.0.0.1:$proxyPort/app/index.html?tab=1#top',
      );
      expect(
        sanitizeLivePortProxyLocation(
          'http://localhost:5173/dashboard?q=a%20b',
          proxyPort: proxyPort,
          targetPort: 5173,
        ),
        'http://127.0.0.1:$proxyPort/dashboard?q=a%20b',
      );
      expect(
        sanitizeLivePortProxyLocation(
          'http://[::1]:5173',
          proxyPort: proxyPort,
          targetPort: 5173,
        ),
        'http://127.0.0.1:$proxyPort/',
      );
      expect(
        sanitizeLivePortProxyLocation(
          'http://127.0.0.1:$proxyPort/already-rewritten',
          proxyPort: proxyPort,
          targetPort: 5173,
        ),
        'http://127.0.0.1:$proxyPort/already-rewritten',
      );
    });
  });

  group('isAllowedLivePortNavigation', () {
    const proxyPort = 45123;

    test('allows local proxy origin (127.0.0.1 / localhost) and about:blank', () {
      expect(isAllowedLivePortNavigation('http://127.0.0.1:$proxyPort/', proxyPort: proxyPort), isTrue);
      expect(
        isAllowedLivePortNavigation(
          'http://127.0.0.1:$proxyPort/app/index.html?tab=2#section',
          proxyPort: proxyPort,
        ),
        isTrue,
      );
      expect(
        isAllowedLivePortNavigation('http://localhost:$proxyPort/api/health', proxyPort: proxyPort),
        isTrue,
      );
      expect(
        isAllowedLivePortNavigation('http://LOCALHOST:$proxyPort/', proxyPort: proxyPort),
        isTrue,
      );
      expect(isAllowedLivePortNavigation('about:blank', proxyPort: proxyPort), isTrue);
      expect(isAllowedLivePortNavigation('ABOUT:BLANK', proxyPort: proxyPort), isTrue);
    });

    test('blocks different ports, external origins, https, userinfo, and dangerous schemes', () {
      expect(isAllowedLivePortNavigation('http://127.0.0.1:5173/', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('http://localhost:3000/', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('http://127.0.0.1/', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('https://127.0.0.1:$proxyPort/', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('https://evil.com/', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('http://evil.com:$proxyPort/', proxyPort: proxyPort), isFalse);
      expect(
        isAllowedLivePortNavigation('http://127.0.0.1@evil.com:$proxyPort/', proxyPort: proxyPort),
        isFalse,
      );
      expect(
        isAllowedLivePortNavigation('http://user@127.0.0.1:$proxyPort/', proxyPort: proxyPort),
        isFalse,
      );
      expect(isAllowedLivePortNavigation('javascript:alert(1)', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('file:///etc/passwd', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('data:text/html,<h1>hi</h1>', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('intent://open', proxyPort: proxyPort), isFalse);
      expect(
        isAllowedLivePortNavigation('blob:http://127.0.0.1:$proxyPort/uuid', proxyPort: proxyPort),
        isFalse,
      );
      expect(isAllowedLivePortNavigation('about:srcdoc', proxyPort: proxyPort), isFalse);
      expect(isAllowedLivePortNavigation('', proxyPort: proxyPort), isFalse);
      expect(
        isAllowedLivePortNavigation('http://127.0.0.1:$proxyPort/\r\n', proxyPort: proxyPort),
        isFalse,
      );
      expect(isAllowedLivePortNavigation('http://127.0.0.1:0/', proxyPort: 0), isFalse);
    });
  });

  group('archive_zlib_io zip bomb and z_stream cleanup', () {
    test('inflateRawBytes decompresses valid data and safely returns null on overflow or corruption', () {
      final sample = Uint8List.fromList(utf8.encode('hello grassbag live port security ' * 64));
      final compressed = Uint8List.fromList(ZLibEncoder(raw: true).convert(sample));

      final restored = inflateRawBytes(compressed, maxBytes: sample.length);
      expect(restored, isNotNull);
      expect(restored, orderedEquals(sample));

      // Zip bomb: highly compressible 512 KiB payload inflated under a strict 1 KiB cap.
      final bombRaw = Uint8List(512 * 1024);
      final bombCompressed = Uint8List.fromList(ZLibEncoder(raw: true).convert(bombRaw));
      for (var i = 0; i < 40; i++) {
        expect(inflateRawBytes(bombCompressed, maxBytes: 1024), isNull);
      }

      // Corrupt / truncated stream and negative cap return null without throwing.
      expect(inflateRawBytes(Uint8List.fromList([0xFF, 0x00, 0xAB, 0xCD])), isNull);
      expect(inflateRawBytes(compressed, maxBytes: -1), isNull);
    });

    test('gunzipBytes decompresses valid data and safely returns null on overflow or corruption', () {
      final sample = Uint8List.fromList(utf8.encode('gzip payload verification ' * 64));
      final compressed = Uint8List.fromList(GZipCodec().encode(sample));

      final restored = gunzipBytes(compressed, maxBytes: sample.length);
      expect(restored, isNotNull);
      expect(restored, orderedEquals(sample));

      // Zip bomb: 512 KiB of zeros compressed with gzip, capped at 1 KiB.
      final bombRaw = Uint8List(512 * 1024);
      final bombCompressed = Uint8List.fromList(GZipCodec().encode(bombRaw));
      for (var i = 0; i < 40; i++) {
        expect(gunzipBytes(bombCompressed, maxBytes: 1024), isNull);
      }

      // Corrupt / truncated stream and negative cap return null without throwing.
      expect(gunzipBytes(Uint8List.fromList([0x1F, 0x8B, 0x08, 0xFF])), isNull);
      expect(gunzipBytes(compressed, maxBytes: -1), isNull);
    });
  });

  group('startLivePortLoopbackProxy upstream Location sanitization integration', () {
    late HttpServer upstreamBridge;
    late String? nextUpstreamLocation;
    late GbridgeClient client;
    late LivePortLoopbackProxy proxy;
    late HttpClient http;

    setUp(() async {
      nextUpstreamLocation = null;
      upstreamBridge = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstreamBridge.listen((HttpRequest req) async {
        await req.drain<void>();
        req.response.statusCode = HttpStatus.found;
        req.response.headers.contentType = ContentType.text;
        if (nextUpstreamLocation != null) {
          req.response.headers.set('x-gbridge-upstream-location', nextUpstreamLocation!);
        }
        req.response.write('redirecting');
        await req.response.close();
      });

      client = GbridgeClient(
        HostEndpoint.http(
          baseUri: Uri.parse('http://127.0.0.1:${upstreamBridge.port}'),
          token: 'test-token',
        ),
      );

      final started = await startLivePortLoopbackProxy(
        client: client,
        targetPort: 5173,
        inspectorScript: '',
      );
      expect(started, isNotNull);
      proxy = started!;
      http = HttpClient();
    });

    tearDown(() async {
      http.close(force: true);
      await proxy.dispose();
      client.dispose();
      await upstreamBridge.close(force: true);
    });

    Future<Cookie> fetchBootstrapCookie() async {
      final req = await http.getUrl(Uri.parse(proxy.rootUrl));
      req.followRedirects = false;
      final res = await req.close();
      expect(res.statusCode, HttpStatus.found);
      final cookie = res.cookies.firstWhere((c) => c.name == '__gb_lp');
      await res.drain<void>();
      return cookie;
    }

    Future<HttpClientResponse> requestProxiedRedirect(Cookie cookie, String upstreamLocation) async {
      nextUpstreamLocation = upstreamLocation;
      final targetUri = Uri.parse(proxy.rootUrl).replace(path: '/redirect-check');
      final req = await http.getUrl(targetUri);
      req.followRedirects = false;
      req.cookies.add(cookie);
      return req.close();
    }

    test('strips malicious schemes, encoded CRLF, protocol-relative, and cross-port Location headers', () async {
      final cookie = await fetchBootstrapCookie();
      const maliciousLocations = <String>[
        'javascript:alert(1)',
        'file:///etc/passwd',
        'data:text/html,<script>alert(1)</script>',
        'intent://scan/#Intent;scheme=zxing;end',
        'blob:http://127.0.0.1:5173/abc',
        '//evil.com/phish',
        'https://evil.com/steal',
        '/ok%0d%0aSet-Cookie:%20pwn=1',
        'http://127.0.0.1:9999/other-port',
      ];

      for (final badLocation in maliciousLocations) {
        final res = await requestProxiedRedirect(cookie, badLocation);
        expect(res.statusCode, HttpStatus.found);
        expect(
          res.headers.value(HttpHeaders.locationHeader),
          isNull,
          reason: 'Expected proxy to strip malicious Location: $badLocation',
        );
        await res.drain<void>();
      }
    });

    test('forwards safe relative paths and rewrites proxied loopback Location headers', () async {
      final cookie = await fetchBootstrapCookie();
      final proxyPort = Uri.parse(proxy.rootUrl).port;

      final relRes = await requestProxiedRedirect(cookie, '/app/index.html?tab=2');
      expect(relRes.statusCode, HttpStatus.found);
      expect(relRes.headers.value(HttpHeaders.locationHeader), '/app/index.html?tab=2');
      await relRes.drain<void>();

      final loopbackRes = await requestProxiedRedirect(
        cookie,
        'http://127.0.0.1:5173/dashboard?tab=1',
      );
      expect(loopbackRes.statusCode, HttpStatus.found);
      expect(
        loopbackRes.headers.value(HttpHeaders.locationHeader),
        'http://127.0.0.1:$proxyPort/dashboard?tab=1',
      );
      await loopbackRes.drain<void>();

      final localhostRes = await requestProxiedRedirect(
        cookie,
        'http://localhost:5173/settings',
      );
      expect(localhostRes.statusCode, HttpStatus.found);
      expect(
        localhostRes.headers.value(HttpHeaders.locationHeader),
        'http://127.0.0.1:$proxyPort/settings',
      );
      await localhostRes.drain<void>();
    });
  });

  group('LivePortPreviewBody glass UI, responsive toolbar & dispose cleanup', () {
    setUp(() {
      SharedPreferences.setMockInitialValues(const {});
      GrassBagStorage.instance.resetCacheForTest();
    });

    test('releaseLivePortWebViewSafely removes channel, stops WebView, and swallows errors', () async {
      final okCtrl = _FakeLivePortWebViewController();
      releaseLivePortWebViewSafely(okCtrl);
      await Future<void>.delayed(Duration.zero);
      expect(okCtrl.removedChannels, <String>[livePortInspectorChannelName]);
      expect(okCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      final syncErrCtrl = _FakeLivePortWebViewController(
        throwSyncOnRemove: true,
        throwSyncOnLoad: true,
      );
      expect(() => releaseLivePortWebViewSafely(syncErrCtrl), returnsNormally);
      expect(syncErrCtrl.removedChannels, <String>[livePortInspectorChannelName]);
      expect(syncErrCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      final asyncErrCtrl = _FakeLivePortWebViewController(
        throwAsyncOnRemove: true,
        throwAsyncOnLoad: true,
      );
      expect(() => releaseLivePortWebViewSafely(asyncErrCtrl), returnsNormally);
      await Future<void>.delayed(Duration.zero);
      expect(asyncErrCtrl.removedChannels, <String>[livePortInspectorChannelName]);
      expect(asyncErrCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      expect(() => releaseLivePortWebViewSafely(null), returnsNormally);
    });

    testWidgets('dispose unregisters GrassBagInspector channel and stops background WebView', (tester) async {
      final fakeCtrl = _FakeLivePortWebViewController();
      await tester.pumpWidget(
        _wrapLivePortBody(
          isDark: true,
          width: 375,
          height: 680,
          child: LivePortPreviewBody(
            debugSkipInitialScan: true,
            debugInitialScanning: false,
            debugInitialActivePort: 5173,
            debugWebViewController: fakeCtrl,
            debugShowWebViewPlaceholder: true,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(fakeCtrl.removedChannels, <String>[livePortInspectorChannelName]);
      expect(fakeCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);
    });

    testWidgets('375pt narrow screen with refresh button has zero overflow in light and dark mode', (tester) async {
      for (final isDark in [false, true]) {
        final fakeCtrl = _FakeLivePortWebViewController();
        tester.view.physicalSize = const Size(375 * 2, 760 * 2);
        tester.view.devicePixelRatio = 2.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          _wrapLivePortBody(
            isDark: isDark,
            width: 375,
            height: 680,
            child: LivePortPreviewBody(
              debugSkipInitialScan: true,
              debugInitialScanning: false,
              debugInitialActivePort: 5173,
              debugInitialPorts: const [
                {'port': 5173, 'frameworkHint': 'Vite'},
                {'port': 3000, 'frameworkHint': 'Next.js'},
              ],
              debugInitialInspectMode: true,
              debugInitialCapturedErrors: const ['TypeError: cannot read properties of undefined'],
              debugWebViewController: fakeCtrl,
              debugShowWebViewPlaceholder: true,
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('连接'), findsOneWidget);
        expect(find.bySemanticsLabel('刷新预览'), findsOneWidget);
        expect(find.bySemanticsLabel('嗅探活跃端口'), findsOneWidget);
        expect(find.text('点选模式已开启 · 点击元素排查'), findsOneWidget);
      }
    });

    testWidgets('wide screen renders full toolbar labels with zero overflow', (tester) async {
      final fakeCtrl = _FakeLivePortWebViewController();
      tester.view.physicalSize = const Size(720 * 2, 760 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _wrapLivePortBody(
          isDark: false,
          width: 720,
          height: 640,
          child: LivePortPreviewBody(
            debugSkipInitialScan: true,
            debugInitialScanning: false,
            debugInitialActivePort: 5173,
            debugWebViewController: fakeCtrl,
            debugShowWebViewPlaceholder: true,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('连接'), findsOneWidget);
      expect(find.text('嗅探'), findsOneWidget);
      expect(find.text('刷新'), findsOneWidget);
    });

    testWidgets('empty and scanning states use Fresnel glass, frosted icon badge, and activity indicator', (tester) async {
      await tester.pumpWidget(
        _wrapLivePortBody(
          isDark: false,
          width: 375,
          height: 640,
          child: const LivePortPreviewBody(
            debugSkipInitialScan: true,
            debugInitialScanning: false,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('暂未检测到运行中的 Web 服务'), findsOneWidget);
      expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
      expect(find.byType(GrassBagFrostedIconBadge), findsOneWidget);

      await tester.pumpWidget(
        _wrapLivePortBody(
          isDark: true,
          width: 375,
          height: 640,
          child: const LivePortPreviewBody(
            key: ValueKey<String>('scanning'),
            debugSkipInitialScan: true,
            debugInitialScanning: true,
          ),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('正在嗅探活跃开发端口…'), findsOneWidget);
      expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
      expect(find.byType(GrassBagFrostedIconBadge), findsOneWidget);
      expect(find.byType(GrassBagActivityIndicator), findsOneWidget);
    });
  });
}
