import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _native = MethodChannel('dev.grassbag/native');
const _privateDiagnostic = '/private/test/runtime-manifest.json';

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 460));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    GrassBagStorage.instance.resetCacheForTest();
  });

  Future<GrassBagController> launch(
    WidgetTester tester,
    Map<String, Object> Function() status,
    List<String> actions, {
    Size size = const Size(390, 844),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_native, (call) async {
      if (call.method == 'runtime.status') return status();
      if ({
        'runtime.bootstrap',
        'runtime.startEngine',
        'runtime.restartEngine',
      }.contains(call.method)) {
        actions.add(call.method);
        return {'ok': false, 'error': 'fixture: not a real download'};
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(_native, null));
    final scope = ProviderContainer();
    addTearDown(scope.dispose);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: const OnboardingPage(isFirstLaunch: true),
      ),
    ));
    await _settle(tester);
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _settle(tester);
    await tester.tap(find.text('开始配置'));
    await _settle(tester);
    return ctrl;
  }

  Future<void> finish(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
    debugDefaultTargetPlatformOverride = null;
  }

  testWidgets(
      'unsupported iPhone cannot enter download but can retain remote draft',
      (tester) async {
    final actions = <String>[];
    final ctrl = await launch(
        tester,
        () => {
              'localSetupState': 'os_unsupported',
              'minimumLocalOsMajor': 17,
              'sdkInt': 16,
              'engineError': _privateDiagnostic,
              'runtimeDownloadBytes': 128 * 1024 * 1024,
              'isMeteredNetwork': true,
            },
        actions);

    expect(find.text('系统版本不支持本机运行'), findsOneWidget);
    expect(find.textContaining('17 或更高版本'), findsOneWidget);
    expect(find.textContaining(_privateDiagnostic), findsNothing);
    expect(find.textContaining('下载并部署'), findsNothing);
    expect(find.text('推荐'), findsNothing);
    expect(find.text('改用远程连接'), findsOneWidget);
    await tester.ensureVisible(find.text('改用远程连接'));
    await tester.tap(find.text('改用远程连接'));
    await _settle(tester);

    final address = find.byType(EditableText).first;
    await tester.enterText(address, 'http://192.0.2.10:3080');
    await _settle(tester);
    await tester.tap(find.text('本机独立运行'));
    await _settle(tester);
    await tester.ensureVisible(find.text('改用远程连接'));
    await tester.tap(find.text('改用远程连接'));
    await _settle(tester);
    expect(tester.widget<EditableText>(address).controller.text,
        'http://192.0.2.10:3080');
    expect(ctrl.state.activeHostId, 'local');
    expect(actions, isEmpty);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets('missing component and manifest are distinct on iPad',
      (tester) async {
    final actions = <String>[];
    var code = 'host_unavailable';
    final ctrl = await launch(
        tester,
        () => {
              'localSetupState': code,
              'engineError': _privateDiagnostic,
              'runtimeDownloadBytes': 128 * 1024 * 1024,
            },
        actions,
        size: const Size(820, 1180));
    expect(find.text('当前安装包不支持本机运行'), findsOneWidget);
    expect(find.textContaining(_privateDiagnostic), findsNothing);
    expect(find.text('切换镜像'), findsNothing);

    code = 'manifest_missing';
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _settle(tester);
    expect(find.text('安装包缺少校验信息'), findsOneWidget);
    expect(find.textContaining('下载并部署'), findsNothing);
    expect(find.text('改用远程连接'), findsOneWidget);
    expect(actions, isEmpty);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets(
      'unknown status can be rechecked; a supported transfer can be retried',
      (tester) async {
    final actions = <String>[];
    var status = <String, Object>{
      'runtimeDownloadBytes': 128 * 1024 * 1024,
    };
    final ctrl = await launch(tester, () => status, actions);
    expect(find.text('暂无法确认本机环境'), findsOneWidget);
    expect(find.textContaining('下载并部署'), findsNothing);

    status = {
      'localSetupState': 'available',
      'runtimeTotalBytes': 128 * 1024 * 1024,
      'runtimeDownloadBytes': 128 * 1024 * 1024,
      'isMeteredNetwork': false,
    };
    await tester.ensureVisible(find.text('重新检查本机环境'));
    await tester.tap(find.text('重新检查本机环境'));
    await _settle(tester);
    expect(find.textContaining('下载并部署'), findsOneWidget);
    expect(actions, isEmpty);

    status = {...status, 'engineError': _privateDiagnostic};
    await ctrl.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _settle(tester);
    expect(find.text('本机环境部署失败'), findsOneWidget);
    expect(find.textContaining(_privateDiagnostic), findsNothing);
    final retry = find.text('重试部署');
    expect(retry, findsOneWidget);
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await _settle(tester);
    expect(actions, ['runtime.bootstrap']);
    expect(find.textContaining(_privateDiagnostic), findsNothing);
    expect(
      ctrl.state.recentErrors.every((e) => !e.detail.contains(_privateDiagnostic)),
      isTrue,
    );
    expect(tester.takeException(), isNull);
    await finish(tester);
  });

  testWidgets(
      'a blocker that arrives during download confirmation cannot start a transfer',
      (tester) async {
    final actions = <String>[];
    var status = <String, Object>{
      'localSetupState': 'available',
      'runtimeTotalBytes': 128 * 1024 * 1024,
      'runtimeDownloadBytes': 128 * 1024 * 1024,
      'isMeteredNetwork': true,
    };
    await launch(tester, () => status, actions);
    final download = find.textContaining('下载并部署');
    await tester.ensureVisible(download);
    await tester.tap(download);
    await _settle(tester);
    expect(find.text('当前网络按流量计费'), findsOneWidget);
    status = {...status, 'localSetupState': 'manifest_missing'};
    await tester.tap(find.text('下载并部署').last);
    await _settle(tester);
    expect(find.text('安装包缺少校验信息'), findsOneWidget);
    expect(find.text('改用远程连接'), findsOneWidget);
    expect(actions, isEmpty);
    expect(tester.takeException(), isNull);
    await finish(tester);
  });
}
