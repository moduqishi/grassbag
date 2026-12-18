import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

class _FakeWebViewController implements wv.WebViewController {
  final List<Uri> loadedUris = <Uri>[];
  final List<({String html, String? baseUrl})> loadedHtml = <({String html, String? baseUrl})>[];
  final List<String> evaluatedScripts = <String>[];
  Future<void> Function(Uri uri)? onLoadRequest;
  Future<Object> Function(String script)? onRunJsReturningResult;

  @override
  Future<void> loadRequest(
    Uri uri, {
    wv.LoadRequestMethod method = wv.LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    dynamic body,
  }) async {
    loadedUris.add(uri);
    final handler = onLoadRequest;
    if (handler != null) {
      await handler(uri);
    }
  }

  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {
    loadedHtml.add((html: html, baseUrl: baseUrl));
  }

  @override
  Future<void> runJavaScript(String javaScript) async {
    evaluatedScripts.add(javaScript);
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    evaluatedScripts.add(javaScript);
    final handler = onRunJsReturningResult;
    if (handler != null) {
      return handler(javaScript);
    }
    return '"ok"';
  }

  @override
  Future<void> setUserAgent(String? userAgent) async {}

  @override
  Future<String?> getTitle() async => 'Fake Title';

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<bool> canGoForward() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ScriptingEngine _createTestEngine() {
  return ScriptingEngine(
    files: const <String, String>{'index.tsx': 'export const ok = true;'},
    entryFile: 'index.tsx',
    hostBindingsBuilder: (_) => const <String, Object?>{},
  );
}

void main() {
  group('GbScriptingWebViewSession security & lifecycle', () {
    test('loadFile returns false and never falls back to file:// when sandbox denies or returns null', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final requestedPaths = <String>[];

      final session = GbScriptingWebViewSession(
        engine: engine,
        readSandboxFile: (path) async {
          requestedPaths.add(path);
          return null;
        },
      );
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      final escaped = await session.loadFile('../../etc/passwd');
      final directFileUri = await session.loadFile('file:///etc/passwd');

      expect(escaped, isFalse);
      expect(directFileUri, isFalse);
      expect(requestedPaths, ['../../etc/passwd', 'file:///etc/passwd']);
      expect(fakeCtrl.loadedUris, isEmpty);
      expect(fakeCtrl.loadedHtml, isEmpty);
      expect(session.url, isNull);
    });

    test('loadFile returns false and never constructs file:// when readSandboxFile is null or throws', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();

      final noReaderSession = GbScriptingWebViewSession(engine: engine);
      noReaderSession.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      expect(await noReaderSession.loadFile('/etc/passwd'), isFalse);
      expect(await noReaderSession.loadFile('index.html'), isFalse);
      expect(fakeCtrl.loadedUris, isEmpty);

      final throwingSession = GbScriptingWebViewSession(
        engine: engine,
        readSandboxFile: (_) async => throw StateError('sandbox violation'),
      );
      throwingSession.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      expect(await throwingSession.loadFile('../secret.txt'), isFalse);
      expect(fakeCtrl.loadedUris, isEmpty);
    });

    test('loadFile loads sandbox HTML without exposing a file:// baseUrl', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();

      final session = GbScriptingWebViewSession(
        engine: engine,
        readSandboxFile: (path) async =>
            path == 'page.html' ? '<html><head><title>Safe Page</title></head><body>Hi</body></html>' : null,
      );
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      final ok = await session.loadFile('page.html');
      expect(ok, isTrue);
      expect(fakeCtrl.loadedUris, isEmpty);
      expect(fakeCtrl.loadedHtml, hasLength(1));
      expect(fakeCtrl.loadedHtml.single.baseUrl, isNull);
      expect(session.baseUrl, isNull);
      expect(session.url, 'about:blank');
      expect(session.title, 'Safe Page');
    });

