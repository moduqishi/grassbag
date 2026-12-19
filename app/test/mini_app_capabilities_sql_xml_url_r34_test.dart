import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makePkg(String id) {
  return GbMiniAppPackage(
    id: id,
    name: id,
    runtimeKind: GbMiniAppRuntimeKind.scripting,
    initialPage: 'index',
    pages: const {},
    entryFile: 'index.tsx',
    files: const <String, String>{
      'index.tsx': 'export default function App() { return null; }',
    },
  );
}

Future<void> _cleanupSandbox(MiniAppHostBridge bridge) async {
  bridge.dispose();
  final dir = Directory(bridge.sandbox.rootPath);
  if (dir.existsSync()) {
    try {
      dir.deleteSync(recursive: true);
    } catch (_) {}
  }
}

({
  MiniAppHostBridge bridge,
  ScriptingEngine engine,
  Map<String, Object?> bindings,
  List<(String, ToastTone)> toasts,
}) _createRuntime(String tag) {
  final toasts = <(String, ToastTone)>[];
  final appId = 'r34_a3_${tag}_${DateTime.now().microsecondsSinceEpoch}';
  final bridge = MiniAppHostBridge(
    package: _makePkg(appId),
    persistKv: false,
    permissionOverrideForTest: (_, __) async => true,
    onToast: (msg, tone) => toasts.add((msg, tone)),
  );
  addTearDown(() => _cleanupSandbox(bridge));
  final engine = ScriptingEngine(
    files: bridge.package.files,
    entryFile: bridge.package.entryFile,
    hostBindingsBuilder: bridge.buildBindings,
  );
  addTearDown(engine.dispose);
  final bindings = bridge.buildBindings(engine);
  return (bridge: bridge, engine: engine, bindings: bindings, toasts: toasts);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  group('1. SQLite LIKE 线性匹配器防 ReDoS (R34-A3)', () {
    test('支持大小写不敏感、% / _ 通配符、NOT LIKE 与正则元字符字面匹配', () {
      final rt = _createRuntime('sql_like_semantics');
      final sqlite = rt.bindings['SQLite']! as Map<String, Object?>;
      final open = sqlite['open']! as ScriptingHostFunction;
      final db = open.callSync(const ['like_semantics.db'])! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingHostFunction;
      final all = db['all']! as ScriptingHostFunction;

      exec.callSync(const [
        'CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)',
      ]);
      exec.callSync(const [
        'INSERT INTO items (name) VALUES (?)',
        ['Alpha-Beta'],
      ]);
      exec.callSync(const [
        'INSERT INTO items (name) VALUES (?)',
        ['a+b*(c)?[0]^1\$'],
      ]);
      exec.callSync(const [
        'INSERT INTO items (name) VALUES (?)',
        ['line1\nline2'],
      ]);

      final ciRows = all.callSync(const [
        'SELECT name FROM items WHERE name LIKE ?',
        ['alpha_b%'],
      ])! as List<Object?>;
      expect(ciRows.length, 1);
      expect((ciRows.first! as Map)['name'], 'Alpha-Beta');

      final literalMetaRows = all.callSync(const [
        'SELECT name FROM items WHERE name LIKE ?',
        ['a+b*(c)?[0]^1\$'],
      ])! as List<Object?>;
      expect(literalMetaRows.length, 1);
      expect((literalMetaRows.first! as Map)['name'], 'a+b*(c)?[0]^1\$');

      final multilineRows = all.callSync(const [
        'SELECT name FROM items WHERE name LIKE ?',
        ['line1_line2'],
      ])! as List<Object?>;
      expect(multilineRows.length, 1);
      expect((multilineRows.first! as Map)['name'], 'line1\nline2');

      final notLikeRows = all.callSync(const [
        'SELECT name FROM items WHERE name NOT LIKE ?',
        ['%beta'],
      ])! as List<Object?>;
      expect(notLikeRows.length, 2);
    });

    test('恶意回溯 LIKE 模式在线性时间内完成（彻底消除 ReDoS）', () {
      final rt = _createRuntime('sql_like_redos');
      final sqlite = rt.bindings['SQLite']! as Map<String, Object?>;
      final open = sqlite['open']! as ScriptingHostFunction;
      final db = open.callSync(const ['like_redos.db'])! as Map<String, Object?>;
      final exec = db['exec']! as ScriptingHostFunction;
      final all = db['all']! as ScriptingHostFunction;

      exec.callSync(const [
        'CREATE TABLE payloads (id INTEGER PRIMARY KEY, body TEXT)',
      ]);
      final longA = 'a' * 120;
      exec.callSync([
        'INSERT INTO payloads (body) VALUES (?)',
        [longA],
      ]);

      // Classic catastrophic backtracking pattern when compiled to RegExp (^.*a.*a...b$)
      final evilPattern = '${'%a' * 30}%b';
      final sw = Stopwatch()..start();
      final matched = all.callSync([
        'SELECT id FROM payloads WHERE body LIKE ?',
        [evilPattern],
      ])! as List<Object?>;
      final negated = all.callSync([
        'SELECT id FROM payloads WHERE body NOT LIKE ?',
        [evilPattern],
      ])! as List<Object?>;
      sw.stop();

      expect(matched, isEmpty);
      expect(negated.length, 1);
      expect(sw.elapsedMilliseconds, lessThan(500));
    });
  });

  group('2. XML/DOM 解析与序列化安全上限守卫 (R34-A3)', () {
    test('正常 XML/HTML 及边界深度（128 层）可安全解析并序列化且无指数膨胀', () {
      final rt = _createRuntime('xml_valid_and_boundary');
      final xmlParser = rt.bindings['XMLParser']! as Map<String, Object?>;
      final parseFn = xmlParser['parse']! as ScriptingHostFunction;
      final toJsonFn = xmlParser['toJSON']! as ScriptingHostFunction;

      final openTags = List.filled(128, '<a>').join();
      final closeTags = List.filled(128, '</a>').join();
      final depth128Xml = '${openTags}leaf$closeTags';

      final sw = Stopwatch()..start();
      final doc = parseFn.callSync([depth128Xml])! as Map<String, Object?>;
      final json = toJsonFn.callSync([depth128Xml])! as Map<String, Object?>;
      sw.stop();

      expect(doc['documentElement'], isNotNull);
      expect(json['a'], isNotNull);
      expect(sw.elapsedMilliseconds, lessThan(1000));
    });

    test('超深嵌套 XML（>128 层）在解析期安全报错，不触发 StackOverflowError', () {
      final rt = _createRuntime('xml_deep_nesting');
      final domParser = rt.bindings['DOMParser']! as Map<String, Object?>;
      final parseFromString = domParser['parseFromString']! as ScriptingHostFunction;
      final xmlParser = rt.bindings['XMLParser']! as Map<String, Object?>;
      final toJsonFn = xmlParser['toJSON']! as ScriptingHostFunction;

      final depth129 = '${'<div>' * 129}x${'</div>' * 129}';
      expect(
        () => parseFromString.callSync([depth129, 'text/html']),
        throwsA(isA<FormatException>()),
      );

      final extremeDepth = '${'<a>' * 5000}x${'</a>' * 5000}';
      expect(
        () => toJsonFn.callSync([extremeDepth]),
        throwsA(isA<FormatException>()),
      );
    });

    test('超出最大节点数（>50,000）与最大输入体积（>2 MiB）时安全报错', () {
      final rt = _createRuntime('xml_size_and_nodes');
      final xmlParser = rt.bindings['XMLParser']! as Map<String, Object?>;
      final parseFn = xmlParser['parse']! as ScriptingHostFunction;

      // > 50,000 nodes
      final tooManyNodes = '<r>${'<i/>' * 50005}</r>';
      expect(
        () => parseFn.callSync([tooManyNodes]),
        throwsA(isA<FormatException>()),
      );

      // > 2 MiB input
      final oversized = '<r>${'x' * (2 * 1024 * 1024 + 16)}</r>';
      expect(
        () => parseFn.callSync([oversized]),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('3. UIImage.fromURL / VideoPlaybackController / ShareSheet.presentURL 安全校验 (R34-A3)', () {
    const dangerousUrls = <String>[
      'javascript:alert(1)',
      'file:///etc/passwd',
      'data:text/html,<script>alert(1)</script>',
      'ftp://example.com/a.bin',
      'https://example.com/a\r\nX-Injected: 1',
      'https://example.com/a\u0000b',
      'https://user:pass@example.com/a.png',
      'http://127.0.0.1/secret',
      'http://localhost:8080/internal',
      'http://sub.localhost/internal',
      'http://0.0.0.0/unspec',
      'http://169.254.169.254/latest/meta-data/',
      'http://metadata.google.internal/computeMetadata/v1/',
      'http://printer.local/admin',
      'http://[::1]/loopback',
      'http://[::ffff:127.0.0.1]/mapped',
    ];

    test('UIImage.fromURL 放行合法公网 http(s) 链接，拒绝危险协议/控制字符/SSRF 主机', () async {
      final rt = _createRuntime('uiimage_url');
      final uiImage = rt.bindings['UIImage']! as Map<String, Object?>;
      final fromUrl = uiImage['fromURL']! as ScriptingHostFunction;

      expect(await fromUrl.callAsync(const ['']), isNull);
      expect(await fromUrl.callAsync(const ['   ']), isNull);

      final ok = await fromUrl.callAsync(const ['https://example.com/pic.png']) as Map<String, Object?>?;
      expect(ok, isNotNull);
      expect(ok!['__gb_uiimage__'], isTrue);
      expect(ok['url'], 'https://example.com/pic.png');

      for (final bad in dangerousUrls) {
        await expectLater(
          () => fromUrl.callAsync([bad]),
          throwsArgumentError,
          reason: 'UIImage.fromURL should reject $bad',
        );
      }
    });

    test('VideoPlaybackController.open 校验 URL，seek/setRate/setVolume 过滤 NaN 与 Infinity', () async {
      final rt = _createRuntime('video_ctrl');
      final videoCtor = (rt.bindings['VideoPlaybackController']! as Map<String, Object?>)['__ctor__']!
          as ScriptingHostFunction;
      final ctrl = videoCtor.callSync(const [])! as Map<String, Object?>;
      final open = ctrl['open']! as ScriptingHostFunction;
      final seek = ctrl['seek']! as ScriptingHostFunction;
      final setRate = ctrl['setRate']! as ScriptingHostFunction;
      final setVolume = ctrl['setVolume']! as ScriptingHostFunction;

      for (final bad in dangerousUrls) {
        await expectLater(
          () => open.callAsync([bad]),
          throwsArgumentError,
          reason: 'VideoPlaybackController.open should reject $bad',
        );
        await expectLater(
          () => open.callAsync([<String, Object?>{'url': bad}]),
          throwsArgumentError,
          reason: 'VideoPlaybackController.open(map) should reject $bad',
        );
      }
      expect(ctrl['state'], 'idle');
      expect(ctrl['url'], isNull);

      expect(await open.callAsync(const ['https://example.com/demo.mp4']), isTrue);
      expect(ctrl['state'], 'ready');
      expect(ctrl['url'], 'https://example.com/demo.mp4');

      // Valid finite updates + clamping
      expect(await seek.callAsync(const [12.5]), isTrue);
      expect(ctrl['currentTime'], 12.5);
      expect(await seek.callAsync(const [-5.0]), isTrue);
      expect(ctrl['currentTime'], 0.0);
      expect(await seek.callAsync(const [42.0]), isTrue);

      expect(await setRate.callAsync(const [2.0]), isTrue);
      expect(ctrl['rate'], 2.0);
      expect(await setRate.callAsync(const [10.0]), isTrue);
      expect(ctrl['rate'], 4.0);

      expect(await setVolume.callAsync(const [0.6]), isTrue);
      expect(ctrl['volume'], 0.6);
      expect(await setVolume.callAsync(const [-1.0]), isTrue);
      expect(ctrl['volume'], 0.0);
      expect(await setVolume.callAsync(const [0.8]), isTrue);

      // Non-finite numbers must be rejected and leave state unchanged
      for (final nonFinite in const <double>[
        double.nan,
        double.infinity,
        double.negativeInfinity,
      ]) {
        expect(await seek.callAsync([nonFinite]), isFalse);
        expect(ctrl['currentTime'], 42.0);

        expect(await setRate.callAsync([nonFinite]), isFalse);
        expect(ctrl['rate'], 4.0);

        expect(await setVolume.callAsync([nonFinite]), isFalse);
        expect(ctrl['volume'], 0.8);
      }
    });

    test('ShareSheet.presentURL 拒绝危险/内网链接，并在无原生通道时降级到剪贴板', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      String? copiedText;
      var failClipboard = false;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          if (failClipboard) {
            throw PlatformException(code: 'CLIPBOARD_DENIED', message: 'denied');
          }
          copiedText = (call.arguments as Map)['text'] as String?;
          return null;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final rt = _createRuntime('share_sheet_url');
      final shareSheet = rt.bindings['ShareSheet']! as Map<String, Object?>;
      final presentUrl = shareSheet['presentURL']! as ScriptingHostFunction;

      expect(await presentUrl.callAsync(const ['']), isFalse);
      expect(await presentUrl.callAsync(const ['   ']), isFalse);

      for (final bad in dangerousUrls) {
        await expectLater(
          () => presentUrl.callAsync([bad]),
          throwsArgumentError,
          reason: 'ShareSheet.presentURL should reject $bad',
        );
      }
      expect(copiedText, isNull);

      // Valid public HTTPS URL -> clipboard fallback when hasNativeChannel is false
      expect(
        await presentUrl.callAsync(const ['https://example.com/share?a=1']),
        isTrue,
      );
      expect(copiedText, 'https://example.com/share?a=1');
      expect(rt.toasts.last.$2, ToastTone.ok);

      // Clipboard failure -> graceful false + warn toast
      failClipboard = true;
      expect(
        await presentUrl.callAsync(const ['https://example.com/share2']),
        isFalse,
      );
      expect(rt.toasts.last.$2, ToastTone.warn);
    });
  });
}
