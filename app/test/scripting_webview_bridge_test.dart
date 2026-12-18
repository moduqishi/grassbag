import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

class _FakeNavigationDelegate implements wv.NavigationDelegate {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWebViewController implements wv.WebViewController {
  final List<Uri> loadedUris = <Uri>[];
  final List<({String html, String? baseUrl})> loadedHtml = <({String html, String? baseUrl})>[];
  final List<String> evaluatedScripts = <String>[];
  final List<wv.JavaScriptMode> javaScriptModes = <wv.JavaScriptMode>[];
  final List<String> addedChannels = <String>[];
  final List<String> removedChannels = <String>[];
  final List<wv.NavigationDelegate> navigationDelegates = <wv.NavigationDelegate>[];
  Future<void> Function(Uri uri)? onLoadRequest;
  Future<Object> Function(String script)? onRunJsReturningResult;
  Future<void> Function(String script)? onRunJs;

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
    final handler = onRunJs;
    if (handler != null) {
      await handler(javaScript);
    }
    evaluatedScripts.add(javaScript);
  }

  @override
  Future<void> setJavaScriptMode(wv.JavaScriptMode javaScriptMode) async {
    javaScriptModes.add(javaScriptMode);
  }

  @override
  Future<void> addJavaScriptChannel(
    String name, {
    required void Function(wv.JavaScriptMessage) onMessageReceived,
  }) async {
    addedChannels.add(name);
  }

  @override
  Future<void> removeJavaScriptChannel(String javaScriptChannelName) async {
    removedChannels.add(javaScriptChannelName);
  }

  @override
  Future<void> setNavigationDelegate(wv.NavigationDelegate delegate) async {
    navigationDelegates.add(delegate);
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
      expect(await session.loadURL('http://example.com:8080/demo'), isTrue);
      expect(await session.loadURL('http://127.0.0.1:8080/demo'), isFalse);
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

    test('bridge injection is restricted to trusted origins and blocks cross-origin pages', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final session = GbScriptingWebViewSession(
        engine: engine,
        allowedBridgeOrigins: const <String>['https://partner.example/path'],
      );
      addTearDown(session.dispose);
      session.scriptMessageHandlers['ping'] = ScriptingHostFunction.sync((_) => 'pong');
      session.userScripts['us_1'] = <String, Object?>{'source': 'window.__bootCount++;'};
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      // 1. loadHTML baseUrl is trusted; navigating cross-origin is NOT.
      await session.loadHTML('<h1>Home</h1>', base: 'https://trusted.example/index.html');
      await session.onPlatformPageStarted('https://trusted.example/index.html');
      expect(fakeCtrl.evaluatedScripts, hasLength(1));

      await session.onPlatformPageStarted('https://evil.example/phish');
      await session.onPlatformPageFinished('https://evil.example/phish');
      expect(fakeCtrl.evaluatedScripts, hasLength(1));

      // Dynamic handler/userScript registration must not inject into untrusted current page.
      final jsObj = session.toJsObject();
      final addHandler = jsObj['addScriptMessageHandler'] as ScriptingCallable;
      final addUserScript = jsObj['addUserScript'] as ScriptingCallable;
      await engine.invokeCallback(addHandler, ['extra', ScriptingHostFunction.sync((_) => null)]);
      await engine.invokeCallback(addUserScript, ['window.__injectedOnEvil = true;']);
      expect(fakeCtrl.evaluatedScripts, hasLength(1));

      // 2. Explicitly allowed origin and about:blank are trusted.
      await session.onPlatformPageStarted('https://partner.example/widget');
      expect(fakeCtrl.evaluatedScripts, hasLength(2));

      await session.onPlatformPageStarted('about:blank');
      expect(fakeCtrl.evaluatedScripts, hasLength(3));
    });