    test('loadURL rejects file://, content://, and javascript: schemes while allowing safe URLs', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();

      final session = GbScriptingWebViewSession(engine: engine);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      expect(await session.loadURL('file:///etc/passwd'), isFalse);
      expect(await session.loadURL('FILE:///var/mobile/secret'), isFalse);
      expect(await session.loadURL('content://com.android.providers/files/1'), isFalse);
      expect(await session.loadURL('javascript:alert(1)'), isFalse);
      expect(await session.loadURL('data:text/html,<h1>Hi</h1>'), isFalse);
      expect(await session.loadURL('data:application/xhtml+xml,<html/>'), isFalse);
      expect(await session.loadURL('   '), isFalse);
      expect(fakeCtrl.loadedUris, isEmpty);

      expect(await session.loadURL('https://example.com/app'), isTrue);
      expect(await session.loadURL('http://127.0.0.1:8080/demo'), isTrue);
      expect(await session.loadURL('about:blank'), isTrue);
      expect(await session.loadURL('data:text/plain,hello'), isTrue);
      expect(fakeCtrl.loadedUris.map((u) => u.scheme).toList(), ['https', 'http', 'about', 'data']);
    });

    test('loadHTML strips disallowed file:// baseUrl while keeping https:// baseUrl', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();

      final session = GbScriptingWebViewSession(engine: engine);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      expect(await session.loadHTML('<h1>Test</h1>', base: 'file:///etc/passwd'), isTrue);
      expect(session.baseUrl, isNull);
      expect(session.url, 'about:blank');
      expect(fakeCtrl.loadedHtml.last.baseUrl, isNull);

      expect(await session.loadHTML('<h1>Test 2</h1>', base: 'https://example.com/base/'), isTrue);
      expect(session.baseUrl, 'https://example.com/base/');
      expect(session.url, 'https://example.com/base/');
      expect(fakeCtrl.loadedHtml.last.baseUrl, 'https://example.com/base/');
    });

    test('callAsyncJavaScript rejects invalid JS identifier argument names and allows valid ones', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController()
        ..onRunJsReturningResult = (script) async => '{"ok":true}';

      final session = GbScriptingWebViewSession(engine: engine);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      const invalidKeys = <String>[
        'a){alert(1)}//',
        '123abc',
        'foo-bar',
        'foo bar',
        '',
        'a,b',
        'class',
        'return',
        'await',
        'eval',
        'arguments',
        '__proto__',
      ];
      for (final badKey in invalidKeys) {
        await expectLater(
          () => session.callAsyncJavaScript('return 1;', <String, Object?>{badKey: 'x'}),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected callAsyncJavaScript to reject key "$badKey"',
        );
      }
      expect(fakeCtrl.evaluatedScripts, isEmpty);

      final result = await session.callAsyncJavaScript(
        'return [foo, _bar, \$baz, item2];',
        const <String, Object?>{
          'foo': 'hello',
          '_bar': 42,
          r'$baz': true,
          'item2': <String, Object?>{'nested': 1},
        },
      );
      expect(result, {'ok': true});
      expect(fakeCtrl.evaluatedScripts, hasLength(1));
      expect(
        fakeCtrl.evaluatedScripts.single,
        startsWith(r'(async function(foo, _bar, $baz, item2) {'),
      );
    });

    test('JS bridge callAsyncJavaScript rejects malicious arg key via ScriptingEngine', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      const code = '''
export async function probeInjection() {
  const webView = new WebViewController();
  let rejected = false;
  try {
    await webView.callAsyncJavaScript("return 1;", { "a){alert(1)}//": 1 });
  } catch (e) {
    rejected = true;
  }
  const okLoaded = await webView.loadFile("../../etc/passwd");
  return { rejected, okLoaded };
}
''';
      final pkg = GbMiniAppPackage(
        id: 'test-wv-sec',
        name: 'WV Security',
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        initialPage: 'index',
        pages: const {},
        entryFile: 'index.tsx',
        files: const {'index.tsx': code},
      );
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() {
        engine.dispose();
        bridge.dispose();
      });
      await bridge.hydrate();

      final res = await engine.callExport('probeInjection') as Map;
      expect(res['rejected'], isTrue);
      expect(res['okLoaded'], isFalse);
    });

    test('consecutive loadURL / loadHTML calls complete previous load Future with false instead of hanging', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();

      final session = GbScriptingWebViewSession(engine: engine);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      // 1. loadURL -> superseded by loadURL
      await session.loadURL('https://first.example');
      final firstWait = session.waitForLoad(timeout: const Duration(seconds: 30));

      await session.loadURL('https://second.example');
      final firstResult = await firstWait.timeout(const Duration(milliseconds: 500));
      expect(firstResult, isFalse);

      // 2. loadURL -> superseded by loadHTML
      final secondWait = session.waitForLoad(timeout: const Duration(seconds: 30));
      await session.loadHTML('<h1>Third</h1>');
      final secondResult = await secondWait.timeout(const Duration(milliseconds: 500));
      expect(secondResult, isFalse);

      // 3. loadHTML -> superseded by loadHTML
      final thirdWait = session.waitForLoad(timeout: const Duration(seconds: 30));
      await session.loadHTML('<h1>Fourth</h1>');
      final thirdResult = await thirdWait.timeout(const Duration(milliseconds: 500));
      expect(thirdResult, isFalse);

      // 4. Final load completes normally when platform finishes
      final fourthWait = session.waitForLoad(timeout: const Duration(seconds: 30));
      await session.onPlatformPageFinished('about:blank');
      final fourthResult = await fourthWait.timeout(const Duration(milliseconds: 500));
      expect(fourthResult, isTrue);
    });

    test('late failure of a superseded loadURL does not abort the newer load completer', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final firstRequestGate = Completer<void>();
      var callCount = 0;
      final fakeCtrl = _FakeWebViewController()
        ..onLoadRequest = (_) async {
          callCount++;
          if (callCount == 1) {
            await firstRequestGate.future;
            throw StateError('stale navigation failed');
          }
        };

      final session = GbScriptingWebViewSession(engine: engine);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      final firstCall = session.loadURL('https://stale.example');
      final firstWait = session.waitForLoad(timeout: const Duration(seconds: 30));

      // Supersede before the first loadRequest finishes.
      final secondOk = await session.loadURL('https://active.example');
      expect(secondOk, isTrue);
      expect(await firstWait.timeout(const Duration(milliseconds: 500)), isFalse);

      final secondWait = session.waitForLoad(timeout: const Duration(seconds: 30));

      // Now let the first (stale) loadRequest throw.
      firstRequestGate.complete();
      expect(await firstCall, isFalse);
      expect(session.isLoading, isTrue);

      // The active load should still finish cleanly with true.
      await session.onPlatformPageFinished('https://active.example');
      expect(await secondWait.timeout(const Duration(milliseconds: 500)), isTrue);
    });
  });
}
