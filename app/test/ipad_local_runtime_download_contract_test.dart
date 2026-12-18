import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 460));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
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

  test('sanitizeIosRuntimeErrorMessage keeps readable diagnostics and hides local paths', () {
    expect(
      sanitizeIosRuntimeErrorMessage(
        '远端运行包未就绪或资产不存在（全部下载源均返回 HTTP 404）（版本 ios-runtime-arm64-r1）。请切换下载源或稍后重试。',
      ),
      contains('HTTP 404'),
    );
    expect(sanitizeIosRuntimeErrorMessage(''), isNull);
    expect(sanitizeIosRuntimeErrorMessage('/private/test/runtime-manifest.json'), isNull);
    expect(sanitizeIosRuntimeErrorMessage('failed reading /var/mobile/Containers/Data/app.bin'), isNull);
    expect(sanitizeIosRuntimeErrorMessage('file:///Users/demo/cache.part'), isNull);
  });

  testWidgets(
      'iPad onboarding surfaces readable HTTP 404 error classification and prominent mirror switcher',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(820, 1180);
    addTearDown(tester.view.reset);

    const readable404 =
        '远端运行包未就绪或资产不存在（全部下载源均返回 HTTP 404）（版本 ios-runtime-arm64-r1）。请切换下载源或稍后重试。';
    var savedMirror = '';

    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_nativeChannel, (call) async {
      switch (call.method) {
        case 'runtime.status':
          return <String, Object?>{
            'localSetupState': 'available',
            'initialized': false,
            'hasBundledRuntimePayloads': false,
            'runtimeDelivery': 'remote',
            'runtimeReleaseTag': 'ios-runtime-arm64-r1',
            'runtimeTotalBytes': 145505306,
            'runtimeDownloadBytes': 145505306,
            'customRuntimeMirrorUrl': savedMirror,
            'engineError': readable404,
            'isMeteredNetwork': false,
          };
        case 'runtime.setRuntimeMirror':
          final args = call.arguments as Map?;
          final url = (args?['url']?.toString() ?? '').trim();
          savedMirror = url;
          return <String, Object?>{
            'ok': true,
            'customRuntimeMirrorUrl': url,
            'url': url,
          };
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_nativeChannel, null));

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: const OnboardingPage(isFirstLaunch: true),
      ),
    ));
    await _settle(tester);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _settle(tester);
    await tester.tap(find.text('开始配置'));
    await _settle(tester);

    expect(find.text('本机环境部署失败'), findsOneWidget);
    expect(find.text(readable404), findsOneWidget);
    expect(find.text('重试部署'), findsOneWidget);
    expect(find.text('切换下载源'), findsOneWidget);

    await tester.ensureVisible(find.text('切换下载源'));
    await tester.tap(find.text('切换下载源'));
    await _settle(tester);
    expect(find.text('运行环境下载源'), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('ChatEmptyState shows Alpine 3.21 · NodeMobile 24 on iPad instead of Ubuntu',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(820, 1180);
    addTearDown(tester.view.reset);

    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_nativeChannel, (call) async {
      if (call.method == 'runtime.status') {
        return <String, Object?>{
          'localSetupState': 'available',
          'initialized': false,
          'hasBundledRuntimePayloads': false,
          'runtimeDelivery': 'remote',
          'runtimeReleaseTag': 'ios-runtime-arm64-r1',
          'dshBootstrapVersion': '0.3.0-rc.2',
          'runtimeTotalBytes': 145505306,
          'runtimeDownloadBytes': 145505306,
          'isMeteredNetwork': false,
        };
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_nativeChannel, null));

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
        home: Scaffold(
          body: ChatEmptyState(
            onSuggestionTap: (_) {},
          ),
        ),
      ),
    ));
    await _settle(tester);

    expect(find.textContaining('Alpine 3.21 · NodeMobile 24'), findsOneWidget);
    expect(find.textContaining('Ubuntu 24.04'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  });

  test('iOS setLocalRuntimeMirrorUrl & cancelLocalRuntimeBootstrap match updated native contracts',
      () async {
    var currentMirror = '';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_nativeChannel, (call) async {
      switch (call.method) {
        case 'runtime.setRuntimeMirror':
          final url = ((call.arguments as Map?)?['url']?.toString() ?? '').trim();
          if (url.startsWith('http://example.com')) {
            return <String, Object?>{
              'ok': false,
              'error': '公网镜像必须使用 https:// 加密协议',
              'customRuntimeMirrorUrl': currentMirror,
              'url': currentMirror,
            };
          }
          currentMirror = url;
          return <String, Object?>{
            'ok': true,
            'customRuntimeMirrorUrl': url,
            'url': url,
          };
        case 'runtime.cancelBootstrap':
          return <String, Object?>{
            'ok': true,
            'cancelling': true,
            'kind': 'bootstrap',
            'cancelled': true,
          };
        case 'runtime.status':
          return <String, Object?>{
            'localSetupState': 'available',
            'initialized': false,
            'customRuntimeMirrorUrl': currentMirror,
          };
        default:
          return null;
      }
    });

    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);

    final rejected = await ctrl.setLocalRuntimeMirrorUrl('http://example.com/mirror');
    expect(rejected, contains('https://'));

    final accepted = await ctrl.setLocalRuntimeMirrorUrl('https://gh-proxy.org');
    expect(accepted, isNull);
    expect(scope.read(appProvider).toast?.text, '已保存自定义运行环境下载源');

    await ctrl.cancelLocalRuntimeBootstrap();
    expect(scope.read(appProvider).toast?.text, contains('正在暂停下载'));
  });
}