    test('bridge bootstrap deduplicates injection per navigation and avoids duplicate userScript execution', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      session.userScripts['us_1'] = <String, Object?>{'source': 'window.__once = (window.__once || 0) + 1;'};
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      await session.loadURL('https://app.example/page1');
      await session.onPlatformPageStarted('https://app.example/page1');
      await session.onPlatformPageFinished('https://app.example/page1');
      expect(fakeCtrl.evaluatedScripts, hasLength(1));
      expect(fakeCtrl.evaluatedScripts.single, contains('__gbWvUserScriptsInjected'));
      expect(fakeCtrl.evaluatedScripts.single, contains('window.__once'));

      // Adding a handler on the same trusted page must not re-run userScriptBodies.
      final jsObj = session.toJsObject();
      final addHandler = jsObj['addScriptMessageHandler'] as ScriptingCallable;
      await engine.invokeCallback(addHandler, ['onReady', ScriptingHostFunction.sync((_) => 'ok')]);
      expect(fakeCtrl.evaluatedScripts, hasLength(2));
      expect(fakeCtrl.evaluatedScripts.last, contains('onReady'));
      expect(fakeCtrl.evaluatedScripts.last, isNot(contains('window.__once')));

      // A new same-origin navigation injects once again.
      await session.onPlatformPageStarted('https://app.example/page2');
      await session.onPlatformPageFinished('https://app.example/page2');
      expect(fakeCtrl.evaluatedScripts, hasLength(3));
      expect(fakeCtrl.evaluatedScripts.last, contains('window.__once'));

      // onPlatformPageFinished without onPlatformPageStarted injects once.
      await session.loadURL('https://app.example/page3');
      await session.onPlatformPageFinished('https://app.example/page3');
      expect(fakeCtrl.evaluatedScripts, hasLength(4));
      await session.onPlatformPageFinished('https://app.example/page3');
      expect(fakeCtrl.evaluatedScripts, hasLength(4));
    });

    test('rejects invalid and prototype-polluting script message handler names', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      session.attachPlatformController(fakeCtrl);
      await session.loadHTML('<h1>Test</h1>');
      final jsObj = session.toJsObject();
      final addHandler = jsObj['addScriptMessageHandler'] as ScriptingCallable;
      final dummy = ScriptingHostFunction.sync((_) => 'bad');

      for (final badName in const <String>[
        '__proto__',
        'constructor',
        'prototype',
        'foo-bar',
        '123bad',
        'eval',
        'a.b',
      ]) {
        expect(GbScriptingWebViewSession.isValidJsIdentifier(badName), isFalse);
        await expectLater(
          () => addHandler.callAsync([badName, dummy]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected addScriptMessageHandler to reject "$badName"',
        );
        expect(session.scriptMessageHandlers.containsKey(badName), isFalse);
      }

      // Even if someone mutates the map directly in Dart, bootstrap JS filters them out.
      session.scriptMessageHandlers['__proto__'] = dummy;
      session.scriptMessageHandlers['constructor'] = dummy;
      session.scriptMessageHandlers['prototype'] = dummy;
      session.scriptMessageHandlers['safeHandler'] = ScriptingHostFunction.sync((_) => 'ok');
      await session.onPlatformPageStarted('about:blank');
      final injected = fakeCtrl.evaluatedScripts.single;
      expect(injected, contains('var names = ["safeHandler"];'));
      expect(injected, contains('Object.defineProperty'));

      // Incoming bridge calls with prototype-polluting handler names are rejected.
      fakeCtrl.evaluatedScripts.clear();
      var called = false;
      session.scriptMessageHandlers['__proto__'] = ScriptingHostFunction.sync((_) {
        called = true;
        return 'pwned';
      });
      await session.handleIncomingBridgeJson(
        jsonEncode({'name': '__proto__', 'callId': 'c_bad', 'payload': null}),
      );
      expect(called, isFalse);
      expect(fakeCtrl.evaluatedScripts.single, contains('"c_bad", false'));
    });

    test('handleIncomingBridgeJson enforces 1 MiB cap, origin check, and single-parse callId error reply', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      var invocations = 0;
      session.scriptMessageHandlers['echo'] = ScriptingHostFunction.sync((args) {
        invocations++;
        return args.firstOrNull;
      });
      session.scriptMessageHandlers['boom'] = ScriptingHostFunction.sync((_) {
        throw StateError('handler failed');
      });
      session.attachPlatformController(fakeCtrl);
      await session.loadURL('https://trusted.example/app');

      // Oversized ASCII payload (> 1 MiB) is dropped before invoking handler.
      final hugeAscii = jsonEncode({
        'name': 'echo',
        'callId': 'c_big',
        'payload': 'a' * (GbScriptingWebViewSession.maxIncomingBridgeMessageBytes + 16),
      });
      await session.handleIncomingBridgeJson(hugeAscii);
      expect(invocations, 0);
      expect(fakeCtrl.evaluatedScripts, isEmpty);

      // Oversized multi-byte UTF-8 payload (char length < 1 MiB, UTF-8 bytes > 1 MiB) is dropped.
      final hugeUtf8 = jsonEncode({
        'name': 'echo',
        'callId': 'c_utf8',
        'payload': '中' * (400 * 1024),
      });
      expect(hugeUtf8.length, lessThan(GbScriptingWebViewSession.maxIncomingBridgeMessageBytes));
      expect(utf8.encode(hugeUtf8).length, greaterThan(GbScriptingWebViewSession.maxIncomingBridgeMessageBytes));
      await session.handleIncomingBridgeJson(hugeUtf8);
      expect(invocations, 0);

      // Untrusted sourceUrl or untrusted current url is dropped.
      await session.handleIncomingBridgeJson(
        jsonEncode({'name': 'echo', 'callId': 'c_x1', 'payload': 1}),
        sourceUrl: 'https://evil.example/iframe',
      );
      expect(invocations, 0);

      await session.onPlatformPageStarted('https://evil.example/redirect');
      await session.handleIncomingBridgeJson(
        jsonEncode({'name': 'echo', 'callId': 'c_x2', 'payload': 2}),
      );
      expect(invocations, 0);

      // Trusted origin + throwing handler replies with saved callId and ok=false.
      await session.loadURL('https://trusted.example/app');
      fakeCtrl.evaluatedScripts.clear();
      await session.handleIncomingBridgeJson(
        jsonEncode({'name': 'boom', 'callId': 'c_err', 'payload': null}),
      );
      expect(fakeCtrl.evaluatedScripts, hasLength(1));
      expect(fakeCtrl.evaluatedScripts.single, contains('"c_err", false'));
      expect(fakeCtrl.evaluatedScripts.single, contains('handler failed'));

      // Malformed JSON is ignored cleanly without throwing or replying.
      fakeCtrl.evaluatedScripts.clear();
      await session.handleIncomingBridgeJson('{not valid json');
      expect(fakeCtrl.evaluatedScripts, isEmpty);
    });

    test('_toJsonSafe breaks circular references, enforces depth limit, and preserves shared DAG nodes', () {
      final cyclicMap = <String, Object?>{'name': 'root', '__gb_internal': 'hidden'};
      cyclicMap['self'] = cyclicMap;
      final cyclicList = <Object?>[1];
      cyclicList.add(cyclicList);
      cyclicMap['list'] = cyclicList;

      final safe = GbScriptingWebViewSession.sanitizeJsonValue(cyclicMap) as Map<String, Object?>;
      expect(safe['name'], 'root');
      expect(safe.containsKey('__gb_internal'), isFalse);
      expect(safe['self'], '[Circular]');
      expect(safe['list'], [1, '[Circular]']);
      expect(() => jsonEncode(safe), returnsNormally);

      // Shared non-cyclic sibling reference (DAG) is serialized twice, not marked circular.
      final shared = <String, Object?>{'k': 'v'};
      final dag = <String, Object?>{'a': shared, 'b': shared};
      expect(GbScriptingWebViewSession.sanitizeJsonValue(dag), {
        'a': {'k': 'v'},
        'b': {'k': 'v'},
      });

      // Depth limit prevents stack overflow on deeply nested containers.
      Map<String, Object?> deep = <String, Object?>{'leaf': true};
      for (var i = 0; i < GbScriptingWebViewSession.maxJsonSafeDepth + 5; i++) {
        deep = <String, Object?>{'next': deep};
      }
      final encodedDeep = jsonEncode(GbScriptingWebViewSession.sanitizeJsonValue(deep));
      expect(encodedDeep, contains('[MaxDepth]'));

      // Non-finite numbers are converted safely.
      expect(GbScriptingWebViewSession.sanitizeJsonValue(double.nan), 'NaN');
      expect(GbScriptingWebViewSession.sanitizeJsonValue(double.infinity), 'Infinity');
    });

    test('blocks loopback and link-local/metadata SSRF targets in navigation and loadHTML baseUrl', () async {
      const blockedUrls = <String>[
        'http://127.0.0.1/',
        'http://127.255.255.254:8080/a',
        'http://localhost/',
        'https://localhost:3000/api',
        'http://sub.localhost/secret',
        'http://localhost./secret',
        'http://[::1]:8080/',
        'http://[::ffff:127.0.0.1]/',
        'http://0.0.0.0/',
        'http://[::]/',
        'http://169.254.169.254/latest/meta-data/',
        'http://169.254.0.1/',
        'http://[fe80::1]/',
        'http://[febf::1]/',
        'http://[::ffff:169.254.169.254]/',
      ];
      for (final raw in blockedUrls) {
        expect(
          GbScriptingWebViewSession.isAllowedNavigationUrl(raw),
          isFalse,
          reason: 'Expected isAllowedNavigationUrl to reject "$raw"',
        );
        expect(
          GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(raw),
          isFalse,
          reason: 'Expected isAllowedWebViewNavigationRequest to reject "$raw"',
        );
      }

      const allowedUrls = <String>[
        'https://example.com/',
        'http://93.184.216.34:8080/path',
        'http://[2606:2800:220:1:248:1893:25c8:1946]/',
        'about:blank',
      ];
      for (final raw in allowedUrls) {
        expect(
          GbScriptingWebViewSession.isAllowedNavigationUrl(raw),
          isTrue,
          reason: 'Expected isAllowedNavigationUrl to allow "$raw"',
        );
        expect(
          GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(raw),
          isTrue,
          reason: 'Expected isAllowedWebViewNavigationRequest to allow "$raw"',
        );
      }

      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final fakeCtrl = _FakeWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      expect(await session.loadURL('http://169.254.169.254/latest/meta-data/'), isFalse);
      expect(fakeCtrl.loadedUris, isEmpty);

      expect(
        await session.loadHTML('<h1>Test</h1>', base: 'http://127.0.0.1:8080/'),
        isTrue,
      );
      expect(session.baseUrl, isNull);
      expect(session.url, 'about:blank');
    });

    test('evaluateNavigationRequest fails closed when onNavigationAction or shouldAllowRequest throws', () async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final session = GbScriptingWebViewSession(engine: engine);
      addTearDown(session.dispose);

      // Throws in onNavigationAction -> prevent
      session.onNavigationAction = ScriptingHostFunction.sync((_) {
        throw StateError('callback error');
      });
      expect(
        await session.evaluateNavigationRequest(url: 'https://example.com/ok'),
        wv.NavigationDecision.prevent,
      );

      // Throws in shouldAllowRequest -> prevent
      session.onNavigationAction = null;
      session.shouldAllowRequest = ScriptingHostFunction.async((_) async {
        throw Exception('async callback error');
      });
      expect(
        await session.evaluateNavigationRequest(url: 'https://example.com/ok'),
        wv.NavigationDecision.prevent,
      );

      // Loopback blocked even if callback returns true
      session.shouldAllowRequest = ScriptingHostFunction.sync((_) => true);
      expect(
        await session.evaluateNavigationRequest(url: 'http://127.0.0.1:8080/'),
        wv.NavigationDecision.prevent,
      );
      expect(
        await session.evaluateNavigationRequest(url: 'https://example.com/ok'),
        wv.NavigationDecision.navigate,
      );
    });

    testWidgets('GbScriptingWebViewPane respects javaScriptEnabled and cleans up resources on dispose', (tester) async {
      final engine = _createTestEngine();
      addTearDown(engine.dispose);
      final session = GbScriptingWebViewSession(engine: engine);
      session.settings['javaScriptEnabled'] = false;
      final fakeCtrl = _FakeWebViewController();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: GbScriptingWebViewPane(
              session: session,
              debugPlatformController: fakeCtrl,
              debugEmptyNavigationDelegateBuilder: _FakeNavigationDelegate.new,
            ),
          ),
        ),
      );
      await tester.pump();

      expect(fakeCtrl.javaScriptModes, isNotEmpty);
      expect(fakeCtrl.javaScriptModes.first, wv.JavaScriptMode.disabled);
      expect(fakeCtrl.addedChannels, [GbScriptingWebViewSession.bridgeChannelName]);
      expect(fakeCtrl.navigationDelegates, hasLength(1));
      expect(session.isAttached, isTrue);

      // Updating javaScriptEnabled via setSettings propagates to platform controller.
      final jsObj = session.toJsObject();
      final setSettings = jsObj['setSettings'] as ScriptingCallable;
      await engine.invokeCallback(setSettings, [
        const <String, Object?>{'javaScriptEnabled': true},
      ]);
      expect(fakeCtrl.javaScriptModes.last, wv.JavaScriptMode.unrestricted);

      // Unmounting triggers dispose(): removes channel, resets delegate, loads about:blank, detaches session.
      await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
      await tester.pump();

      expect(session.isAttached, isFalse);
      expect(fakeCtrl.removedChannels, [GbScriptingWebViewSession.bridgeChannelName]);
      expect(fakeCtrl.navigationDelegates, hasLength(2));
      expect(fakeCtrl.loadedUris, contains(Uri.parse('about:blank')));

      session.dispose();
    });
  });
}
