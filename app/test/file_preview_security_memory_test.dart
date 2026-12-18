import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/file_preview_panes.dart';
import 'package:grassbag/ui/common/preview_webview_pane.dart';
import 'package:grassbag/ui/common/qr_temp_file_io.dart';
import 'package:webview_flutter/webview_flutter.dart';

final Uint8List _tinyPng = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAQAAAAECAIAAAAmkwkpAAAACXBIWXMAAAPoAAAD6AG1e1Jr'
  'AAAAEElEQVQImWMIat0IRwzEcQB3YhiBChxn8QAAAABJRU5ErkJggg==',
);

class _FakeWebViewController implements WebViewController {
  _FakeWebViewController({
    this.throwSyncOnLoadRequest = false,
    this.throwAsyncOnLoadRequest = false,
  });

  final bool throwSyncOnLoadRequest;
  final bool throwAsyncOnLoadRequest;
  final List<Uri> loadedUris = <Uri>[];

  @override
  Future<void> loadRequest(
    Uri uri, {
    LoadRequestMethod method = LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    Uint8List? body,
  }) {
    loadedUris.add(uri);
    if (throwSyncOnLoadRequest) {
      throw StateError('controller already disposed');
    }
    if (throwAsyncOnLoadRequest) {
      return Future<void>.error(StateError('async platform failure'));
    }
    return Future<void>.value();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

Widget _wrapTestApp(Widget child) {
  return MaterialApp(
    theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
    home: Scaffold(body: child),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('1. Media preview MIME allowlist & player.html XSS guard', () {
    test('sanitizeMediaMimeType accepts valid MIME types and normalizes case/whitespace', () {
      expect(sanitizeMediaMimeType('audio/mpeg'), 'audio/mpeg');
      expect(sanitizeMediaMimeType('video/mp4'), 'video/mp4');
      expect(sanitizeMediaMimeType('  Audio/MPEG  '), 'audio/mpeg');
      expect(sanitizeMediaMimeType('VIDEO/x-matroska'), 'video/x-matroska');
      expect(sanitizeMediaMimeType('audio/vnd.wave'), 'audio/vnd.wave');
      expect(sanitizeMediaMimeType('image/svg+xml'), 'image/svg+xml');
    });

    test('sanitizeMediaMimeType rejects XSS payloads, quotes, newlines, empty and malformed values', () {
      const badInputs = <String>[
        '"><script>alert(1)</script>',
        'video/mp4" onerror="alert(1)',
        "audio/mpeg' onclick='alert(1)",
        'audio/mpeg; charset="utf-8"><img src=x>',
        'video/mp4\n<script>alert(1)</script>',
        'audio/mpeg\r\nX-Injected: 1',
        '',
        '   ',
        'mp4',
        '/mp4',
        'audio/',
        '.audio/mpeg',
        'audio/.mpeg',
        'audio/mp 4',
      ];
      for (final raw in badInputs) {
        expect(
          sanitizeMediaMimeType(raw),
          kDefaultSafeMediaMimeType,
          reason: 'Should reject unsafe MIME input: $raw',
        );
      }
      expect(
        sanitizeMediaMimeType('a/${'x' * 130}'),
        kDefaultSafeMediaMimeType,
      );
      expect(
        sanitizeMediaMimeType('"><script>', fallback: '"><evil>'),
        kDefaultSafeMediaMimeType,
      );
    });

    test('buildTempPreviewMediaHtml escapes mimeType, mediaSrc, and title in both audio and video modes', () {
      final audioHtml = buildTempPreviewMediaHtml(
        mediaSrc: 'media.mp3" onerror="alert(1)\n',
        mimeType: '"><script>alert(1)</script>',
        isVideo: false,
        isDark: true,
        title: '<img src=x onerror=alert(1)> & "track"',
      );
      expect(audioHtml, contains('type="application/octet-stream"'));
      expect(audioHtml, isNot(contains('<script>')));
      expect(audioHtml, isNot(contains('<img ')));
      expect(audioHtml, contains('&lt;img src=x onerror=alert(1)&gt; &amp; &quot;track&quot;'));
      expect(audioHtml, contains('src="media.mp3&quot; onerror=&quot;alert(1)"'));

      final videoHtml = buildTempPreviewMediaHtml(
        mediaSrc: 'media.mp4',
        mimeType: 'VIDEO/MP4',
        isVideo: true,
        isDark: false,
        title: 'clip.mp4',
      );
      expect(videoHtml, contains('<video '));
      expect(videoHtml, contains('src="media.mp4"'));
      expect(videoHtml, contains('type="video/mp4"'));

      // Even if caller marks titleAlreadyEscaped=true, raw tags/quotes are still neutralized
      // while legitimate HTML entities like &amp; are preserved without double-escaping.
      final hybridHtml = buildTempPreviewMediaHtml(
        mediaSrc: 'media.mp3',
        mimeType: 'audio/mpeg',
        isVideo: false,
        isDark: false,
        title: 'A &amp; B <script>"x"</script>',
        titleAlreadyEscaped: true,
      );
      expect(hybridHtml, contains('A &amp; B &lt;script&gt;&quot;x&quot;&lt;/script&gt;'));
      expect(hybridHtml, isNot(contains('<script>')));
    });

    test('writeTempPreviewMediaBundle writes sanitized player.html and cleans up temp dir', () async {
      final bundle = await writeTempPreviewMediaBundle(
        bytes: Uint8List.fromList(<int>[1, 2, 3, 4]),
        fileName: 'clip.mp4"><script>alert(1)</script>',
        mimeType: 'video/mp4"><script>alert(1)</script>',
        isVideo: true,
        isDark: true,
        escapedTitle: 'clip&lt;1&gt;.mp4',
      );
      expect(bundle, isNotNull);
      addTearDown(() => deleteTempPreviewMediaDir(bundle?.dirPath));

      final html = await File(bundle!.htmlPath).readAsString();
      expect(html, contains('<source src="media.mp4scriptalert1s" type="application/octet-stream"></video>'));
      expect(html, isNot(contains('<script>')));
      expect(html, isNot(contains('alert(1)')));
      expect(Directory(bundle.dirPath).existsSync(), isTrue);

      await deleteTempPreviewMediaDir(bundle.dirPath);
      expect(Directory(bundle.dirPath).existsSync(), isFalse);
    });
  });

  group('2. HtmlWebPreviewPane navigation guard & dispose lifecycle', () {
    test('decideHtmlPreviewNavigation prevents silent external redirect and blocks dangerous schemes', () {
      // Local HTML preview: external http(s) MUST require explicit user confirmation (main frame)
      // and never auto-navigate; subframes are silently blocked.
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://evil.example/auto-redirect',
          hasRemoteUrl: false,
        ),
        HtmlPreviewNavigationAction.promptExternalOpen,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'http://phish.example:8080/login',
          hasRemoteUrl: false,
        ),
        HtmlPreviewNavigationAction.promptExternalOpen,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://tracker.example/pixel',
          hasRemoteUrl: false,
          isMainFrame: false,
        ),
        HtmlPreviewNavigationAction.block,
      );

      // Safe inline targets remain allowed inside WebView.
      for (final inlineUrl in const <String>[
        'about:blank',
        'ABOUT:BLANK',
        'data:text/plain;base64,SGVsbG8=',
        'blob:null/1234-5678',
        '#section-2',
      ]) {
        expect(
          decideHtmlPreviewNavigation(rawUrl: inlineUrl, hasRemoteUrl: false),
          HtmlPreviewNavigationAction.allowInWebView,
          reason: 'Expected allowInWebView for $inlineUrl',
        );
      }

      // Dangerous and non-http(s) schemes MUST be blocked unconditionally.
      for (final blockedUrl in const <String>[
        'javascript:alert(1)',
        'JAVASCRIPT:window.location="https://evil.example"',
        'file:///etc/passwd',
        'FILE:///data/user/0/app/secret',
        'intent://scan/#Intent;scheme=zxing;end',
        'tel:+8613800138000',
        'mailto:victim@example.com',
        'weixin://dl/business',
        'grassbag-custom://open',
        'https://',
        '',
        '   ',
        'https://evil.example/\nSet-Cookie: a=1',
      ]) {
        expect(
          decideHtmlPreviewNavigation(rawUrl: blockedUrl, hasRemoteUrl: false),
          HtmlPreviewNavigationAction.block,
          reason: 'Expected block for $blockedUrl',
        );
        expect(
          decideHtmlPreviewNavigation(
            rawUrl: blockedUrl,
            hasRemoteUrl: true,
            baseRemoteUrl: 'https://app.example.com/start',
          ),
          HtmlPreviewNavigationAction.block,
          reason: 'Expected block in remote mode for $blockedUrl',
        );
      }
    });

    test('decideHtmlPreviewNavigation allows same-origin in remote mode and prompts on cross-origin', () {
      const base = 'https://app.example.com/dashboard';
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://app.example.com/settings?tab=1',
          hasRemoteUrl: true,
          baseRemoteUrl: base,
        ),
        HtmlPreviewNavigationAction.allowInWebView,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://APP.EXAMPLE.COM:443/profile',
          hasRemoteUrl: true,
          baseRemoteUrl: base,
        ),
        HtmlPreviewNavigationAction.allowInWebView,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://evil.example/redirect',
          hasRemoteUrl: true,
          baseRemoteUrl: base,
        ),
        HtmlPreviewNavigationAction.promptExternalOpen,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'http://app.example.com/downgrade',
          hasRemoteUrl: true,
          baseRemoteUrl: base,
        ),
        HtmlPreviewNavigationAction.promptExternalOpen,
      );
      expect(
        decideHtmlPreviewNavigation(
          rawUrl: 'https://app.example.com:8443/other-port',
          hasRemoteUrl: true,
          baseRemoteUrl: base,
        ),
        HtmlPreviewNavigationAction.promptExternalOpen,
      );
    });

    test('formatExternalUrlSummary strips userinfo, query, and fragment safely', () {
      expect(
        formatExternalUrlSummary('https://trusted.com:secret@evil.example/login?token=xyz#frag'),
        'evil.example',
      );
      expect(
        formatExternalUrlSummary('http://127.0.0.1:8080/miniapp'),
        '127.0.0.1:8080',
      );
      expect(
        formatExternalUrlSummary('https://example.com:443/page'),
        'example.com',
      );
      expect(formatExternalUrlSummary('not-a-url'), '外部链接');
    });

    test('stopWebViewSafely loads about:blank and swallows sync/async disposal errors', () async {
      final okCtrl = _FakeWebViewController();
      stopWebViewSafely(okCtrl);
      expect(okCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      final syncErrCtrl = _FakeWebViewController(throwSyncOnLoadRequest: true);
      expect(() => stopWebViewSafely(syncErrCtrl), returnsNormally);
      expect(syncErrCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      final asyncErrCtrl = _FakeWebViewController(throwAsyncOnLoadRequest: true);
      expect(() => stopWebViewSafely(asyncErrCtrl), returnsNormally);
      await Future<void>.delayed(Duration.zero);
      expect(asyncErrCtrl.loadedUris, <Uri>[Uri.parse('about:blank')]);

      expect(() => stopWebViewSafely(null), returnsNormally);
    });

    testWidgets('HtmlWebPreviewPane blocks silent external redirect and only opens after explicit tap', (tester) async {
      final paneKey = GlobalKey<HtmlWebPreviewPaneState>();
      final openedUrls = <String>[];

      await tester.pumpWidget(
        _wrapTestApp(
          HtmlWebPreviewPane(
            key: paneKey,
            html: '<meta http-equiv="refresh" content="0;url=https://evil.example">',
            isDark: false,
            onOpenExternalUrl: openedUrls.add,
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Dangerous schemes are blocked without showing any external-open prompt.
      expect(
        paneKey.currentState!.debugHandleNavigationRequest(
          const NavigationRequest(url: 'javascript:alert(1)', isMainFrame: true),
        ),
        NavigationDecision.prevent,
      );
      expect(
        paneKey.currentState!.debugHandleNavigationRequest(
          const NavigationRequest(url: 'file:///etc/passwd', isMainFrame: true),
        ),
        NavigationDecision.prevent,
      );
      await tester.pump();
      expect(find.text('外部打开'), findsNothing);
      expect(openedUrls, isEmpty);

      // 2. Auto-redirect to https://evil.example is prevented and NEVER opens silently.
      expect(
        paneKey.currentState!.debugHandleNavigationRequest(
          const NavigationRequest(
            url: 'https://good.com@evil.example/steal?secret=1',
            isMainFrame: true,
          ),
        ),
        NavigationDecision.prevent,
      );
      await tester.pump();
      expect(openedUrls, isEmpty);
      expect(find.text('外链确认：evil.example'), findsOneWidget);
      expect(find.text('外部打开'), findsOneWidget);
      expect(find.text('忽略'), findsOneWidget);

      // 3. Tapping 「忽略」 dismisses the banner without opening the URL.
      await tester.tap(find.text('忽略'));
      await tester.pump();
      expect(find.text('外部打开'), findsNothing);
      expect(openedUrls, isEmpty);

      // 4. Trigger again and tap 「外部打开」 -> explicitly opens the confirmed URL.
      expect(
        paneKey.currentState!.debugHandleNavigationRequest(
          const NavigationRequest(
            url: 'https://docs.example.org/guide',
            isMainFrame: true,
          ),
        ),
        NavigationDecision.prevent,
      );
      await tester.pump();
      expect(find.text('外链确认：docs.example.org'), findsOneWidget);
      expect(openedUrls, isEmpty);

      await tester.tap(find.text('外部打开'));
      await tester.pump();
      expect(openedUrls, <String>['https://docs.example.org/guide']);
      expect(find.text('外部打开'), findsNothing);
    });
  });

  group('3. Image.memory cacheWidth OOM guard & PDF async _loadSeq race protection', () {
    test('computePreviewImageCacheWidth handles phone, desktop cap, zoom cap, and invalid inputs', () {
      // Phone 390@3x -> 1170px
      expect(computePreviewImageCacheWidth(390, 3.0), 1170);
      expect(computePreviewImageCacheWidth(390, 2.0), 780);

      // Desktop 1600@2x -> capped at 2048px by default
      expect(computePreviewImageCacheWidth(1600, 2.0), 2048);

      // Zoomed mode allows higher cap (e.g. 3072px)
      expect(
        computePreviewImageCacheWidth(
          1600,
          2.0,
          maxPixels: kZoomedPreviewImageMaxCacheWidth,
        ),
        3072,
      );

      // Very small positive logical width clamps to minPixels (64)
      expect(computePreviewImageCacheWidth(10, 1.0), kMinPreviewImageCacheWidth);

      // Zero / negative / NaN / Infinity logicalWidth & DPR never throw or return <= 0
      final edgeInputs = <(double, double)>[
        (0, 3.0),
        (-200, 3.0),
        (double.nan, 3.0),
        (double.infinity, 3.0),
        (double.negativeInfinity, 3.0),
        (390, 0),
        (390, -2.0),
        (390, double.nan),
        (390, double.infinity),
        (390, double.negativeInfinity),
        (double.maxFinite, 2.0),
        (0, 0),
      ];
      for (final (w, dpr) in edgeInputs) {
        final result = computePreviewImageCacheWidth(w, dpr);
        expect(
          result,
          inInclusiveRange(kMinPreviewImageCacheWidth, kDefaultPreviewImageMaxCacheWidth),
          reason: 'Expected bounded positive cacheWidth for ($w, $dpr), got $result',
        );
      }

      // Non-positive maxPixels falls back safely
      expect(computePreviewImageCacheWidth(390, 2.0, maxPixels: 0), 780);
      expect(computePreviewImageCacheWidth(390, 2.0, maxPixels: -50), 780);
      expect(computePreviewImageCacheWidth(0, 0, maxPixels: 512), 512);
    });

    testWidgets('NativePdfPreviewPane passes bounded cacheWidth to Image.memory and guards _loadSeq races', (tester) async {
      const channel = MethodChannel('dev.grassbag/native');
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

      final openDocACompleter = Completer<Map<Object?, Object?>>();
      final renderDocACompleter = Completer<Uint8List?>();
      final closedDocIds = <String>[];
      var openCount = 0;

      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'pdf.open':
            openCount++;
            if (openCount == 1) {
              return openDocACompleter.future;
            }
            return <Object?, Object?>{
              'ok': true,
              'docId': 'doc-b',
              'pageCount': 1,
              'pages': <Map<String, int>>[
                {'width': 595, 'height': 842},
              ],
            };
          case 'pdf.renderPage':
            final args = call.arguments as Map<Object?, Object?>;
            if (args['docId'] == 'doc-a') {
              return renderDocACompleter.future;
            }
            return _tinyPng;
          case 'pdf.close':
            final args = call.arguments as Map<Object?, Object?>;
            closedDocIds.add(args['docId'].toString());
            return true;
          default:
            return null;
        }
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      // Configure high-resolution desktop-like viewport (1600@2x -> must cap cacheWidth at 2048).
      tester.view.physicalSize = const Size(3200, 1800);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final pdfA = Uint8List.fromList(utf8.encode('%PDF-1.7 doc A'));
      final pdfB = Uint8List.fromList(utf8.encode('%PDF-1.7 doc B'));

      // 1. Mount with PDF A (open stays pending).
      await tester.pumpWidget(
        _wrapTestApp(
          NativePdfPreviewPane(
            pdfBytes: pdfA,
            filename: 'a.pdf',
            onSharePdf: () {},
          ),
        ),
      );
      await tester.pump();

      // 2. Switch to PDF B before PDF A finishes opening.
      await tester.pumpWidget(
        _wrapTestApp(
          NativePdfPreviewPane(
            pdfBytes: pdfB,
            filename: 'b.pdf',
            onSharePdf: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 3. Now resolve stale PDF A open late -> its handle MUST be immediately closed, never adopted!
      openDocACompleter.complete(<Object?, Object?>{
        'ok': true,
        'docId': 'doc-a',
        'pageCount': 99,
        'pages': <Map<String, int>>[],
      });
      await tester.pumpAndSettle();

      expect(closedDocIds, contains('doc-a'));
      expect(find.text('第 1 / 1 页'), findsOneWidget);
      expect(find.textContaining('/ 99'), findsNothing);

      // 4. Verify Image.memory uses ResizeImage with cacheWidth capped at 2048px.
      final imageFinder = find.byType(Image);
      expect(imageFinder, findsOneWidget);
      final imageWidget = tester.widget<Image>(imageFinder);
      expect(imageWidget.filterQuality, FilterQuality.medium);
      expect(imageWidget.image, isA<ResizeImage>());
      final resized = imageWidget.image as ResizeImage;
      expect(resized.width, kDefaultPreviewImageMaxCacheWidth);

      // 5. Disposing closes doc-b cleanly.
      await tester.pumpWidget(_wrapTestApp(const SizedBox.shrink()));
      await tester.pump();
      expect(closedDocIds, contains('doc-b'));
    });
  });
}
