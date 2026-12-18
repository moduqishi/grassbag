import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_io_io.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart' as wv;

// Minimal valid 1x1 transparent PNG
final Uint8List _kTinyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

class _TrackingWebViewController implements wv.WebViewController {
  final List<Uri> loadedUris = <Uri>[];
  final List<String> evaluatedScripts = <String>[];

  @override
  Future<void> loadRequest(
    Uri uri, {
    wv.LoadRequestMethod method = wv.LoadRequestMethod.get,
    Map<String, String> headers = const <String, String>{},
    dynamic body,
  }) async {
    loadedUris.add(uri);
  }

  @override
  Future<void> loadHtmlString(String html, {String? baseUrl}) async {}

  @override
  Future<void> runJavaScript(String javaScript) async {
    evaluatedScripts.add(javaScript);
  }

  @override
  Future<void> setUserAgent(String? userAgent) async {}

  @override
  Future<String?> getTitle() async => 'Tracked';

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<bool> canGoForward() async => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

GbMiniAppPackage _makePkg(
  String id, {
  String? name,
  required String code,
  Map<String, String>? extraFiles,
}) {
  return GbMiniAppPackage(
    id: id,
    name: name ?? id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: <String, String>{
      'index.tsx': code,
      ...?extraFiles,
    },
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
  });

