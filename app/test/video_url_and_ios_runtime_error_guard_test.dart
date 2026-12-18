import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');

Widget _wrapVideoApp(Widget child) {
  return ProviderScope(
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
          .toMaterialTheme(),
      home: Scaffold(
        body: SingleChildScrollView(child: child),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
    debugDefaultTargetPlatformOverride = null;
    GrassBagStorage.instance.resetCacheForTest();
  });

  // =========================================================================
  // 1. <VideoPlayer> Dart-layer URL protocol allowlist (R7-S2)
  // =========================================================================
  group('VideoPlayer Dart-layer external URL allowlist', () {
    test('allows valid http/https URLs with non-empty host', () {
      const allowed = <String>[
        'https://cdn.example.com/demo.mp4',
        'http://192.168.1.20:8080/live.m3u8',
        'HTTPS://MEDIA.EXAMPLE.ORG/clip.mp4?token=abc',
        '  https://example.com/trimmed.mp4  ',
        'http://[::1]:8080/stream.mp4',
      ];
      for (final url in allowed) {
        expect(
          ScriptingVNodeRenderer.isAllowedExternalVideoUrl(url),
          isTrue,
          reason: 'Expected valid video URL to be allowed: $url',
        );
      }
    });

    test('blocks disallowed schemes, empty host, empty scheme, and control chars',
        () {
      const blocked = <String?>[
        null,
        '',
        '   ',
        'file:///etc/passwd',
        'file:///var/mobile/Containers/Data/video.mp4',
        'smb://192.168.1.10/share/video.mp4',
        'ssh://root@10.0.0.1/video.mp4',
        'afp://nas.local/media/video.mp4',
        'javascript:alert(1)',
        'JAVASCRIPT:alert(1)',
        'data:video/mp4;base64,AAAA',
        'mailto:ops@example.com',
        'tel:10086',
        'sms:10086',
        'example.com/video.mp4',
        '//example.com/video.mp4',
        '://example.com/video.mp4',
        'https://',
        'http://',
        'https:///path/to/video.mp4',
        'https://:443/video.mp4',
        'https://user@/video.mp4',
        'https:example.com/video.mp4',
        'https://example.com/v.mp4\n',
        'https://example.com/v.mp4\r\n',
        'https://example.com/\tv.mp4',
        'https://example.com/\x00v.mp4',
        'https://example.com/\x7fv.mp4',
        'https://example.com/\u0085v.mp4',
      ];
      for (final url in blocked) {
        expect(
          ScriptingVNodeRenderer.isAllowedExternalVideoUrl(url),
          isFalse,
          reason: 'Expected unsafe video URL to be blocked: $url',
        );
      }
    });

    testWidgets(
        'VideoPlayer allows tapping valid https URL and blocks unsafe URLs at Dart boundary',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final openedUrls = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        if (call.method == 'device.openUrl') {
          final args = call.arguments as Map?;
          openedUrls.add(args?['url']?.toString() ?? '');
          return true;
        }
        return null;
      });

      final engine = ScriptingEngine(
        files: const <String, String>{
          'index.tsx': 'export default function App() { return null; }',
        },
        entryFile: 'index.tsx',
        hostBindingsBuilder: (_) => const <String, Object?>{},
        packageId: 'video_guard_test',
      );
      addTearDown(engine.dispose);

      // 1) Valid https:// URL passes through to native device.openUrl
      const validUrl = 'https://cdn.example.com/stream.mp4';
      await tester.pumpWidget(
        _wrapVideoApp(
          ScriptingVNodeRenderer(
            node: const ScriptingVNode(
              tag: 'VideoPlayer',
              props: <String, dynamic>{'url': validUrl, 'title': '合法视频'},
            ),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('使用系统/外部播放器打开'), findsOneWidget);
      await tester.tap(find.text('使用系统/外部播放器打开'));
      await tester.pump();
      expect(openedUrls, <String>[validUrl]);

      // 2) Unsafe URLs never invoke device.openUrl
      openedUrls.clear();
      const unsafeUrls = <String>[
        'file:///etc/passwd',
        'smb://192.168.1.10/share/a.mp4',
        'ssh://root@10.0.0.1/a.mp4',
        'afp://nas.local/a.mp4',
        'javascript:alert(1)',
        'data:text/html,<script>alert(1)</script>',
        'https://',
        'https://example.com/evil.mp4\n',
      ];
      for (final badUrl in unsafeUrls) {
        await tester.pumpWidget(
          _wrapVideoApp(
            ScriptingVNodeRenderer(
              node: ScriptingVNode(
                tag: 'VideoPlayer',
                props: <String, dynamic>{'url': badUrl, 'title': '非法视频'},
              ),
              engine: engine,
              tier: GrassBagGlassTier.solid,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('使用系统/外部播放器打开'), findsNothing,
            reason: 'Unsafe URL should not expose active external open CTA: $badUrl');
        final blockedLabel = find.text('链接协议受限（仅支持 http/https）');
        expect(blockedLabel, findsOneWidget,
            reason: 'Unsafe URL should show protocol guard hint: $badUrl');
        await tester.tap(blockedLabel);
        await tester.pump();
        expect(openedUrls, isEmpty,
            reason: 'Unsafe URL must never reach device.openUrl: $badUrl');
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;
    });
  });

  // =========================================================================
  // 2. app_state.dart iOS/iPadOS sanitized runtime error passthrough
  // =========================================================================
  group('app_state iOS native runtime error sanitization & passthrough', () {
    test('preserves normalized Chinese diagnostics while stripping local paths',
        () {
      const http404 =
          '远端运行包未就绪或资产不存在（全部下载源均返回 HTTP 404）（版本 ios-runtime-arm64-r2）。请切换下载源或稍后重试。';
      expect(
        GrassBagController.sanitizeIosNativeRuntimeError(http404),
        http404,
      );

      const mirrorTls = '下载源 gh-proxy.org 网络或 TLS 不可达（TLS 握手超时）';
      expect(
        GrassBagController.sanitizeIosNativeRuntimeError(mirrorTls),
        mirrorTls,
      );

      const diskFull = '本地磁盘空间不足（需要约 256 MB，当前可用 120 MB），请清理空间后重试。';
      expect(
        GrassBagController.sanitizeIosNativeRuntimeError(diskFull),
        diskFull,
      );

      const shaMismatch = 'SHA-256 校验未通过（预期 1078e857745d…，实际 deadbeef0000…）';
      expect(
        GrassBagController.sanitizeIosNativeRuntimeError(shaMismatch),
        shaMismatch,
      );

      // Mixed message: strips /var/mobile/... including "Application Support"
      const mixedMobilePath =
          '归档解压失败：无法写入 /var/mobile/Containers/Data/Application/1234-ABCD/Library/Application Support/grassbag-runtime/alpine-rootfs（磁盘空间不足）';
      final cleanedMixed =
          GrassBagController.sanitizeIosNativeRuntimeError(mixedMobilePath);
      expect(cleanedMixed, isNotNull);
      expect(cleanedMixed, contains('归档解压失败'));
      expect(cleanedMixed, contains('磁盘空间不足'));
      expect(cleanedMixed, isNot(contains('/var/mobile')));
      expect(cleanedMixed, isNot(contains('Application Support')));
      expect(cleanedMixed, isNot(contains('grassbag-runtime')));

      // Pure filesystem paths & empty errors collapse to null -> graceful fallback
      for (final sensitive in <Object?>[
        null,
        '',
        '   \n\t  ',
        '/var/mobile/Containers/Data/Application/UUID/Caches/ios-alpine-arm64.gbag',
        '/private/test/runtime-manifest.json',
        '/Users/alice/Library/Caches/part.bin',
        'file:///Users/demo/Library/Application Support/cache.part',
        r'C:\Users\alice\AppData\Local\temp.bin',
        PlatformException(
          code: 'ERR',
          message: '/var/mobile/Containers/Data/secret.json',
        ),
      ]) {
        expect(
          GrassBagController.sanitizeIosNativeRuntimeError(sensitive),
          isNull,
          reason: 'Expected pure path/empty error to sanitize to null: $sensitive',
        );
      }

      expect(
        GrassBagController.resolveIosBootstrapErrorMessage(
          primaryError: '',
          fallbackEngineError: '/private/test/runtime-manifest.json',
        ),
        '请检查网络和可用空间后重试，也可以连接远程电脑。',
      );
    });

    test('bootstrapLocalRuntime surfaces sanitized iOS errors and strips paths',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

      Map<String, Object?> bootstrapReply = const <String, Object?>{};
      String statusEngineError = '';

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        switch (call.method) {
          case 'runtime.bootstrap':
            return bootstrapReply;
          case 'runtime.status':
            return <String, Object?>{
              'localSetupState': 'available',
              'initialized': false,
              'engineError': statusEngineError,
            };
          default:
            return null;
        }
      });

      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      final ctrl = scope.read(appProvider.notifier);

      // Case 1: Readable HTTP 404 from res['error'] is surfaced verbatim
      const readable404 =
          '远端运行包未就绪或资产不存在（全部下载源均返回 HTTP 404）（版本 ios-runtime-arm64-r2）。请切换下载源或稍后重试。';
      bootstrapReply = const <String, Object?>{'ok': false, 'error': readable404};
      statusEngineError = '';
      await ctrl.bootstrapLocalRuntime();
      expect(scope.read(appProvider).recentErrors.first.detail, readable404);
      expect(scope.read(appProvider).toast?.detail, readable404);

      // Case 2: Path-only res['error'] falls back to readable engineError (mirror TLS)
      const mirrorErr = '下载源 gh-proxy.org 网络或 TLS 不可达（连接超时）';
      bootstrapReply = const <String, Object?>{
        'ok': false,
        'error': '/var/mobile/Containers/Data/Application/UUID/Caches/pkg.gbag',
      };
      statusEngineError = mirrorErr;
      await ctrl.bootstrapLocalRuntime();
      expect(scope.read(appProvider).recentErrors.first.detail, mirrorErr);
      expect(
        scope.read(appProvider).recentErrors.first.detail,
        isNot(contains('/var/mobile')),
      );

      // Case 3: Mixed error with /var/mobile/... strips path and preserves reason
      bootstrapReply = const <String, Object?>{
        'ok': false,
        'error':
            '未找到运行时归档文件：/var/mobile/Containers/Data/Application/UUID/Caches/ios-alpine-arm64.gbag',
      };
      statusEngineError = '';
      await ctrl.bootstrapLocalRuntime();
      final mixedDetail = scope.read(appProvider).recentErrors.first.detail;
      expect(mixedDetail, contains('未找到运行时归档文件'));
      expect(mixedDetail, isNot(contains('/var/mobile')));

      // Case 4: Empty res['error'] + private-path engineError -> calm fallback
      bootstrapReply = const <String, Object?>{'ok': false, 'error': ''};
      statusEngineError = '/private/test/runtime-manifest.json';
      await ctrl.bootstrapLocalRuntime();
      expect(
        scope.read(appProvider).recentErrors.first.detail,
        '请检查网络和可用空间后重试，也可以连接远程电脑。',
      );
    });
  });

  // =========================================================================
  // 3. grassbag_sheets.dart removes dead ghfast.top & uses gh-proxy.org
  // =========================================================================
  group('grassbag_sheets.dart mirror preset & copy hygiene', () {
    test('grassbag_sheets.dart contains no dead ghfast.top or hardcoded DSH copy',
        () {
      final file = File('lib/ui/common/grassbag_sheets.dart');
      expect(file.existsSync(), isTrue);
      final source = file.readAsStringSync();
      expect(source, isNot(contains('ghfast.top')));
      expect(source, contains('https://gh-proxy.org'));
      expect(source, isNot(contains('Node 24 和 DSH')));
    });

    testWidgets('showRuntimeMirrorSheet preset 线路二 applies https://gh-proxy.org',
        (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      final savedMirrors = <String>[];
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(_nativeChannel, (call) async {
        switch (call.method) {
          case 'runtime.status':
            return <String, Object?>{
              'localSetupState': 'available',
              'initialized': false,
              'runtimeReleaseTag': 'ios-runtime-arm64-r2',
              'customRuntimeMirrorUrl':
                  savedMirrors.isEmpty ? '' : savedMirrors.last,
            };
          case 'runtime.setRuntimeMirror':
            final url = ((call.arguments as Map?)?['url']?.toString() ?? '').trim();
            savedMirrors.add(url);
            return <String, Object?>{
              'ok': true,
              'customRuntimeMirrorUrl': url,
              'url': url,
            };
          default:
            return null;
        }
      });

      final scope = ProviderContainer();
      addTearDown(scope.dispose);
      scope.read(appProvider.notifier).setGlassTier(GrassBagGlassTier.solid);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: scope,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
                .toMaterialTheme(),
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => Center(
                  child: TextButton(
                    onPressed: () => showRuntimeMirrorSheet(context, ref),
                    child: const Text('打开下载源'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('打开下载源'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.text('运行环境下载源'), findsOneWidget);
      expect(find.text('线路二'), findsOneWidget);
      await tester.tap(find.text('线路二'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(savedMirrors, <String>['https://gh-proxy.org']);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
      debugDefaultTargetPlatformOverride = null;
    });
  });
}
