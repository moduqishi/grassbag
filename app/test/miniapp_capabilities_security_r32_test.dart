import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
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

class _TrackingScheduleController extends GrassBagController {
  final List<String> triggeredScheduleIds = <String>[];

  @override
  Future<void> runScheduleNow(String id) async {
    triggeredScheduleIds.add(id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const nativeChannel = MethodChannel('dev.grassbag/native');
  final nativeCalls = <MethodCall>[];

  setUp(() {
    nativeCalls.clear();
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppPermissionManager.instance.resetForTest();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, (MethodCall call) async {
      nativeCalls.add(call);
      if (call.method == 'audio.play') {
        return <String, Object?>{'ok': true};
      }
      if (call.method == 'device.openUrl') {
        return true;
      }
      return null;
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(nativeChannel, null);
  });

  group('R32-A3: Audio.play security hardening', () {
    test('blocks remote http(s) URL without network permission', () async {
      final appId = 'r32_audio_no_net_${DateTime.now().microsecondsSinceEpoch}';
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async => false,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final audio = bindings['AudioPlayer']! as Map<String, Object?>;
      final play = audio['play']! as ScriptingCallable;

      await expectLater(
        play.callAsync(const ['https://cdn.example.com/sound.mp3']),
        throwsA(isA<StateError>()),
      );
      expect(nativeCalls, isEmpty);
    });

    test('blocks SSRF restricted hosts, userInfo, backslashes, and control chars', () async {
      final appId = 'r32_audio_ssrf_${DateTime.now().microsecondsSinceEpoch}';
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.network,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final audio = bindings['AudioPlayer']! as Map<String, Object?>;
      final play = audio['play']! as ScriptingCallable;

      const blockedUrls = <String>[
        'http://127.0.0.1/secret.mp3',
        'http://127.1/secret.mp3',
        'http://0177.0.0.1/secret.mp3',
        'http://0x7f000001/secret.mp3',
        'http://169.254.169.254/latest/meta-data/',
        'http://metadata.google.internal/computeMetadata/v1/',
        'http://[::1]/secret.mp3',
        'http://[::ffff:127.0.0.1]/secret.mp3',
        'http://[64:ff9b::127.0.0.1]/secret.mp3',
        'http://localhost:8080/audio.wav',
        'http://printer.local/beep.mp3',
        'https://user:pass@cdn.example.com/sound.mp3',
        'https://@cdn.example.com/sound.mp3',
        r'https://cdn.example.com\evil.mp3',
        'https://cdn.example.com/sound.mp3\r\nX-Inject: 1',
      ];

      for (final url in blockedUrls) {
        await expectLater(
          play.callAsync(<Object?>[url]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected Audio.play to reject "$url"',
        );
      }
      expect(nativeCalls, isEmpty);
    });

    test('blocks file://, outside absolute paths, path traversal, and symlink escape', () async {
      final appId = 'r32_audio_path_${DateTime.now().microsecondsSinceEpoch}';
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final audio = bindings['AudioPlayer']! as Map<String, Object?>;
      final play = audio['play']! as ScriptingCallable;

      final root = bridge.sandbox.rootPath;
      final blockedPaths = <String>[
        'file:///etc/passwd',
        'FILE://$root/beep.mp3',
        '/etc/passwd',
        '/tmp/outside_audio.mp3',
        '${root}_evil/beep.mp3',
        '../outside.mp3',
        '../../etc/passwd',
        'audio/../../../etc/passwd',
        r'..\..\etc\passwd',
        '$root/../other_app/secret.mp3',
        'audio.mp3\u0000.wav',
      ];

      for (final path in blockedPaths) {
        await expectLater(
          play.callAsync(<Object?>[path]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected Audio.play to reject local path "$path"',
        );
      }

      // Symlink escape inside sandbox must also fail closed.
      final outsideDir = Directory.systemTemp.createTempSync('r32_audio_outside_');
      addTearDown(() {
        if (outsideDir.existsSync()) outsideDir.deleteSync(recursive: true);
      });
      final outsideFile = File('${outsideDir.path}/secret.mp3')
        ..writeAsBytesSync(const <int>[1, 2, 3]);
      Directory(root).createSync(recursive: true);
      final escapedLink = Link('$root/escape.mp3')..createSync(outsideFile.path);
      expect(escapedLink.existsSync(), isTrue);

      await expectLater(
        play.callAsync(const ['escape.mp3']),
        throwsA(isA<FileSystemException>()),
      );
      expect(nativeCalls, isEmpty);
    });

    test('allows valid remote public URL, sandbox local path, and data:audio URL', () async {
      final appId = 'r32_audio_ok_${DateTime.now().microsecondsSinceEpoch}';
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.network,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final audio = bindings['AudioPlayer']! as Map<String, Object?>;
      final play = audio['play']! as ScriptingCallable;

      // 1. Valid remote public URL
      expect(
        await play.callAsync(const ['https://cdn.example.com/sound.mp3', 0.6]),
        isTrue,
      );
      expect(nativeCalls.last.method, 'audio.play');
      expect(
        (nativeCalls.last.arguments as Map)['source'],
        'https://cdn.example.com/sound.mp3',
      );

      // 2. Valid relative sandbox path
      expect(await play.callAsync(const ['audio/beep.mp3']), isTrue);
      final expectedLocal = '${bridge.sandbox.rootPath}/audio/beep.mp3';
      expect((nativeCalls.last.arguments as Map)['source'], expectedLocal);

      // 3. Valid absolute path within sandbox.rootPath
      expect(await play.callAsync(<Object?>[expectedLocal]), isTrue);
      expect((nativeCalls.last.arguments as Map)['source'], expectedLocal);

      // 4. Valid inline data:audio URL
      const dataUrl = 'data:audio/wav;base64,UklGRg==';
      expect(await play.callAsync(const [dataUrl]), isTrue);
      expect((nativeCalls.last.arguments as Map)['source'], dataUrl);
    });
  });

  group('R32-A3: Shortcuts.run security hardening', () {
    test('blocks external URL when browser permission denied or URL malformed', () async {
      final appId = 'r32_shortcuts_url_${DateTime.now().microsecondsSinceEpoch}';
      var allowBrowser = false;
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.browser && allowBrowser,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final shortcuts = bindings['Shortcuts']! as Map<String, Object?>;
      final run = shortcuts['run']! as ScriptingCallable;

      // Denied browser permission
      await expectLater(
        run.callAsync(const ['https://example.com/docs']),
        throwsA(isA<StateError>()),
      );
      expect(nativeCalls, isEmpty);

      // Malformed / unsafe URLs rejected even when browser permission granted
      allowBrowser = true;
      for (final badUrl in const <String>[
        'https://user:pass@example.com/',
        r'https://example.com\@evil.com/',
        'https://example.com/a\r\nb',
        'https://',
      ]) {
        await expectLater(
          run.callAsync(<Object?>[badUrl]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected Shortcuts.run to reject "$badUrl"',
        );
      }
      expect(nativeCalls, isEmpty);

      // Valid URL succeeds with browser permission
      expect(await run.callAsync(const ['https://example.com/docs']), isTrue);
      expect(nativeCalls.single.method, 'device.openUrl');
      expect(
        (nativeCalls.single.arguments as Map)['url'],
        'https://example.com/docs',
      );
    });

    test('blocks zero-permission host schedule trigger and allows with automation grant', () async {
      final container = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) => _TrackingScheduleController()),
        ],
      );
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier) as _TrackingScheduleController;
      ctrl.state = ctrl.state.copyWith(
        schedules: const <ScheduleTaskRecord>[
          ScheduleTaskRecord(
            id: 'sched-nightly',
            name: 'Nightly Backup',
            cronExpr: '0 2 * * *',
            humanSchedule: '每天 02:00',
            timezone: 'UTC',
            prompt: 'backup',
            enabled: true,
          ),
        ],
      );

      final appId = 'r32_shortcuts_sched_${DateTime.now().microsecondsSinceEpoch}';
      var allowAutomation = false;
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        readAppState: () => container.read(appProvider),
        readAppController: () => ctrl,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.automation && allowAutomation,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final shortcuts = bindings['Shortcuts']! as Map<String, Object?>;
      final run = shortcuts['run']! as ScriptingCallable;

      // Without automation permission -> blocked
      await expectLater(
        run.callAsync(const ['Nightly Backup']),
        throwsA(isA<StateError>()),
      );
      expect(ctrl.triggeredScheduleIds, isEmpty);

      // With automation permission -> allowed
      allowAutomation = true;
      expect(await run.callAsync(const ['Nightly Backup']), isTrue);
      expect(ctrl.triggeredScheduleIds, equals(const <String>['sched-nightly']));
    });

    test('blocks zero-permission shortcuts:// launch on iOS/macOS and allows with automation grant', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

      final appId = 'r32_shortcuts_ios_${DateTime.now().microsecondsSinceEpoch}';
      var allowAutomation = false;
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.automation && allowAutomation,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final shortcuts = bindings['Shortcuts']! as Map<String, Object?>;
      final run = shortcuts['run']! as ScriptingCallable;

      await expectLater(
        run.callAsync(const ['Morning Routine', 'hello']),
        throwsA(isA<StateError>()),
      );
      expect(nativeCalls, isEmpty);

      allowAutomation = true;
      expect(await run.callAsync(const ['Morning Routine', 'hello']), isTrue);
      expect(nativeCalls.single.method, 'device.openUrl');
      final openedUrl = (nativeCalls.single.arguments as Map)['url'] as String;
      expect(openedUrl, startsWith('shortcuts://run-shortcut?'));
      expect(openedUrl, contains('name=Morning+Routine'));
    });
  });