  // =========================================================================
  // 1. P0 Sandbox Escape & Symlink Containment + Image filePath Permission
  // =========================================================================
  group('P0 Sandbox containment & symlink escape guards', () {
    test('miniAppReadLocalFileBytesSync blocks traversal, sibling prefix, and symlink escapes', () async {
      final base = await Directory.systemTemp.createTemp('gb_sec_read_');
      addTearDown(() async {
        if (await base.exists()) await base.delete(recursive: true);
      });

      final sandboxDir = Directory('${base.path}/app_a')..createSync(recursive: true);
      final siblingDir = Directory('${base.path}/app_a_other')..createSync(recursive: true);
      final outsideFile = File('${base.path}/outside_secret.png')..writeAsBytesSync(_kTinyPngBytes);
      final siblingFile = File('${siblingDir.path}/sibling_secret.png')..writeAsBytesSync(_kTinyPngBytes);
      final insideDir = Directory('${sandboxDir.path}/Documents')..createSync(recursive: true);
      final insideFile = File('${insideDir.path}/ok.png')..writeAsBytesSync(_kTinyPngBytes);

      // File symlink inside sandbox -> outside secret file
      final fileLink = Link('${insideDir.path}/escape_file.png')..createSync(outsideFile.path);
      // Directory symlink inside sandbox -> outside directory
      final dirLink = Link('${insideDir.path}/escape_dir')..createSync(base.path);
      // Safe internal symlink -> insideFile
      final internalLink = Link('${insideDir.path}/internal_alias.png')..createSync(insideFile.path);

      // Legitimate reads inside sandbox succeed (relative, absolute, and internal symlink)
      expect(
        miniAppReadLocalFileBytesSync('Documents/ok.png', sandboxRoot: sandboxDir.path),
        equals(_kTinyPngBytes),
      );
      expect(
        miniAppReadLocalFileBytesSync(insideFile.path, sandboxRoot: sandboxDir.path),
        equals(_kTinyPngBytes),
      );
      expect(
        miniAppReadLocalFileBytesSync(internalLink.path, sandboxRoot: sandboxDir.path),
        equals(_kTinyPngBytes),
      );

      // Direct outside absolute path -> blocked
      expect(
        miniAppReadLocalFileBytesSync(outsideFile.path, sandboxRoot: sandboxDir.path),
        isNull,
      );
      // Relative traversal -> blocked
      expect(
        miniAppReadLocalFileBytesSync('../outside_secret.png', sandboxRoot: sandboxDir.path),
        isNull,
      );
      expect(
        miniAppReadLocalFileBytesSync('${sandboxDir.path}/../outside_secret.png', sandboxRoot: sandboxDir.path),
        isNull,
      );
      // Sibling prefix collision (/app_a vs /app_a_other) -> blocked
      expect(
        miniAppReadLocalFileBytesSync(siblingFile.path, sandboxRoot: sandboxDir.path),
        isNull,
      );
      // Symlink file escape -> blocked
      expect(
        miniAppReadLocalFileBytesSync(fileLink.path, sandboxRoot: sandboxDir.path),
        isNull,
      );
      // Symlink directory escape -> blocked
      expect(
        miniAppReadLocalFileBytesSync('${dirLink.path}/outside_secret.png', sandboxRoot: sandboxDir.path),
        isNull,
      );
      // Empty / nonexistent sandboxRoot -> blocked
      expect(
        miniAppReadLocalFileBytesSync(insideFile.path, sandboxRoot: ''),
        isNull,
      );
      expect(
        miniAppReadLocalFileBytesSync(insideFile.path, sandboxRoot: '${base.path}/missing_root'),
        isNull,
      );
    });

    test('MiniAppFileSandbox blocks file, directory, and dangling symlink escapes', () async {
      final outsideDir = await Directory.systemTemp.createTemp('gb_sec_outside_');
      addTearDown(() async {
        if (await outsideDir.exists()) await outsideDir.delete(recursive: true);
      });
      final outsideSecret = File('${outsideDir.path}/secret.txt')..writeAsStringSync('TOP_SECRET');
      final danglingTarget = '${outsideDir.path}/must_never_be_created.txt';

      final sandbox = MiniAppFileSandbox('sec_symlink_${DateTime.now().microsecondsSinceEpoch}');
      addTearDown(() async {
        final root = Directory(sandbox.rootPath);
        if (await root.exists()) await root.delete(recursive: true);
      });

      await sandbox.writeAsString('${sandbox.documentsPath}/safe.txt', 'hello-sandbox');
      expect(await sandbox.readAsString('${sandbox.documentsPath}/safe.txt'), 'hello-sandbox');

      // Plant symlinks inside sandbox pointing outside
      Link('${sandbox.documentsPath}/leak_file.txt').createSync(outsideSecret.path);
      Link('${sandbox.documentsPath}/leak_dir').createSync(outsideDir.path);
      Link('${sandbox.documentsPath}/dangling_escape.txt').createSync(danglingTarget);

      expect(
        () => sandbox.readAsStringSync('${sandbox.documentsPath}/leak_file.txt'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.readAsString('${sandbox.documentsPath}/leak_dir/secret.txt'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        () => sandbox.writeAsString('${sandbox.documentsPath}/leak_dir/pwned.txt', 'bad'),
        throwsA(isA<FileSystemException>()),
      );
      expect(File('${outsideDir.path}/pwned.txt').existsSync(), isFalse);

      // Dangling symlink targeting outside sandbox must never be followed for writes
      await expectLater(
        () => sandbox.writeAsString('${sandbox.documentsPath}/dangling_escape.txt', 'pwned'),
        throwsA(isA<FileSystemException>()),
      );
      expect(File(danglingTarget).existsSync(), isFalse);
    });

    testWidgets('ScriptingVNodeRenderer <Image filePath> enforces files permission and sandboxRoot', (tester) async {
      final outsideDir = Directory.systemTemp.createTempSync('gb_sec_img_out_');
      addTearDown(() {
        if (outsideDir.existsSync()) outsideDir.deleteSync(recursive: true);
      });
      final outsidePng = File('${outsideDir.path}/secret.png')..writeAsBytesSync(_kTinyPngBytes);

      final appId = 'img_perm_${DateTime.now().microsecondsSinceEpoch}';
      final pkg = _makePkg(appId, code: 'export default function App() { return null; }');
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      addTearDown(() {
        bridge.dispose();
        final root = Directory(bridge.sandbox.rootPath);
        if (root.existsSync()) root.deleteSync(recursive: true);
      });
      bridge.sandbox.writeAsBytesSync('${bridge.sandbox.documentsPath}/inside.png', _kTinyPngBytes);
      final insidePath = '${bridge.sandbox.documentsPath}/inside.png';

      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);
      await tester.runAsync(() async {
        await bridge.hydrate();
        await engine.start();
      });

      Widget buildForPath(String path) => MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
            home: Scaffold(
              body: ScriptingVNodeRenderer(
                node: ScriptingVNode(
                  tag: 'Image',
                  props: <String, Object?>{'filePath': path, 'width': 32, 'height': 32},
                ),
                engine: engine,
                tier: GrassBagGlassTier.liquid,
              ),
            ),
          );

      // 1. Without files permission (ask state) -> must NOT read disk even inside sandbox
      await tester.pumpWidget(buildForPath(insidePath));
      expect(find.byType(Image), findsNothing);

      // 2. Explicitly grant files -> inside sandbox renders Image.memory
      await tester.runAsync(
        () => GbMiniAppPermissionManager.instance.setGrant(
          appId,
          GbMiniAppPermission.files,
          GbPermissionGrant.granted,
        ),
      );
      await tester.pumpWidget(buildForPath(insidePath));
      expect(find.byType(Image), findsOneWidget);

      // 3. Even with files granted, outside path is STILL blocked by sandboxRoot!
      await tester.pumpWidget(buildForPath(outsidePng.path));
      expect(find.byType(Image), findsNothing);

      // 4. Explicitly deny files -> inside sandbox is blocked again
      await tester.runAsync(
        () => GbMiniAppPermissionManager.instance.setGrant(
          appId,
          GbMiniAppPermission.files,
          GbPermissionGrant.denied,
        ),
      );
      await tester.pumpWidget(buildForPath(insidePath));
      expect(find.byType(Image), findsNothing);
    });
  });

