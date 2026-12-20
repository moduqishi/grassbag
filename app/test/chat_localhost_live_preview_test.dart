import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/live_port_preview_sheet.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

class _FakeWebViewController implements WebViewController {
  @override
  Future<void> removeJavaScriptChannel(String name) => Future<void>.value();

  @override
  Future<void> loadRequest(
    Uri uri, {
    LoadRequestMethod method = LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    Uint8List? body,
  }) =>
      Future<void>.value();

  @override
  Future<void> reload() => Future<void>.value();

  @override
  Future<void> runJavaScript(String js) => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

bool _triggerTapOnSpanContaining(WidgetTester tester, String needle) {
  final richTexts = tester.widgetList<RichText>(find.byType(RichText));
  for (final rt in richTexts) {
    var triggered = false;
    rt.text.visitChildren((InlineSpan span) {
      if (triggered) return false;
      if (span is TextSpan) {
        final text = span.text ?? '';
        final rec = span.recognizer;
        if (text.contains(needle) && rec is TapGestureRecognizer && rec.onTap != null) {
          rec.onTap!();
          triggered = true;
          return false;
        }
      }
      return true;
    });
    if (triggered) return true;
  }
  return false;
}

Widget _wrapTurnApp({
  required ProviderContainer container,
  required Widget child,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      home: GrassBagGlassTierScope(
        tier: GrassBagGlassTier.liquid,
        child: Scaffold(
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(14),
            child: child,
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    GrassBagStorage.instance.resetCacheForTest();
    clearTurnProcessCaches(includeMarkdownCaches: true);
  });

  group('parseLocalDevServerUrl', () {
    test('extracts port and path/query/fragment for localhost, 127.0.0.1, 0.0.0.0, and [::1]', () {
      final t1 = parseLocalDevServerUrl('http://localhost:3000/dashboard?tab=1');
      expect(t1, isNotNull);
      expect(t1!.port, 3000);
      expect(t1.initialPath, '/dashboard?tab=1');
      expect(t1.originalUrl, 'http://localhost:3000/dashboard?tab=1');

      final t2 = parseLocalDevServerUrl('https://127.0.0.1:5173/app?mode=dev#hero');
      expect(t2, isNotNull);
      expect(t2!.port, 5173);
      expect(t2.initialPath, '/app?mode=dev#hero');

      final t3 = parseLocalDevServerUrl('http://0.0.0.0:8000');
      expect(t3, isNotNull);
      expect(t3!.port, 8000);
      expect(t3.initialPath, '/');

      final t4 = parseLocalDevServerUrl('http://[::1]:4200/settings?lang=zh');
      expect(t4, isNotNull);
      expect(t4!.port, 4200);
      expect(t4.initialPath, '/settings?lang=zh');

      final t5 = parseLocalDevServerUrl('HTTP://LOCALHOST:8080/health');
      expect(t5, isNotNull);
      expect(t5!.port, 8080);
      expect(t5.initialPath, '/health');

      expect(parseLocalDevServerUrl('http://localhost:1/')?.port, 1);
      expect(parseLocalDevServerUrl('http://localhost:80/api')?.port, 80);
      expect(parseLocalDevServerUrl('http://localhost:65535/end')?.port, 65535);
    });

    test('returns null for external hosts, invalid/missing ports, userinfo, and unsafe schemes', () {
      expect(parseLocalDevServerUrl('https://example.com:3000/dashboard'), isNull);
      expect(parseLocalDevServerUrl('http://localhost.evil.com:3000/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost/dashboard'), isNull);
      expect(parseLocalDevServerUrl('http://127.0.0.1/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost:0/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost:65536/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost:99999/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost:-1/'), isNull);
      expect(parseLocalDevServerUrl('http://localhost@evil.com:3000/'), isNull);
      expect(parseLocalDevServerUrl('http://user:pass@localhost:3000/'), isNull);
      expect(parseLocalDevServerUrl('ws://localhost:3000/hmr'), isNull);
      expect(parseLocalDevServerUrl('javascript:alert(1)'), isNull);
      expect(parseLocalDevServerUrl('file:///etc/passwd'), isNull);
      expect(parseLocalDevServerUrl('http://localhost:3000/\r\nX-Inject: 1'), isNull);
      expect(parseLocalDevServerUrl(''), isNull);
    });

    test('sanitizes unsafe path segments inside local URLs down to root /', () {
      final traversal = parseLocalDevServerUrl('http://localhost:3000/../etc/passwd');
      expect(traversal, isNotNull);
      expect(traversal!.port, 3000);
      expect(traversal.initialPath, '/');

      final protoRel = parseLocalDevServerUrl('http://localhost:3000//evil.com');
      expect(protoRel, isNotNull);
      expect(protoRel!.initialPath, '/');
    });
  });

  group('sanitizeLivePortInitialPath and buildLivePortBootstrapUri', () {
    test('preserves safe sub-routes, query parameters, and hash fragments', () {
      expect(sanitizeLivePortInitialPath('/'), '/');
      expect(sanitizeLivePortInitialPath('/dashboard?tab=1'), '/dashboard?tab=1');
      expect(
        sanitizeLivePortInitialPath('/a/b/c?x=1&y=hello%20world#section-2'),
        '/a/b/c?x=1&y=hello%20world#section-2',
      );
    });

    test('blocks protocol, CRLF, backslash, and path-traversal injections', () {
      expect(sanitizeLivePortInitialPath(null), '/');
      expect(sanitizeLivePortInitialPath(''), '/');
      expect(sanitizeLivePortInitialPath('   '), '/');
      expect(sanitizeLivePortInitialPath('dashboard?tab=1'), '/');
      expect(sanitizeLivePortInitialPath('http://evil.com/dashboard'), '/');
      expect(sanitizeLivePortInitialPath('javascript:alert(1)'), '/');
      expect(sanitizeLivePortInitialPath('//evil.com/phish'), '/');
      expect(sanitizeLivePortInitialPath('/%2fevil.com'), '/');
      expect(sanitizeLivePortInitialPath(r'/\evil.com'), '/');
      expect(sanitizeLivePortInitialPath('/%5cevil.com'), '/');
      expect(sanitizeLivePortInitialPath('/../etc/passwd'), '/');
      expect(sanitizeLivePortInitialPath('/foo/../bar'), '/');
      expect(sanitizeLivePortInitialPath('/%2e%2e/secret'), '/');
      expect(sanitizeLivePortInitialPath('/ok\r\nX-Injected: 1'), '/');
      expect(sanitizeLivePortInitialPath('/ok%0d%0aSet-Cookie:a=b'), '/');
      expect(sanitizeLivePortInitialPath('/ok\x00evil'), '/');
    });

    test('buildLivePortBootstrapUri appends sanitized initialPath to proxy rootUrl', () {
      const rootUrl = 'http://127.0.0.1:43210/__gb_auth_secret123';
      expect(
        buildLivePortBootstrapUri(rootUrl).toString(),
        rootUrl,
      );
      expect(
        buildLivePortBootstrapUri(rootUrl, initialPath: '/dashboard?tab=1#top').toString(),
        'http://127.0.0.1:43210/__gb_auth_secret123/dashboard?tab=1#top',
      );
      expect(
        buildLivePortBootstrapUri(rootUrl, initialPath: '//evil.com/phish').toString(),
        rootUrl,
      );
      expect(
        buildLivePortBootstrapUri(rootUrl, initialPath: '/ok\r\nBad: 1').toString(),
        rootUrl,
      );
    });
  });

  group('extractLocalDevServerTargets', () {
    test('detects dev server URLs from ANSI-colored logs and deduplicates by port', () {
      const sampleLog = '''
\x1B[32mVITE v5.4.0\x1B[0m  ready in 210 ms

  \x1B[32m➜\x1B[0m  Local:   \x1B[36mhttp://localhost:5173/dashboard?tab=1\x1B[0m
  \x1B[32m➜\x1B[0m  Mirror:  http://127.0.0.1:5173/other
  INFO: Uvicorn running on http://0.0.0.0:8000 (Press CTRL+C to quit)
  IPv6 ready at (http://[::1]:4200/app).
  Docs: https://vitejs.dev/guide/ and invalid http://localhost:99999/bad
''';
      final targets = extractLocalDevServerTargets(sampleLog);
      expect(targets.length, 3);
      expect(targets[0].port, 5173);
      expect(targets[0].initialPath, '/dashboard?tab=1');
      expect(targets[1].port, 8000);
      expect(targets[1].initialPath, '/');
      expect(targets[2].port, 4200);
      expect(targets[2].initialPath, '/app');
    });
  });

  group('Chat links and command execution card widget integration', () {
    testWidgets('tapping localhost markdown link opens LivePortPreviewSheet with port and path', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      const turn = NormalizedTurn(
        turnId: 'local-link-md',
        status: 'completed',
        assistantText: '服务已启动，点击 [打开控制台](http://localhost:3000/dashboard?tab=1) 查看效果。',
      );

      await tester.pumpWidget(
        _wrapTurnApp(
          container: container,
          child: TurnView(
            turn: turn,
            isLastTurn: false,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
        ),
      );
      await tester.pump();

      expect(_triggerTapOnSpanContaining(tester, '打开控制台'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final bodyFinder = find.byType(LivePortPreviewBody);
      expect(bodyFinder, findsOneWidget);
      final body = tester.widget<LivePortPreviewBody>(bodyFinder);
      expect(body.initialPort, 3000);
      expect(body.initialPath, '/dashboard?tab=1');
      expect(body.externalUrl, 'http://localhost:3000/dashboard?tab=1');
      expect(find.text('Web 端口预览'), findsOneWidget);
    });

    testWidgets('tapping bare 127.0.0.1 autolink opens LivePortPreviewSheet while external domain does not', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      const turn = NormalizedTurn(
        turnId: 'local-link-bare',
        status: 'completed',
        assistantText: '本地地址 http://127.0.0.1:5173/preview?theme=dark 外部文档 https://example.com:3000/docs',
      );

      await tester.pumpWidget(
        _wrapTurnApp(
          container: container,
          child: TurnView(
            turn: turn,
            isLastTurn: false,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
        ),
      );
      await tester.pump();

      // External domain should NOT open LivePortPreviewBody.
      expect(_triggerTapOnSpanContaining(tester, 'https://example.com:3000/docs'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(LivePortPreviewBody), findsNothing);

      // Bare local dev server URL opens LivePortPreviewBody with exact port & path.
      expect(_triggerTapOnSpanContaining(tester, 'http://127.0.0.1:5173/preview?theme=dark'), isTrue);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final bodyFinder = find.byType(LivePortPreviewBody);
      expect(bodyFinder, findsOneWidget);
      final body = tester.widget<LivePortPreviewBody>(bodyFinder);
      expect(body.initialPort, 5173);
      expect(body.initialPath, '/preview?theme=dark');
    });

    testWidgets('command execution card shows quick preview button for detected dev server and opens LivePortPreviewSheet', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      const turn = NormalizedTurn(
        turnId: 'cmd-dev-server',
        status: 'completed',
        steps: [
          ToolStep(
            callId: 'call-vite-1',
            name: 'bash',
            title: 'npm run dev',
            status: 'ok',
            summary: 'VITE v5.4.0 ready in 180 ms\n➜  Local:   http://localhost:5173/app?mode=dev',
            durationMs: 420,
          ),
        ],
        assistantText: '开发服务器已启动。',
      );

      final ctrl = container.read(appProvider.notifier);
      ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
      ctrl.toggleStepExpanded('call-vite-1');

      await tester.pumpWidget(
        _wrapTurnApp(
          container: container,
          child: TurnView(
            turn: turn,
            isLastTurn: false,
            onOpenTerminal: () {},
            onOpenHostSettings: () {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      final previewBtn = find.byKey(const ValueKey('tool-live-preview-call-vite-1-5173'));
      expect(previewBtn, findsOneWidget);
      expect(find.text('预览 :5173'), findsOneWidget);

      await tester.tap(previewBtn);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final bodyFinder = find.byType(LivePortPreviewBody);
      expect(bodyFinder, findsOneWidget);
      final body = tester.widget<LivePortPreviewBody>(bodyFinder);
      expect(body.initialPort, 5173);
      expect(body.initialPath, '/app?mode=dev');
    });

    testWidgets('LivePortPreviewBody shows external browser action and preserves initialPath on narrow 375pt screen', (tester) async {
      tester.view.physicalSize = const Size(375 * 2, 760 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final fakeCtrl = _FakeWebViewController();

      await tester.pumpWidget(
        _wrapTurnApp(
          container: container,
          child: SizedBox(
            width: 347,
            height: 640,
            child: LivePortPreviewBody(
              initialPort: 3000,
              initialPath: '/dashboard?tab=1',
              externalUrl: 'http://localhost:3000/dashboard?tab=1',
              debugSkipInitialScan: true,
              debugInitialScanning: false,
              debugInitialActivePort: 3000,
              debugInitialCapturedErrors: const ['Error: boom'],
              debugWebViewController: fakeCtrl,
              debugShowWebViewPlaceholder: true,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('http://127.0.0.1:3000/dashboard?tab=1'), findsOneWidget);
      expect(find.byKey(const ValueKey('live-port-external-open-action')), findsOneWidget);
      expect(find.bySemanticsLabel('用外部浏览器打开'), findsOneWidget);
    });
  });
}