  group('R32-A3: QuickLook.preview security hardening', () {
    test('blocks remote URL without network permission or on SSRF targets', () async {
      final appId = 'r32_ql_remote_${DateTime.now().microsecondsSinceEpoch}';
      var allowNetwork = false;
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.network && allowNetwork,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final quickLook = bindings['QuickLook']! as Map<String, Object?>;
      final previewUrl = quickLook['previewURL']! as ScriptingCallable;

      // Without network permission -> blocked
      await expectLater(
        previewUrl.callAsync(const ['https://example.com/report']),
        throwsA(isA<StateError>()),
      );
      expect(engine.hasPresentedModal, isFalse);

      // With network permission, SSRF and malformed URLs are still blocked
      allowNetwork = true;
      for (final badUrl in const <String>[
        'http://127.0.0.1/admin',
        'http://127.1/admin',
        'http://169.254.169.254/latest/meta-data/',
        'http://metadata.google.internal/',
        'http://[::ffff:127.0.0.1]/',
        'https://user:pass@example.com/report',
        r'https://example.com\evil',
      ]) {
        await expectLater(
          previewUrl.callAsync(<Object?>[badUrl]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected QuickLook.previewURL to reject "$badUrl"',
        );
      }
      expect(engine.hasPresentedModal, isFalse);

      // Valid remote public URL presents WebView
      final pending = previewUrl.callAsync(const ['https://example.com/report']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.hasPresentedModal, isTrue);
      expect(engine.activeVNode?.tag, 'WebView');
      expect(engine.activeVNode?.props['url'], 'https://example.com/report');
      engine.dismissPresented();
      expect(await pending, isTrue);
    });

    test('blocks local image path outside sandbox and allows normalized sandbox image', () async {
      final appId = 'r32_ql_img_${DateTime.now().microsecondsSinceEpoch}';
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final quickLook = bindings['QuickLook']! as Map<String, Object?>;
      final previewFile = quickLook['previewFile']! as ScriptingCallable;

      final root = bridge.sandbox.rootPath;
      for (final badPath in <String>[
        '/etc/secret.png',
        'file:///etc/secret.png',
        '../../secret.jpg',
        '${root}_evil/pic.webp',
        '$root/../other/pic.gif',
      ]) {
        await expectLater(
          previewFile.callAsync(<Object?>[badPath]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected QuickLook.previewFile to reject "$badPath"',
        );
      }
      expect(engine.hasPresentedModal, isFalse);

      // Valid relative sandbox image path is normalized and rendered
      final pending = previewFile.callAsync(const ['images/chart.png']);
      await Future<void>.delayed(Duration.zero);
      expect(engine.hasPresentedModal, isTrue);
      expect(engine.activeVNode?.tag, 'Image');
      expect(engine.activeVNode?.props['filePath'], '$root/images/chart.png');
      engine.dismissPresented();
      expect(await pending, isTrue);
    });
  });

  group('R32-A3: Safari.openURL security hardening', () {
    test('rejects malformed URLs, userInfo, backslashes, control chars, and non-http schemes', () async {
      final appId = 'r32_safari_${DateTime.now().microsecondsSinceEpoch}';
      var allowBrowser = true;
      final bridge = MiniAppHostBridge(
        package: _makePkg(appId),
        persistKv: false,
        permissionOverrideForTest: (perm, _) async =>
            perm == GbMiniAppPermission.browser && allowBrowser,
      );
      addTearDown(() => _cleanupSandbox(bridge));

      final engine = ScriptingEngine(
        files: bridge.package.files,
        entryFile: bridge.package.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      addTearDown(engine.dispose);

      final bindings = bridge.buildBindings(engine);
      final safari = bindings['Safari']! as Map<String, Object?>;
      final openUrl = safari['openURL']! as ScriptingCallable;

      const blockedUrls = <String>[
        '',
        'javascript:alert(1)',
        'file:///etc/passwd',
        'ftp://example.com/file',
        'https://',
        'http://[::1::2]/',
        'https://user:pass@example.com/',
        'https://@example.com/',
        r'https://example.com\@evil.com/',
        'https://example.com/path\r\nHeader: bad',
        'https://example.com/path\u0000',
      ];

      for (final badUrl in blockedUrls) {
        await expectLater(
          openUrl.callAsync(<Object?>[badUrl]),
          throwsA(isA<ArgumentError>()),
          reason: 'Expected Safari.openURL to reject "$badUrl"',
        );
      }
      expect(nativeCalls, isEmpty);

      // Browser permission denied
      allowBrowser = false;
      await expectLater(
        openUrl.callAsync(const ['https://example.com/ok']),
        throwsA(isA<StateError>()),
      );
      expect(nativeCalls, isEmpty);

      // Valid URL succeeds
      allowBrowser = true;
      expect(
        await openUrl.callAsync(const ['https://example.com/guide?tab=1']),
        isTrue,
      );
      expect(nativeCalls.single.method, 'device.openUrl');
      expect(
        (nativeCalls.single.arguments as Map)['url'],
        'https://example.com/guide?tab=1',
      );
    });
  });
}