  // =========================================================================
  // 2. P0 SSH Parameter Injection Prevention
  // =========================================================================
  group('P0 SSH parameter injection defense', () {
    test('buildValidatedMiniAppSshArgs rejects option injection and enforces safe options + --', () async {
      final base = await Directory.systemTemp.createTemp('gb_sec_ssh_');
      addTearDown(() async {
        if (await base.exists()) await base.delete(recursive: true);
      });
      final sandboxDir = Directory('${base.path}/sandbox')..createSync(recursive: true);
      final insideKey = File('${sandboxDir.path}/id_ed25519')..writeAsStringSync('KEY');
      final outsideKey = File('${base.path}/outside_key')..writeAsStringSync('SECRET_KEY');
      final symlinkKey = Link('${sandboxDir.path}/link_key')..createSync(outsideKey.path);

      // Leading '-' / ProxyCommand injection in host
      for (final badHost in <String>[
        '-oProxyCommand=id',
        '-Jattacker',
        'example.com -oProxyCommand=id',
        'example.com\n-oProxyCommand=id',
        'user@example.com',
        'example.com;whoami',
        '',
        '   ',
      ]) {
        expect(
          () => buildValidatedMiniAppSshArgs(
            host: badHost,
            username: 'alice',
            command: 'uptime',
          ),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected host "$badHost" to be rejected',
        );
      }

      // Leading '-' / whitespace / injection in username
      for (final badUser in <String>[
        '-oProxyCommand=touch /tmp/pwned',
        '-lroot',
        'alice bob',
        'alice\nid',
        'alice@evil',
        '',
      ]) {
        expect(
          () => buildValidatedMiniAppSshArgs(
            host: '192.168.1.10',
            username: badUser,
            command: 'uptime',
          ),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected username "$badUser" to be rejected',
        );
      }

      // Invalid ports
      for (final badPort in <int>[-1, 0, 65536, 99999]) {
        expect(
          () => buildValidatedMiniAppSshArgs(
            host: '192.168.1.10',
            port: badPort,
            username: 'alice',
            command: 'uptime',
          ),
          throwsA(isA<ArgumentError>()),
        );
      }

      // Identity file validation: leading '-', missing sandboxRoot, outside sandbox, symlink escape
      expect(
        () => buildValidatedMiniAppSshArgs(
          host: '192.168.1.10',
          username: 'alice',
          command: 'uptime',
          identityFile: '-oProxyCommand=id',
          sandboxRoot: sandboxDir.path,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => buildValidatedMiniAppSshArgs(
          host: '192.168.1.10',
          username: 'alice',
          command: 'uptime',
          identityFile: insideKey.path,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => buildValidatedMiniAppSshArgs(
          host: '192.168.1.10',
          username: 'alice',
          command: 'uptime',
          identityFile: outsideKey.path,
          sandboxRoot: sandboxDir.path,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => buildValidatedMiniAppSshArgs(
          host: '192.168.1.10',
          username: 'alice',
          command: 'uptime',
          identityFile: symlinkKey.path,
          sandboxRoot: sandboxDir.path,
        ),
        throwsA(isA<ArgumentError>()),
      );

      // Valid input produces hardened args with PermitLocalCommand=no, ProxyCommand=none, and '--'
      final args = buildValidatedMiniAppSshArgs(
        host: 'server-01.example.com',
        port: 2222,
        username: 'dev_user',
        command: 'uname -a',
        identityFile: insideKey.path,
        sandboxRoot: sandboxDir.path,
      );
      expect(args, containsAllInOrder(<String>['-o', 'PermitLocalCommand=no']));
      expect(args, containsAllInOrder(<String>['-o', 'ProxyCommand=none']));
      final sepIdx = args.indexOf('--');
      expect(sepIdx, greaterThan(0));
      expect(args[sepIdx + 1], 'dev_user@server-01.example.com');
      expect(args[sepIdx + 2], 'uname -a');
    });

    test('miniAppRunSshCommand blocks -oProxyCommand= without executing local command', () async {
      final base = await Directory.systemTemp.createTemp('gb_sec_ssh_rce_');
      addTearDown(() async {
        if (await base.exists()) await base.delete(recursive: true);
      });
      final marker = File('${base.path}/rce_marker');

      final res = await miniAppRunSshCommand(
        host: '-oProxyCommand=touch ${marker.path}',
        username: 'attacker',
        command: 'echo hi',
      );
      expect(res.ok, isFalse);
      expect(res.exitCode, -1);
      expect(marker.existsSync(), isFalse);
    });
  });

  // =========================================================================
  // 3. P0 Headless Permission Fail-Closed Guard
  // =========================================================================
  group('P0 Headless ensurePermission fail-closed', () {
    test('all medium-risk and high-risk permissions fail closed when context is null', () async {
      final mgr = GbMiniAppPermissionManager.instance;
      await mgr.ensureLoaded();
      expect(mgr.allowHeadlessMediumRiskForTest, isFalse);

      final mediumRiskPerms = GbMiniAppPermission.values
          .where((p) => p.risk == GbPermissionRisk.medium)
          .toList();
      expect(mediumRiskPerms.length, greaterThanOrEqualTo(13));

      for (final perm in mediumRiskPerms) {
        expect(
          await mgr.ensurePermission('headless-app', 'Headless', perm),
          isFalse,
          reason: 'Medium-risk permission ${perm.id} must fail closed without BuildContext',
        );
      }

      // High-risk also fails closed
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.phoneControl),
        isFalse,
      );

      // Low-risk autoGrantByDefault still passes unless explicitly denied
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.storage),
        isTrue,
      );
      await mgr.setGrant('headless-app', GbMiniAppPermission.storage, GbPermissionGrant.denied);
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.storage),
        isFalse,
      );

      // Explicit grant allows headless execution
      await mgr.setGrant('headless-app', GbMiniAppPermission.network, GbPermissionGrant.granted);
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.network),
        isTrue,
      );

      // Opt-in test flag only relaxes medium-risk, never high-risk, and resets cleanly
      mgr.allowHeadlessMediumRiskForTest = true;
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.clipboard),
        isTrue,
      );
      expect(
        await mgr.ensurePermission('headless-app', 'Headless', GbMiniAppPermission.phoneControl),
        isFalse,
      );
      mgr.resetForTest();
      expect(mgr.allowHeadlessMediumRiskForTest, isFalse);
    });
  });

  // =========================================================================
  // 4. P1 Keychain & DownloadManager Permission Enforcement
  // =========================================================================
  group('P1 Keychain & DownloadManager permission guards', () {
    test('Keychain blocks access when grant is ask or denied, and works when granted', () async {
      const code = '''
import { Keychain } from "scripting";

export function probeKeychain() {
  const setOk = Keychain.set("api_key", "secret-123");
  const got = Keychain.get("api_key");
  const has = Keychain.contains("api_key");
  const rem = Keychain.remove("api_key");
  return { setOk, got, has, rem };
}
''';
      final pkg = _makePkg('kc-perm-app', code: code);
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

      // Default state is `ask` -> must NOT be allowed
      final askRes = await engine.callExport('probeKeychain') as Map;
      expect(askRes['setOk'], isFalse);
      expect(askRes['got'], isNull);
      expect(askRes['has'], isFalse);
      expect(askRes['rem'], isFalse);

      // Explicitly granted -> succeeds
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.keychain,
        GbPermissionGrant.granted,
      );
      final grantRes = await engine.callExport('probeKeychain') as Map;
      expect(grantRes['setOk'], isTrue);
      expect(grantRes['got'], 'secret-123');
      expect(grantRes['has'], isTrue);
      expect(grantRes['rem'], isTrue);

      // Explicitly denied -> blocked again
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.keychain,
        GbPermissionGrant.denied,
      );
      final denyRes = await engine.callExport('probeKeychain') as Map;
      expect(denyRes['setOk'], isFalse);
      expect(denyRes['got'], isNull);
    });

    test('DownloadManager.download requires GbMiniAppPermission.files in addition to network', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((req) {
        req.response
          ..statusCode = 200
          ..write('downloaded-payload')
          ..close();
      });

      final url = 'http://127.0.0.1:${server.port}/asset.txt';
      final code = '''
import { DownloadManager, FileManager, Path } from "scripting";

export async function runDownload() {
  const dest = Path.join(FileManager.documentsDirectory, "dl_test.txt");
  return await DownloadManager.download({ url: "$url", destination: dest });
}
''';
      final pkg = _makePkg('dl_perm_${DateTime.now().microsecondsSinceEpoch}', code: code);
      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(() async {
        engine.dispose();
        bridge.dispose();
        final root = Directory(bridge.sandbox.rootPath);
        if (await root.exists()) await root.delete(recursive: true);
      });
      await bridge.hydrate();

      // Grant ONLY network (files remains `ask`) -> must be rejected and NOT write disk
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.network,
        GbPermissionGrant.granted,
      );
      await expectLater(
        () => engine.callExport('runDownload'),
        throwsA(isA<Object>()),
      );
      expect(bridge.sandbox.existsSync('${bridge.sandbox.documentsPath}/dl_test.txt'), isFalse);

      // Now also grant files -> succeeds and writes payload
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.files,
        GbPermissionGrant.granted,
      );
      final res = await engine.callExport('runDownload') as Map;
      expect(res['status'], 200);
      expect(
        bridge.sandbox.readAsStringSync('${bridge.sandbox.documentsPath}/dl_test.txt'),
        'downloaded-payload',
      );
    });
  });

  // =========================================================================
  // 5. P1 WebView Allowlist & Dispose Guards
  // =========================================================================
  group('P1 WebView allowlist & dispose guards', () {
    test('strict navigation allowlist rejects dangerous schemes and active data: documents', () {
      // onNavigationRequest allowlist: ONLY http, https, about:blank
      expect(GbScriptingWebViewSession.isAllowedWebViewNavigationRequest('https://example.com'), isTrue);
      expect(GbScriptingWebViewSession.isAllowedWebViewNavigationRequest('http://127.0.0.1:8080/a'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedWebViewNavigationRequest('about:blank'), isTrue);

      for (final blocked in <String>[
        'javascript:alert(1)',
        'JAVASCRIPT:void(0)',
        'intent://scan/#Intent;scheme=zxing;end',
        'tel:10086',
        'itms-apps://itunes.apple.com/app/id123',
        'file:///etc/passwd',
        'content://com.android.providers/files/1',
        'data:text/html,<script>alert(1)</script>',
        'data:application/xhtml+xml,<html/>',
        'data:text/plain,hi',
        'http://',
        '',
      ]) {
        expect(
          GbScriptingWebViewSession.isAllowedWebViewNavigationRequest(blocked),
          isFalse,
          reason: 'Expected onNavigationRequest to block "$blocked"',
        );
      }

      // isAllowedNavigationUrl rejects active HTML/XHTML/SVG data URLs while keeping safe media
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data:text/html,<h1>x</h1>'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data: TEXT/HTML;base64,PGgxPg=='), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data:application/xhtml+xml,<html/>'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data:image/svg+xml,<svg/>'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('javascript:alert(1)'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('intent://foo'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('tel:12345'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('itms-apps://x'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('file:///etc/passwd'), isFalse);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('content://foo/1'), isFalse);

      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('https://example.com/ok'), isTrue);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('about:blank'), isTrue);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data:text/plain,hello'), isTrue);
      expect(GbScriptingWebViewSession.isAllowedNavigationUrl('data:image/png;base64,iVBORw0='), isTrue);
    });

    test('dispose clears cookies/history and guards late platform callbacks safely', () async {
      final engine = ScriptingEngine(
        files: const {'index.tsx': 'export const ok = true;'},
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const <String, Object?>{},
      );
      addTearDown(engine.dispose);

      final fakeCtrl = _TrackingWebViewController();
      final session = GbScriptingWebViewSession(engine: engine);
      var notifications = 0;
      session.addListener(() => notifications++);
      session.attachPlatformController(fakeCtrl);
      await Future<void>.delayed(Duration.zero);

      await session.loadURL('https://example.com/page1');
      session.cookies.add({'name': 'sid', 'value': 'secret', 'domain': 'example.com'});
      expect(session.history, isNotEmpty);
      expect(session.cookies, isNotEmpty);

      // Dispose via JS handle (mirrors script calling `webView.dispose()`)
      final jsObj = session.toJsObject();
      (jsObj['dispose'] as ScriptingCallable).callSync(const []);

      expect(session.isDisposed, isTrue);
      expect(session.cookies, isEmpty);
      expect(session.history, isEmpty);
      expect(session.isAttached, isFalse);

      final countAfterDispose = notifications;

      // Late platform callbacks & repeated dispose must be complete no-ops with zero exceptions
      await session.onPlatformPageStarted('https://evil.example/late');
      await session.onPlatformPageFinished('https://evil.example/late');
      session.onPlatformProgress(80);
      session.onPlatformError('late error');
      await session.handleIncomingBridgeJson('{"name":"x","callId":"1","payload":1}');
      expect(await session.loadURL('https://example.com/after'), isFalse);
      expect(await session.loadHTML('<h1>after</h1>'), isFalse);
      session.dispose(); // idempotent

      expect(notifications, countAfterDispose);
      expect(session.url, isNull);
      expect(session.history, isEmpty);
    });
  });

  // =========================================================================
  // 6. P1 Static Closure Leaks, WS/Timer Caps, and HTTP SSRF Redirect Guard
  // =========================================================================
  group('P1 Resource leaks, caps & HTTP SSRF redirect protection', () {
    test('ScriptSession prevents cross-app unregister and cleans up on bridge dispose', () async {
      const codeA = '''
import { ScriptSession } from "scripting";
export function registerA() {
  return ScriptSession.serve((msg) => "A:" + msg);
}
''';
      const codeB = '''
import { ScriptSession } from "scripting";
export function trySabotage(target) {
  return ScriptSession.unregister(target);
}
export async function callTarget(target, msg) {
  return await ScriptSession.call({ name: target, message: msg });
}
''';
      final pkgA = _makePkg('svc-a', name: 'ServiceAppA', code: codeA);
      final pkgB = _makePkg('svc-b', name: 'ServiceAppB', code: codeB);
      final bridgeA = MiniAppHostBridge(package: pkgA, persistKv: false);
      final bridgeB = MiniAppHostBridge(package: pkgB, persistKv: false);
      final engineA = ScriptingEngine(
        files: pkgA.files,
        entryFile: pkgA.entryFile,
        hostBindingsBuilder: bridgeA.buildBindings,
      );
      final engineB = ScriptingEngine(
        files: pkgB.files,
        entryFile: pkgB.entryFile,
        hostBindingsBuilder: bridgeB.buildBindings,
      );
      addTearDown(() {
        engineA.dispose();
        engineB.dispose();
        bridgeA.dispose();
        bridgeB.dispose();
      });

      expect(await engineA.callExport('registerA'), 'ServiceAppA');
      expect(MiniAppHostBridge.hasScriptSessionService('ServiceAppA'), isTrue);

      // App B MUST NOT be able to unregister App A's service
      expect(await engineB.callExport('trySabotage', args: ['ServiceAppA']), isFalse);
      expect(MiniAppHostBridge.hasScriptSessionService('ServiceAppA'), isTrue);
      expect(await engineB.callExport('callTarget', args: ['ServiceAppA', 'ping']), 'A:ping');

      // Disposing App A's bridge automatically cleans up its static service registration
      bridgeA.dispose();
      expect(MiniAppHostBridge.hasScriptSessionService('ServiceAppA'), isFalse);
      await expectLater(
        () => engineB.callExport('callTarget', args: ['ServiceAppA', 'ping']),
        throwsA(isA<Object>()),
      );
    });

    test('WebSocket enforces maxOpenWebSockets cap (16) and cleans up on close', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serverSockets = <WebSocket>[];
      addTearDown(() async {
        for (final s in serverSockets) {
          try {
            await s.close();
          } catch (_) {}
        }
        await server.close(force: true);
      });
      server.listen((req) async {
        final ws = await WebSocketTransformer.upgrade(req);
        serverSockets.add(ws);
        ws.listen((_) {}, onError: (_) {});
      });

      final wsUrl = 'ws://127.0.0.1:${server.port}';
      final code = '''
const sockets = [];
export function openOne() {
  const s = new WebSocket("$wsUrl");
  sockets.push(s);
  return sockets.length;
}
export function closeAll() {
  while (sockets.length > 0) {
    sockets.pop().close();
  }
}
''';
      final pkg = _makePkg('ws-cap-app', code: code);
      await GbMiniAppPermissionManager.instance.setGrant(
        pkg.id,
        GbMiniAppPermission.network,
        GbPermissionGrant.granted,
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

      for (var i = 0; i < MiniAppHostBridge.maxOpenWebSockets; i++) {
        await engine.callExport('openOne');
      }
      // 17th concurrent WebSocket must be rejected
      await expectLater(
        () => engine.callExport('openOne'),
        throwsA(isA<Object>()),
      );

      // Wait briefly for async handshakes then close all and verify cleanup
      await Future<void>.delayed(const Duration(milliseconds: 120));
      await engine.callExport('closeAll');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(bridge.openWebSocketCount, 0);

      // Opening a new WebSocket succeeds again after cleanup
      await engine.callExport('openOne');
    });

    test('ScriptingEngine caps active timers at 256 and frees slots on clearTimeout', () async {
      const code = '''
const ids = [];
export function spawnTimers(n) {
  for (let i = 0; i < n; i++) {
    ids.push(setTimeout(() => {}, 60000));
  }
  return ids.length;
}
export function clearOne() {
  const id = ids.pop();
  clearTimeout(id);
}
''';
      final engine = ScriptingEngine(
        files: const {'index.tsx': code},
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const <String, Object?>{},
      );
      addTearDown(engine.dispose);

      expect(await engine.callExport('spawnTimers', args: [ScriptingEngine.maxActiveTimers]), 256);
      expect(engine.activeTimerCount, ScriptingEngine.maxActiveTimers);

      // Exceeding cap throws controlled ScriptingRuntimeError
      await expectLater(
        () => engine.callExport('spawnTimers', args: [1]),
        throwsA(isA<ScriptingRuntimeError>()),
      );

      // Clearing one frees capacity for another timer
      await engine.callExport('clearOne');
      expect(engine.activeTimerCount, ScriptingEngine.maxActiveTimers - 1);
      await engine.callExport('spawnTimers', args: [1]);
      expect(engine.activeTimerCount, ScriptingEngine.maxActiveTimers);
    });

    test('miniAppHttpFetch blocks external 302 redirect to loopback/link-local and enforces redirect & deadline limits', () async {
      // 1. Pure SSRF redirect validator checks
      final external = Uri.parse('https://public.example.com/start');
      for (final target in <String>[
        'http://127.0.0.1:8080/admin',
        'http://127.1.2.3/internal',
        'http://localhost:3000/secret',
        'http://api.localhost/secret',
        'http://[::1]:8080/secret',
        'http://[::ffff:127.0.0.1]/secret',
        'http://169.254.169.254/latest/meta-data/',
        'http://[fe80::1]/meta',
        'http://0.0.0.0:8000/',
        'file:///etc/passwd',
      ]) {
        expect(
          () => validateMiniAppHttpRedirectTarget(
            initialUri: external,
            targetUri: Uri.parse(target),
          ),
          throwsA(isA<StateError>()),
          reason: 'Expected SSRF redirect to "$target" to be blocked',
        );
      }

      // DNS-resolved loopback/link-local targets are also blocked
      expect(
        () => validateMiniAppHttpRedirectTarget(
          initialUri: external,
          targetUri: Uri.parse('http://rebind.example.com/secret'),
          resolvedTargetAddresses: [InternetAddress('127.0.0.1')],
        ),
        throwsA(isA<StateError>()),
      );
      expect(
        () => validateMiniAppHttpRedirectTarget(
          initialUri: Uri.parse('http://127.0.0.1:9000/local'),
          targetUri: Uri.parse('http://meta.example.com/'),
          resolvedTargetAddresses: [InternetAddress('169.254.169.254')],
        ),
        throwsA(isA<StateError>()),
      );

      // 2. End-to-end live HttpServer 302 -> 127.0.0.1 SSRF block
      var secretHits = 0;
      final secretServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => secretServer.close(force: true));
      secretServer.listen((req) {
        secretHits++;
        req.response
          ..statusCode = 200
          ..write('INTERNAL_SECRET')
          ..close();
      });

      final redirector = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => redirector.close(force: true));
      redirector.listen((req) async {
        if (req.uri.path == '/ssrf') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://127.0.0.1:${secretServer.port}/secret')
            ..close();
        } else if (req.uri.path == '/meta') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, 'http://169.254.169.254/latest/meta-data/')
            ..close();
        } else if (req.uri.path == '/loop') {
          req.response
            ..statusCode = 302
            ..headers.set(HttpHeaders.locationHeader, '/loop')
            ..close();
        } else if (req.uri.path == '/slow') {
          req.response.statusCode = 200;
          for (var i = 0; i < 10; i++) {
            req.response.write('chunk$i');
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          await req.response.close();
        } else {
          req.response
            ..statusCode = 200
            ..write('ok')
            ..close();
        }
      });

      // External request redirected to 127.0.0.1 must be blocked before hitting secretServer
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${redirector.port}/ssrf',
          treatInitialHostAsExternalForTest: true,
        ),
        throwsA(isA<StateError>()),
      );
      expect(secretHits, 0);

      // Even from a local origin, redirect to 169.254.169.254 metadata is blocked
      await expectLater(
        () => miniAppHttpFetch('http://127.0.0.1:${redirector.port}/meta'),
        throwsA(isA<StateError>()),
      );

      // Infinite redirect loop is capped
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${redirector.port}/loop',
          maxRedirects: 3,
        ),
        throwsA(isA<StateError>()),
      );

      // Unified total deadline terminates a trickle response that would otherwise reset per-chunk timeouts
      final sw = Stopwatch()..start();
      await expectLater(
        () => miniAppHttpFetch(
          'http://127.0.0.1:${redirector.port}/slow',
          timeout: const Duration(milliseconds: 180),
        ),
        throwsA(isA<TimeoutException>()),
      );
      expect(sw.elapsedMilliseconds, lessThan(1000));
    });
  });
}
