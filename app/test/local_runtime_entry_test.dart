import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/services/app_update_transport.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/permissions_center_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

const _channel = MethodChannel('dev.grassbag/native');
const _events = MethodChannel('dev.grassbag/native_events');
const _download = '下载部署';
const _draftFailure = ValueKey('ordinary-draft-save-warning');
const _status = <String, Object>{
  'initialized': false,
  'engineRunning': false,
  'hasBundledRuntimePayloads': false,
  'runtimeDownloadBytes': 188 * 1024 * 1024,
  'isMeteredNetwork': true,
};

class _RefuseDraft extends InMemorySharedPreferencesStore {
  _RefuseDraft() : super.empty();

  @override
  Future<bool> setValue(String type, String key, Object value) async {
    if (key == 'flutter.grassbag_host_contexts_v1') return false;
    return super.setValue(type, key, value);
  }
}

class _Local {
  final calls = <String>[];
  final mirrorUrls = <String>[];
  bool rejectMirror = false;
  late var bootstrap = Completer<Object?>();
  late final engine = Completer<Object?>();
  Map<String, Object> status = _status;
  Completer<Object?>? slowStatus;
  bool admitBootstrap = true;
  Future<void> Function(String, int, String, bool)? progress;
  int checks = 0;
  int rebuildReads = 0;
  int networkEvents = 0;
  Map<String, Object>? rebuild;
  final rebuilds = <String>[];

  Future<Object?> handle(MethodCall call) async {
    if (call.method == 'runtime.setRuntimeMirror') {
      final url = call.arguments['url'] as String;
      if (rejectMirror) return {'ok': false, 'error': '下载源设置不可写'};
      mirrorUrls.add(url);
      status = {...status, 'customRuntimeMirrorUrl': url};
      return {'ok': true, 'customRuntimeMirrorUrl': url};
    }
    if (call.method == 'device.localIps') {
      networkEvents++;
      return ['127.0.0.1'];
    }
    if (call.method == 'runtime.rebuildContainer') {
      rebuilds.add(call.arguments['rebuildToken'] as String);
      return bootstrap.future;
    }
    if (call.method == 'runtime.status' && call.arguments?['forRebuild'] == true) {
      rebuildReads++;
      if (slowStatus != null) return slowStatus!.future;
      return rebuild;
    }
    if (call.method == 'runtime.status') {
      checks++;
      if (slowStatus != null) return slowStatus!.future;
      return status;
    }
    if (call.method == 'runtime.bootstrap') {
      calls.add(call.method);
      if (!admitBootstrap) return bootstrap.future;
      // Match Android: only an admitted operation emits layout and terminal
      // progress. The MethodChannel reply is not the owner of the progress row.
      await progress?.call('layout', 2, '检查设备架构、网络与存储空间…',
          status['hasBundledRuntimePayloads'] != true);
      final result = await bootstrap.future;
      final res = result is Map ? result : const {};
      final stage = res['ok'] == true ? 'ready' :
          res['cancelled'] == true ? 'cancelled' : 'error';
      await progress?.call(stage, stage == 'ready' ? 100 : 0, stage, false);
      return result;
    }
    if (call.method == 'runtime.restartEngine') {
      calls.add(call.method);
      return engine.future;
    }
    if (call.method == 'runtime.cancelBootstrap' && status['slotExtracted'] == true) {
      calls.add(call.method);
      return {'ok': true, 'cancelling': true, 'kind': 'dsh-upgrade'};
    }
    if (call.method == 'runtime.cancelBootstrap' ||
        call.method == 'runtime.startEngine' ||
        call.method == 'runtime.ensureHealthy') {
      calls.add(call.method);
      return {'ok': true};
    }
    return null;
  }
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  for (final ms in [17, 35, 80, 175, 240, 450, 650]) {
    await tester.pump(Duration(milliseconds: ms));
  }
  expect(tester.takeException(), isNull);
}

Future<GrassBagController> _app(
  WidgetTester tester,
  _Local local, {
  Size size = const Size(412, 915),
  double scale = 1,
  bool dark = false,
  bool manageEvents = true,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 24);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 24);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_channel, local.handle);
  addTearDown(() => messenger.setMockMethodCallHandler(_channel, null));
  final native = GrassBagNativeBridge.instance;
  if (manageEvents) {
    native.resetEventStream();
    messenger.setMockMethodCallHandler(_events, (_) async => null);
    addTearDown(() {
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, null);
    });
  }
  local.progress = (stage, percent, message, canCancel) =>
      messenger.handlePlatformMessage(
        _events.name,
        _events.codec.encodeSuccessEnvelope({
          'type': 'runtime_progress',
          'data': {'stage': stage, 'percent': percent, 'message': message, 'canCancel': canCancel},
        }),
        (_) {},
      );
  await native.getRuntimeStatus();

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(GrassBagGlassTier.solid);
  await tester.pumpWidget(UncontrolledProviderScope(
      container: container, child: const GrassBagApp(skipLaunchGate: true)));
  await _pump(tester);
  ctrl.setDark(dark);
  ctrl.state = ctrl.state.copyWith(
    nativeStatusHydrated: true,
    nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
    connectionPhase: ConnectionPhase.disconnected,
  );
  await _pump(tester);
  return ctrl;
}

Future<void> _type(WidgetTester tester, {double keyboard = 336}) async {
  await tester.enterText(find.byType(EditableText).first, '检查这份布局');
  tester.view.padding = const FakeViewPadding(top: 44);
  for (final frame in [.18, .48, .77, 1.0]) {
    tester.view.viewInsets = FakeViewPadding(bottom: keyboard * frame);
    await tester.pump(const Duration(milliseconds: 55));
  }
  await _pump(tester);
  await _pump(tester);
}

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 3));
}

Finder _primary(String label) =>
    find.ancestor(of: find.text(label), matching: find.byType(GrassBagPrimaryGlassButton));

Finder _side(Finder child) => find.descendant(of: find.byType(SessionsSidebar), matching: child);
Finder _caption(String label) => _side(find.text(label));
Future<void> _openDrawer(WidgetTester t) async {
  await _pump(t);
  await t.tap(find.byTooltip('打开侧边栏'));
  await _pump(t);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Local local;
  late SharedPreferencesStorePlatform store;
  setUp(() {
    store = SharedPreferencesStorePlatform.instance;
    SharedPreferencesStorePlatform.instance = _RefuseDraft();
    SharedPreferences.resetStatic();
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    local = _Local();
  });
  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    SharedPreferences.resetStatic();
    GrassBagStorage.instance.resetCacheForTest();
    SharedPreferencesStorePlatform.instance = store;
  });

  const cachedFiles = {
    'runtimeTotalBytes': 220 * 1024 * 1024,
    'runtimeDownloadBytes': 0,
    'hasPartialDownload': true,
  };

  test('runtime estimates distinguish complete bytes, unknown metadata and partial downloads', () {
    final cached = NativeRuntimeStatus.fromMap(cachedFiles);
    expect(cached.cachedRuntimePendingVerification, isTrue);
    expect(cached.requiresOnlineDownload, isFalse);
    expect(cached.runtimeDownloadSummary, '已缓存，待校验');
    expect(cached.copyWith().cachedRuntimePendingVerification, isTrue);
    final legacy = NativeRuntimeStatus.fromMap({...cachedFiles}..remove('runtimeDownloadBytes'));
    expect(legacy, isNot(cached));
    expect(legacy.copyWith().cachedRuntimePendingVerification, isFalse);
    expect(legacy.runtimeDownloadSummary, '下载量待确认');
    expect(const NativeRuntimeStatus().runtimeDownloadSummary, '下载量待确认');
    expect(const NativeRuntimeStatus(runtimeTotalBytes: 2097152).runtimeDownloadSummary, '约 2.0 MB');
    final partial = NativeRuntimeStatus.fromMap({...cachedFiles, 'runtimeDownloadBytes': 3145728});
    expect(partial.runtimeDownloadSummary, '还需约 3.0 MB');
    expect(partial.cachedRuntimePendingVerification, isFalse);
    expect(cached.copyWith(initialized: true).cachedRuntimePendingVerification, isFalse);
  });

  testWidgets('Android cached archives still require verification and never claim a full redownload', (t) async {
    local.status = {...cachedFiles, 'isMeteredNetwork': false};
    final ctrl = await _app(t, local);
    expect(ctrl.state.hostStatusBadge(ctrl.state.localHost), '待校验');
    expect(ctrl.state.hostStatusLabel(ctrl.state.localHost), '已缓存，待校验');
    expect(find.textContaining('220 MB'), findsNothing);
    expect(find.textContaining('已缓存，待校验'), findsOneWidget);
    expect(_primary('校验部署').hitTestable(), findsOneWidget);
    expect(local.calls, isEmpty);
    await t.tap(_primary('校验部署'));
    await _pump(t);
    expect(local.calls, ['runtime.bootstrap']);
    local.bootstrap.complete({'ok': false, 'error': '校验不通过'});
    await _pump(t);
    await _close(t);
  });

  testWidgets('cache eviction refreshes the action rather than starting a metered download', (t) async {
    local.status = {...cachedFiles, 'isMeteredNetwork': false};
    await _app(t, local, size: const Size(360, 740), scale: 1.5);
    local.status = {..._status, 'hasPartialDownload': true, 'runtimeDownloadBytes': 91 * 1024 * 1024};
    await t.tap(_primary('校验部署'));
    await _pump(t);
    expect(local.calls, isEmpty);
    expect(find.textContaining('还需约 91 MB'), findsOneWidget);
    await t.tap(_primary('继续下载'));
    await _pump(t);
    expect(find.textContaining('还需下载约 91 MB'), findsOneWidget);
    await t.tap(find.text('暂不下载'));
    await _pump(t);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  for (final cached in [false, true]) {
    testWidgets('metered network warns before a possible download (cached: $cached)', (t) async {
      local.status = {if (cached) ...cachedFiles, 'isMeteredNetwork': true};
      await _app(t, local);
      await t.tap(_primary(cached ? '校验部署' : _download));
      await _pump(t);
      expect(find.text('当前网络按流量计费'), findsOneWidget);
      expect(find.textContaining(cached ? '校验失败时会重新下载' : '下载量暂无法确认'), findsOneWidget);
      expect(find.textContaining('下载可能产生流量费用'), findsOneWidget);
      expect(find.textContaining('188 MB'), findsNothing);
      expect(find.textContaining('220 MB'), findsNothing);
      expect(local.calls, isEmpty);
      await t.tap(find.text(cached ? '暂不部署' : '暂不下载'));
      await _pump(t);
      expect(local.calls, isEmpty);
      await _close(t);
    });
  }

  test('Repair can fetch a replacement without changing the installed state', () {
    const installed = {
      'initialized': true,
      'slotExtracted': true,
      'containerExtracted': true,
      'runtimeDownloadBytes': 0,
      'isMeteredNetwork': true,
    };
    final healthy = NativeRuntimeStatus.fromMap({...installed, 'runtimeTotalBytes': 0});
    expect(healthy.bootstrapMayDownload, isFalse);
    final repair = NativeRuntimeStatus.fromMap({
      ...installed, 'runtimeTotalBytes': 75760669, 'hasPartialDownload': true,
    });
    expect(repair.initialized, isTrue);
    expect(repair.bootstrapMayDownload, isTrue);
    expect(repair.hasCompleteBootstrapCache, isTrue);
    expect(repair.cachedRuntimePendingVerification, isFalse);
  });

  for (final change in ['meter', 'amount', 'mirror', 'unavailable']) {
    testWidgets('A late status cannot authorize deployment after a newer $change refresh', (t) async {
      const mb = 1024 * 1024;
      final old = <String, Object>{
        ..._status, 'runtimeTotalBytes': 230477749, 'runtimeDownloadBytes': mb,
        'hasPartialDownload': true, 'isMeteredNetwork': change != 'meter',
      };
      local.status = old;
      final c = await _app(t, local);
      if (change != 'meter') {
        await t.tap(_primary('继续下载'));
        await _pump(t);
        expect(find.textContaining('还需下载约 1.0 MB'), findsOneWidget);
      }
      final before = local.checks;
      final pending = local.slowStatus = Completer<Object?>();
      await t.tap(find.text('继续下载').hitTestable());
      await t.pump();
      expect(local.checks, before + 1);
      local.slowStatus = change == 'unavailable' ? (Completer<Object?>()..complete(null)) : null;
      local.status = {
        ...old,
        if (change == 'meter') 'isMeteredNetwork': true,
        if (change == 'amount') 'runtimeDownloadBytes': 91 * mb,
        if (change == 'mirror') 'customRuntimeMirrorUrl': 'https://example.invalid/other',
      };
      await c.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
      await _pump(t);
      expect(local.checks, greaterThan(before + 1));
      local.slowStatus = null;
      pending.complete(old);
      await _pump(t);
      expect(local.calls, isEmpty);
      expect(_primary('继续下载').hitTestable(), findsOneWidget);
      await _close(t);
    });
  }

  for (final stage in ['first read', 'dialog', 'approval read']) {
    testWidgets('Network switch invalidates deployment during $stage, then allows a fresh retry', (t) async {
      final messenger = t.binding.defaultBinaryMessenger;
      final native = GrassBagNativeBridge.instance;
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, (call) async => null);
      addTearDown(() {
        native.resetEventStream();
        messenger.setMockMethodCallHandler(_events, null);
      });
      final old = {..._status, 'isMeteredNetwork': stage != 'first read'};
      local.status = old;
      await _app(t, local);
      if (stage != 'first read') {
        await t.tap(_primary(_download));
        await _pump(t);
        expect(find.text('当前网络按流量计费'), findsOneWidget);
      }
      final reads = local.checks;
      final pending = Completer<Object?>();
      if (stage != 'dialog') {
        local.slowStatus = pending;
        await t.tap(stage == 'first read' ? _primary(_download) : find.text('下载并部署'));
        await t.pump();
        expect(local.checks, reads + 1);
        local.slowStatus = null;
      }
      local.status = _status;
      await messenger.handlePlatformMessage(
        _events.name,
        _events.codec.encodeSuccessEnvelope({
          'type': 'network_changed',
          'data': {'reason': 'network_switched'},
        }),
        (_) {},
      );
      await _pump(t);
      if (stage == 'dialog') {
        await t.tap(find.text('下载并部署'));
      } else {
        pending.complete(old);
      }
      await _pump(t);
      expect(find.text('网络已切换，请重新确认'), findsOneWidget);
      expect(local.calls, isEmpty);
      await t.tap(_primary(_download));
      await _pump(t);
      expect(find.text('当前网络按流量计费'), findsOneWidget);
      await t.tap(find.text('下载并部署'));
      await _pump(t);
      expect(local.calls, ['runtime.bootstrap']);
      local.bootstrap.complete({'cancelled': true});
      await _pump(t);
      await _close(t);
    });
  }

  final rebuildQuote = <String, Object>{
    'runtimeTotalBytes': 75760669,
    'runtimeDownloadBytes': 75760669,
    'hasBundledRuntimePayloads': false,
    'hasPartialDownload': false,
    'isMeteredNetwork': true,
    'bootstrapActive': false,
    'rebuildToken': 'a' * 64,
    'runtimeDelivery': 'remote',
  };

  Future<Finder> openRebuild(WidgetTester t) async {
    // Ordinary startup needs nothing; the forced rootfs estimate is separate.
    local.status = {..._status, 'initialized': true, 'runtimeDownloadBytes': 0, 'isMeteredNetwork': false};
    await _app(t, local);
    final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(t);
    final entry = find.text('保留 /root 重建容器');
    await Scrollable.ensureVisible(t.element(entry), alignment: 0.5);
    await _pump(t);
    expect(find.textContaining('约 72 MB'), findsNothing);
    return entry;
  }

  testWidgets('Rebuild rejects stale approval on a network switch and requires a new tap', (t) async {
    final messenger = t.binding.defaultBinaryMessenger;
    final native = GrassBagNativeBridge.instance;
    native.resetEventStream();
    messenger.setMockMethodCallHandler(_events, (call) async => null);
    addTearDown(() {
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, null);
    });
    final entry = await openRebuild(t);
    local.rebuild = {...rebuildQuote, 'isMeteredNetwork': false};
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('预计下载约 72 MB'), findsOneWidget);
    expect(find.textContaining('当前网络按流量计费'), findsNothing);
    final before = local.networkEvents;
    await messenger.handlePlatformMessage(
      _events.name,
      _events.codec.encodeSuccessEnvelope({'type': 'network_changed', 'data': {'reason': 'network_switched'}}),
      (_) {},
    );
    await _pump(t);
    expect(local.networkEvents, greaterThan(before));
    expect(local.rebuilds, isEmpty);
    // Even an old, otherwise identical reply cannot authorize the new network.
    await t.tap(find.text('开始重建'));
    await _pump(t);
    expect(local.rebuildReads, 2);
    expect(local.rebuilds, isEmpty);
    expect(find.text('网络已切换，请重新确认'), findsOneWidget);
    local.rebuild = {...rebuildQuote, 'rebuildToken': 'b' * 64};
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('当前网络按流量计费'), findsOneWidget);
    expect(find.textContaining('停止引擎、关闭终端'), findsOneWidget);
    expect(find.textContaining('/root 下的项目、密钥和对话会保留'), findsOneWidget);
    expect(find.textContaining('其他位置的改动可能丢失'), findsOneWidget);
    await t.tap(find.text('开始重建'));
    await _pump(t);
    expect(local.rebuildReads, 4);
    expect(local.rebuilds, ['b' * 64]);
    expect(local.calls, isNot(contains('runtime.bootstrap')));
    local.bootstrap.complete({'cancelled': true});
    await _pump(t);
    await _close(t);
  });

  testWidgets('Rebuild refuses missing, legacy and superseded budgets without reusing startup status', (t) async {
    final entry = await openRebuild(t);
    for (final invalid in [null, local.status, {...rebuildQuote, 'runtimeTotalBytes': 0}]) {
      local.rebuild = invalid;
      await t.tap(entry);
      await _pump(t);
      expect(find.text('开始重建'), findsNothing);
      expect(local.rebuilds, isEmpty);
      if (invalid == null) expect(find.textContaining('请检查网络后重试'), findsOneWidget);
    }
    final resume = {...rebuildQuote, 'hasPartialDownload': true, 'runtimeDownloadBytes': 1048576};
    for (final changed in [null, rebuildQuote, {...resume, 'rebuildToken': 'd' * 64}]) {
      local.rebuild = resume;
      await t.tap(entry);
      await _pump(t);
      expect(find.textContaining('还需下载约 1.0 MB'), findsOneWidget);
      local.rebuild = changed;
      await t.tap(find.text('开始重建'));
      await _pump(t);
      expect(local.rebuilds, isEmpty);
    }
    await _close(t);
  });

  testWidgets('Rebuild prices both packages, respects cancel and Back, and confirms offline installs', (t) async {
    final entry = await openRebuild(t);
    local.rebuild = {...rebuildQuote, 'runtimeTotalBytes': 230477749, 'runtimeDownloadBytes': 230477749};
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('预计下载约 220 MB'), findsOneWidget);
    await t.tap(find.text('取消').hitTestable().last);
    await _pump(t);
    local.rebuild = {...rebuildQuote, 'hasPartialDownload': true, 'runtimeDownloadBytes': 0};
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('校验失败时会重新下载'), findsOneWidget);
    expect(find.textContaining('下载约 0 MB'), findsNothing);
    await t.binding.handlePopRoute();
    await _pump(t);
    expect(local.rebuilds, isEmpty);
    local.rebuild = {
      ...rebuildQuote,
      'runtimeDelivery': 'verified-cache',
      'hasPartialDownload': true,
      'isMeteredNetwork': false,
      'runtimeDownloadBytes': 0,
    };
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('本地安装包已校验'), findsOneWidget);
    await t.tap(find.text('取消').hitTestable().last);
    await _pump(t);
    local.rebuild = {
      ...rebuildQuote,
      'runtimeDelivery': 'bundled',
      'runtimeTotalBytes': 0,
      'runtimeDownloadBytes': 0,
      'hasBundledRuntimePayloads': true,
      'isMeteredNetwork': false,
    };
    await t.tap(entry);
    await _pump(t);
    expect(find.textContaining('无需下载'), findsOneWidget);
    expect(local.rebuilds, isEmpty);
    await t.tap(find.text('开始重建'));
    await _pump(t);
    expect(local.rebuilds, ['a' * 64]);
    local.bootstrap.complete({'cancelled': true});
    await _pump(t);
    await _close(t);
  });

  testWidgets('A malformed status cannot act like a free download', (t) async {
    await _app(t, local);
    for (final invalid in <Map<String, Object>>[
      {}, {'ok': false}, {'runtimeDownloadBytes': 1}, {..._status, 'runtimeDownloadBytes': 'unknown'},
    ]) {
      local.status = invalid;
      await t.tap(_primary(_download));
      await _pump(t);
      expect(local.calls, isEmpty);
      expect(find.text('当前网络按流量计费'), findsNothing);
    }
    await _close(t);
  });

  testWidgets('Changing from 1 MB to a full download invalidates consent and refreshes the card', (t) async {
    const whole = 230477749;
    local.status = {..._status, 'runtimeTotalBytes': whole, 'runtimeDownloadBytes': 1048576, 'hasPartialDownload': true};
    await _app(t, local);
    await t.tap(_primary('继续下载'));
    await _pump(t);
    expect(find.textContaining('还需下载约 1.0 MB'), findsOneWidget);
    final checks = local.checks;
    local.status = {..._status, 'runtimeTotalBytes': whole, 'runtimeDownloadBytes': whole};
    await t.tap(find.text('继续下载').hitTestable());
    await _pump(t);
    expect(local.checks, greaterThan(checks));
    expect(local.calls, isEmpty);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    await t.tap(_primary(_download));
    await _pump(t);
    expect(find.textContaining('预计下载约 220 MB'), findsOneWidget);
    await t.tap(find.text('暂不下载'));
    await _pump(t);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  for (final afterConsent in [false, true]) {
    testWidgets('Failed status read never inherits a cached exemption (after consent: $afterConsent)', (t) async {
      local.status = {...cachedFiles, 'isMeteredNetwork': afterConsent};
      await _app(t, local);
      if (afterConsent) {
        await t.tap(_primary('校验部署'));
        await _pump(t);
        expect(find.text('当前网络按流量计费'), findsOneWidget);
      }
      local.slowStatus = Completer<Object?>()..complete(null);
      await t.tap(afterConsent ? find.text('校验并部署') : _primary('校验部署'));
      await _pump(t);
      expect(local.calls, isEmpty);
      expect(find.text('无法确认本机部署状态，请重试'), findsOneWidget);
      local.slowStatus = null;
      local.status = {...cachedFiles, 'isMeteredNetwork': true};
      await t.tap(_primary('校验部署'));
      await _pump(t);
      expect(find.text('当前网络按流量计费'), findsOneWidget);
      await t.tap(find.text('校验并部署'));
      await _pump(t);
      expect(local.calls, ['runtime.bootstrap']);
      local.bootstrap.complete({'cancelled': true});
      await _pump(t);
      await _close(t);
    });
  }

  testWidgets('Bundled packages do not need download consent on a metered network', (t) async {
    local.status = {..._status, 'hasBundledRuntimePayloads': true, 'runtimeDownloadBytes': 0};
    await _app(t, local);
    await t.tap(_primary('一键部署'));
    await _pump(t);
    expect(find.text('当前网络按流量计费'), findsNothing);
    expect(local.calls, ['runtime.bootstrap']);
    local.bootstrap.complete({'cancelled': true});
    await _pump(t);
    await _close(t);
  });

  Future<Finder> pairingSetup(WidgetTester t) async {
    await _app(t, local, size: const Size(390, 844));
    showWirelessAdbPairingSheet(t.element(_primary(_download)), GrassBagGlassTier.solid);
    await _pump(t);
    final button = find.text('初始化本机容器');
    await t.ensureVisible(button);
    await _pump(t);
    expect(button.hitTestable(), findsOneWidget);
    return button;
  }

  testWidgets('ADB setup stays open on decline and Back; one explicit approval starts once', (t) async {
    final button = await pairingSetup(t);
    for (final action in ['cancel', 'back', 'approve']) {
      final before = local.checks;
      final pending = local.slowStatus = Completer<Object?>();
      await t.tap(button);
      await t.pump();
      expect(button.hitTestable(), findsOneWidget);
      await t.tap(button);
      await t.pump();
      expect(local.checks - before, 1);
      local.slowStatus = null;
      pending.complete(local.status);
      await _pump(t);
      expect(find.text('当前网络按流量计费'), findsOneWidget);
      expect(local.calls, isEmpty);
      if (action == 'back') {
        await t.binding.handlePopRoute();
      } else {
        await t.tap(find.text(action == 'approve' ? '下载并部署' : '暂不下载'));
      }
      await _pump(t);
      if (action != 'approve') {
        expect(button.hitTestable(), findsOneWidget);
        expect(local.calls, isEmpty);
      }
    }
    expect(button, findsNothing);
    expect(local.calls, ['runtime.bootstrap']);
    local.bootstrap.complete({'cancelled': true});
    await _pump(t);
    await _close(t);
  });

  testWidgets('Closing ADB setup drops a delayed unmetered result', (t) async {
    final button = await pairingSetup(t);
    final pending = local.slowStatus = Completer<Object?>();
    await t.tap(button);
    await t.pump();
    await t.binding.handlePopRoute();
    await _pump(t);
    expect(button, findsNothing);
    local.slowStatus = null;
    pending.complete({..._status, 'isMeteredNetwork': false});
    await _pump(t);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('a rejected download route preserves the custom source and supports explicit retry', (t) async {
    const original = 'https://example.invalid/offline-assets';
    local.status = {'customRuntimeMirrorUrl': original, 'runtimeReleaseTag': 'runtime-arm64-r3'};
    final ctrl = await _app(t, local);
    final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(t);
    final source = find.text('运行环境下载源');
    await t.ensureVisible(source);
    await _pump(t);
    await t.tap(source);
    await _pump(t);
    expect(find.text(original), findsOneWidget);
    local.rejectMirror = true;
    await t.tap(find.text('线路一'));
    await _pump(t);
    expect(find.text('下载源设置不可写'), findsOneWidget);
    expect(find.text(original), findsOneWidget);
    expect(ctrl.state.nativeRuntimeStatus.customRuntimeMirrorUrl, original);
    expect(local.mirrorUrls, isEmpty);
    local.rejectMirror = false;
    await t.tap(find.text('线路二'));
    await _pump(t);
    expect(local.mirrorUrls, ['https://ghfast.top']);
    expect(ctrl.state.nativeRuntimeStatus.customRuntimeMirrorUrl, 'https://ghfast.top');
    expect(local.calls, isEmpty);
    await _close(t);
  });

  for (final tag in ['  ', 'runtime-arm64-r3']) {
    testWidgets('runtime mirror never invents a tag or persists an old direct URL ($tag)', (t) async {
      local.status = {'runtimeReleaseTag': tag};
      await _app(t, local);
      final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
      unawaited(navigator.push(MaterialPageRoute<void>(
        builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
      )));
      await _pump(t);
      expect(find.textContaining('188 MB'), findsNothing);
      final source = find.text('运行环境下载源');
      await t.ensureVisible(source);
      await _pump(t);
      await t.tap(source);
      await _pump(t);
      expect(find.textContaining('runtime-arm64-r2'), findsNothing);
      expect(find.textContaining('签名'), findsNothing);
      expect(find.textContaining('安装前校验 SHA-256'), findsOneWidget);
      final direct = find.text('GitHub 官方直连');
      if (tag.trim().isEmpty) {
        expect(find.textContaining('版本待确认'), findsOneWidget);
        expect(direct, findsOneWidget);
        expect(find.text('线路一'), findsOneWidget);
        expect(find.text('线路二'), findsOneWidget);
        await t.ensureVisible(direct);
        await _pump(t);
        await t.tap(direct);
        await _pump(t);
        expect(local.mirrorUrls, isEmpty);
        expect(find.text('未读到版本，点按重试'), findsOneWidget);
        local.status = {'runtimeReleaseTag': 'runtime-arm64-r4'};
        await t.tap(direct);
        await _pump(t);
        expect(find.text('runtime-arm64-r4'), findsOneWidget);
        expect(local.mirrorUrls, isEmpty);
        await t.tap(direct);
        await _pump(t);
        expect(local.mirrorUrls, ['https://github.com/moduqishi/grassbag/releases/download/runtime-arm64-r4']);
      } else {
        await t.ensureVisible(direct);
        await _pump(t);
        await t.tap(direct);
        await _pump(t);
        expect(local.mirrorUrls, ['https://github.com/moduqishi/grassbag/releases/download/$tag']);
      }
      expect(local.calls, isEmpty);
      await _close(t);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('local core update action uses only a confirmed Android preinstall state (${platform.name})', (t) async {
      const version = '0.3.0-rc.2';
      final confirmed = <String, Object>{
        ..._status,
        'dshBootstrapVersion': version,
        'slotExtracted': false,
        'canRollback': false,
        'engineState': 'stopped',
      };
      local.status = confirmed;
      final ctrl = await _app(t, local);
      try {
        final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
        unawaited(navigator.push(MaterialPageRoute<void>(
          builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
        )));
        await _pump(t);
        Finder action(String title, String label, {bool contains = false}) =>
            find.descendant(
              of: find.ancestor(of: find.text(title), matching: find.byType(GrassBagListTile)).first,
              matching: contains ? find.textContaining(label) : find.text(label),
            );
        const core = 'DSH 引擎版本';
        const bridge = 'gbridge 内置连接桥';
        const installFirst = '安装后可检查更新';

        expect(ctrl.state.activeHost.isLocal, isTrue);
        expect(action(core, '部署时安装 v$version', contains: true), findsOneWidget);
        if (platform == TargetPlatform.android) {
          expect(action(core, '检查更新'), findsNothing);
          expect(action(core, installFirst, contains: true), findsOneWidget);
          expect(action(bridge, '检查更新'), findsOneWidget);
        } else {
          expect(action(core, '检查更新'), findsOneWidget);
          expect(action(core, installFirst, contains: true), findsNothing);
        }

        Future<void> showStatus(Map<String, Object> status, {
          required bool hydrated,
          required bool updating,
        }) async {
          local.status = status;
          ctrl.state = ctrl.state.copyWith(
            nativeStatusHydrated: hydrated,
            nativeRuntimeStatus: NativeRuntimeStatus.fromMap(status),
            hosts: [
              for (final host in ctrl.state.hosts)
                if (host.isLocal)
                  host.copyWith(dshVersion: version, dshLatest: version, updatingDsh: updating)
                else
                  host,
            ],
          );
          await _pump(t);
        }

        final missingCheck = <String>[];
        final unexpectedInstallHint = <String>[];
        for (final (label, data, hydrated, updating)
            in <(String, Map<String, Object>, bool, bool)>[
          ('not read', confirmed, false, false),
          ('missing slot fact', {...confirmed}..remove('slotExtracted'), true, false),
          ('malformed slot fact', {...confirmed, 'slotExtracted': 'false'}, true, false),
          ('missing rollback fact', {...confirmed}..remove('canRollback'), true, false),
          ('malformed rollback fact', {...confirmed, 'canRollback': 'false'}, true, false),
          ('rollback slot only', {...confirmed, 'canRollback': true, 'dshPrevVersion': version}, true, false),
          ('host updating before native progress', confirmed, true, true),
          ('native error envelope', {...confirmed, 'ok': false, 'error': 'synthetic status failure'}, true, false),
          ('engine error', {...confirmed, 'engineState': 'error', 'engineError': 'synthetic engine failure'}, true, false),
          ('starting', {...confirmed, 'engineState': 'starting'}, true, false),
          ('deploying', {...confirmed, 'bootstrapActive': true}, true, false),
          ('retained slot', {...confirmed, 'slotExtracted': true}, true, false),
          ('installed slot', {...confirmed, 'slotExtracted': true, 'initialized': true}, true, false),
        ]) {
          await showStatus(data, hydrated: hydrated, updating: updating);
          if (updating) {
            expect(ctrl.state.activeHost.updatingDsh, isTrue);
            expect(ctrl.state.runtimeProgressStage, isEmpty);
          }
          if (action(core, '检查更新').evaluate().length != 1) missingCheck.add(label);
          if (action(core, installFirst, contains: true).evaluate().isNotEmpty) {
            unexpectedInstallHint.add(label);
          }
          if (data['slotExtracted'] == true) {
            expect(action(core, '当前 v$version', contains: true), findsOneWidget, reason: label);
          }
        }

        expect(
          {'missing check action': missingCheck, 'false install hint': unexpectedInstallHint},
          {'missing check action': isEmpty, 'false install hint': isEmpty},
        );

        expect(local.calls, isEmpty);
        expect(local.rebuilds, isEmpty);
        expect(ctrl.state.updateCheck, isNull);
      } finally {
        await _close(t);
      }
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('Android settings search reaches the local runtime without activating it', (t) async {
    final ctrl = await _app(t, local, size: const Size(360, 740), scale: 1.5, dark: true);
    final originalHost = ctrl.state.activeHostId;
    final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(onOpenWebUi: () {}),
    )));
    await _pump(t);
    final search = find.descendant(of: find.byType(SettingsPage), matching: find.byType(EditableText));
    for (final term in ['连接桥', '工具链', 'gBridge', 'DSH 引擎', '本机引擎']) {
      await t.enterText(search, term);
      await _pump(t);
      expect(find.text('本机环境与更新').hitTestable(), findsOneWidget, reason: term);
      expect(find.text('没有匹配的设置'), findsNothing, reason: term);
    }
    await t.tap(find.text('本机环境与更新'));
    await _pump(t);
    expect(find.text('gbridge 内置连接桥'), findsOneWidget);
    expect(find.text('DSH 引擎版本'), findsOneWidget);
    expect(find.text('随运行环境安装'), findsOneWidget);
    expect(find.textContaining('当前 v'), findsNothing);
    expect(find.textContaining('连接助手 v'), findsNothing);
    expect(find.textContaining('runtime-arm64-r2'), findsNothing);

    // A bootstrap target is not an installed version. A retained slot is.
    const current = '0.2.2-rc.5';
    local.status = {..._status, 'dshBootstrapVersion': '0.3.0-rc.2'};
    ctrl.state = ctrl.state.copyWith(nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status));
    await _pump(t);
    expect(find.text('部署时安装 v0.3.0-rc.2'), findsOneWidget);
    local.status = {...local.status, 'slotExtracted': true, 'dshVersion': current};
    ctrl.state = ctrl.state.copyWith(
      nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
      hosts: [
        for (final host in ctrl.state.hosts)
          if (host.isLocal) host.copyWith(dshVersion: current, dshLatest: current) else host,
      ],
    );
    await _pump(t);
    expect(find.text('当前 v$current'), findsOneWidget);
    expect(find.text('部署时安装 v0.3.0-rc.2'), findsNothing);
    expect(ctrl.state.activeHostId, originalHost);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Android local engine places the built-in bridge next to the DSH version', (tester) async {
    final ctrl = await _app(tester, local);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(tester);
    final row = find.text('gbridge 内置连接桥');
    expect(row, findsOneWidget);
    expect(find.text('本机插件'), findsNothing);
    final coreGroup = find
        .ancestor(of: find.text('DSH 引擎版本'), matching: find.byType(GrassBagGroupedSection))
        .first;
    expect(find.descendant(of: coreGroup, matching: row), findsOneWidget);
    expect(find.text('暂无法确认当前插件版本'), findsOneWidget);
    local.status = {'localBridgeState': 'unknown', 'localBridgeInstalledVersion': '0.2.9'};
    ctrl.state = ctrl.state.copyWith(nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status));
    var officialRegistryReads = 0;
    ctrl.configureAppUpdateServiceForTest(AppUpdateService(
      fetcher: (uri, {timeout = const Duration(seconds: 6)}) async {
        expect(uri.host, 'api.github.com');
        officialRegistryReads++;
        return const AppUpdateHttpResponse(statusCode: 200, body: '[]');
      },
    ));
    await _pump(tester);
    expect(find.text('已安装 v0.2.9 · 当前构建未核对'), findsOneWidget);
    final check = find.descendant(
      of: find.ancestor(of: row, matching: find.byType(GrassBagListTile)).first,
      matching: find.text('检查更新'),
    );
    expect(check, findsOneWidget);
    await tester.ensureVisible(check);
    await _pump(tester);
    await tester.tap(check);
    await _pump(tester);
    expect(officialRegistryReads, 1);
    expect(find.text('应用版本与更新'), findsNothing);
    expect(local.calls, isEmpty);
    await _close(tester);
  });


  testWidgets('local DSH and bridge share check states, but only verified receipts count', (tester) async {
    final ctrl = await _app(tester, local);
    const current = '0.3.0-rc.2';
    final digest = 'a' * 64;
    final apkSha = 'b' * 64;
    local.status = {
      ..._status, 'slotExtracted': true, 'dshVersion': current,
      'localBridgeState': 'bundled', 'localBridgeInstalledVersion': '0.2.9',
      'localBridgeArchiveSha256': digest, 'activeSlot': 'slot-a',
    };
    const releaseRoot = 'https://github.com/moduqishi/grassbag/releases/download/v1.3.8';
    const apk = 'grassbag-v1.3.8+129-arm64-v8a.apk';
    var reads = 0;
    var offline = false;
    final delayed = Completer<AppUpdateHttpResponse>();
    AppUpdateHttpResponse proof() => AppUpdateHttpResponse(statusCode: 200, body: jsonEncode([
      {'tag_name': 'v1.3.8', 'published_at': '2026-12-15T18:00:00Z',
        'body': '- APK SHA-256: `$apkSha`\n'
          '<!-- grassbag-android-bridge-v1 apk=$apkSha bridge=$digest version=0.2.9 -->',
        'assets': [
          {'name': apk, 'browser_download_url': '$releaseRoot/grassbag-v1.3.8%2B129-arm64-v8a.apk',
            'digest': 'sha256:$apkSha'},
          {'name': 'SHA256SUMS.txt', 'browser_download_url': '$releaseRoot/SHA256SUMS.txt'},
        ],
      },
    ]));
    ctrl.configureAppUpdateServiceForTest(AppUpdateService(fetcher: (uri, {timeout = const Duration(seconds: 6)}) async {
      reads++;
      if (offline) return const AppUpdateHttpResponse(statusCode: 503, body: '');
      return reads == 1 ? delayed.future : proof();
    }));
    ctrl.state = ctrl.state.copyWith(
      nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
      hosts: [
        for (final host in ctrl.state.hosts)
          if (host.isLocal) host.copyWith(dshVersion: current, dshLatest: current) else host,
      ],
      updateCheck: const DshUpdateCheckResult(
        currentVersion: current, latestVersion: current, recommendedVersion: current, hasUpdate: false,
      ),
    );
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(tester);
    Finder action(String row, String label) => find.descendant(
      of: find.ancestor(of: find.text(row), matching: find.byType(GrassBagListTile)).first,
      matching: find.text(label),
    );
    const core = 'DSH 引擎版本';
    const bridge = 'gbridge 内置连接桥';
    expect(action(core, '已是最新'), findsOneWidget);
    expect(action(bridge, '检查更新'), findsOneWidget);
    await tester.ensureVisible(action(bridge, '检查更新'));
    await tester.tap(action(bridge, '检查更新'));
    await tester.pump();
    expect(action(bridge, '检查中…'), findsOneWidget);
    expect(action(core, '已是最新'), findsOneWidget);
    delayed.complete(proof());
    await _pump(tester);
    expect(action(bridge, '已是最新'), findsOneWidget);
    expect(reads, 1);
    expect(find.text('应用版本与更新'), findsNothing);

    offline = true;
    await tester.tap(action(bridge, '已是最新'));
    await _pump(tester);
    expect(action(core, '已是最新'), findsOneWidget);
    expect(action(bridge, '检查失败'), findsOneWidget);
    expect(reads, 2);

    local.status = {...local.status, 'activeSlot': 'slot-b'};
    ctrl.state = ctrl.state.copyWith(nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status));
    await _pump(tester);
    expect(action(bridge, '检查更新'), findsOneWidget);
    expect(local.calls, isEmpty);
    await _close(tester);
  });

  testWidgets('waiting for Android toolkit inventory neither shows reinstall nor loses the bridge version',
      (t) async {
    local.status = {
      ..._status, 'containerExtracted': true, 'slotExtracted': true,
      'homePath': '/root', 'localBridgeState': 'bundled',
      'localBridgeInstalledVersion': '0.2.9', 'localBridgeArchiveSha256': 'a' * 64,
      'installedToolkits': ['core-node'], 'toolkitInventoryComplete': false,
    };
    final native = GrassBagNativeBridge.instance;
    native.resetEventStream();
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_events, (call) async => null);
    addTearDown(() {
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, null);
    });
    final ctrl = await _app(t, local);
    final initialCalls = List<String>.of(local.calls);
    final navigator = t.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(navigator.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(t);
    Finder action(String title, String label) => find.descendant(
      of: find.ancestor(of: find.text(title), matching: find.byType(GrassBagListTile)).first,
      matching: find.text(label),
    );
    const python = 'Python 3.12 与 pip 工具链';
    const media = 'FFmpeg / ImageMagick / Pandoc';
    expect(action(python, '尚未核对'), findsOneWidget);
    expect(action(media, '尚未核对'), findsOneWidget);
    expect(action(python, '安装'), findsNothing);
    Future<void> nativeEvent(String type, Map<String, Object> data) async {
      await messenger.handlePlatformMessage(_events.name,
        _events.codec.encodeSuccessEnvelope({'type': type, 'data': data}), (_) {});
      await _pump(t);
    }
    await nativeEvent('engine_web_url', {'dshWebUrl': 'http://127.0.0.1:13081/'});
    expect(ctrl.state.nativeRuntimeStatus.localBridgeInstalledVersion, '0.2.9');
    expect(ctrl.state.nativeRuntimeStatus.localBridgeState, LocalBridgeState.bundled);

    local.status = {...local.status, 'installedToolkits': ['core-node', 'python-uv'],
      'toolkitInventoryComplete': true};
    await nativeEvent('toolkit_inventory_ready', {});
    expect(ctrl.state.nativeRuntimeStatus.toolkitInventoryComplete, isTrue);
    expect(action(python, '已安装'), findsOneWidget);
    expect(action(python, '安装'), findsNothing);
    expect(action(media, '安装'), findsOneWidget);
    expect(ctrl.state.nativeRuntimeStatus.localBridgeInstalledVersion, '0.2.9');
    expect(local.calls, initialCalls);
    await _close(t);
  });

  for (final narrow in [false, true]) {
    testWidgets(
        'Android local setup is actionable above an open IME and draft warning (narrow: $narrow)',
        (tester) async {
      final ctrl = await _app(tester, local,
          size: narrow ? const Size(320, 695) : const Size(412, 915),
          scale: narrow ? 2 : 1,
          dark: !narrow);
      expect(find.text(_download), findsOneWidget);
      final closed = tester.getRect(_primary(_download));
      final closedLimit = tester.getTopLeft(find.byType(EditableText).first).dy;
      await _type(tester, keyboard: narrow ? 305 : 336);
      expect(find.byKey(_draftFailure), findsOneWidget);
      final open = tester.getRect(_primary(_download));
      final limit = tester.getTopLeft(find.byKey(_draftFailure)).dy;
      expect(closed.bottom, lessThan(closedLimit));
      expect(closed.height, greaterThanOrEqualTo(48));
      expect(open.bottom, lessThanOrEqualTo(limit - 8));
      expect(open.height, greaterThanOrEqualTo(48));
      expect(open.width, greaterThanOrEqualTo(48));
      expect(open.top, greaterThanOrEqualTo(90));
      expect(_primary(_download).hitTestable(at: const Alignment(0, .85)), findsOneWidget);
      expect(find.bySemanticsLabel(_download), findsOneWidget);
      expect(
          tester.widget<EditableText>(find.byType(EditableText).first).focusNode.hasFocus, isTrue);
      expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
      expect(local.calls, isEmpty);
      if (narrow) {
        await tester.tapAt(Offset(open.center.dx, open.bottom - 3));
        await _pump(tester);
        expect(find.text('当前网络按流量计费'), findsOneWidget);
        final cancel = find.text('暂不下载');
        expect(cancel.hitTestable(), findsOneWidget);
        await tester.tap(cancel);
        await _pump(tester);
        expect(local.calls, isEmpty);
      }
      await _close(tester);
    });
  }

  testWidgets(
      'Android ordinary setup: explicit tap, metered cancel, no bootstrap until confirmation',
      (tester) async {
    final ctrl = await _app(tester, local);
    await _type(tester);
    final button = _primary(_download);
    await tester.tap(button);
    await _pump(tester);
    expect(find.text('当前网络按流量计费'), findsOneWidget);
    expect(local.calls, isEmpty);
    await tester.tap(find.text('暂不下载'));
    await _pump(tester);
    expect(tester.widget<EditableText>(find.byType(EditableText).first).focusNode.hasFocus, isTrue);
    expect(local.calls, isEmpty);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await tester.tap(button);
    await _pump(tester);
    await tester.tap(find.text('下载并部署'));
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap']);
    expect(find.text('暂停'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap']);
    local.status = {..._status, 'hasPartialDownload': true};
    local.bootstrap.complete({'cancelled': true});
    await _pump(tester);
    expect(find.text('继续下载'), findsOneWidget);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await _close(tester);
  });
  testWidgets(
      'Android unmetered setup: repeated taps start only one deployment; failure keeps the action',
      (tester) async {
    local.status = {..._status, 'isMeteredNetwork': false};
    final ctrl = await _app(tester, local);
    await _type(tester);
    final pending = local.slowStatus = Completer<Object?>();
    await tester.tap(_primary(_download));
    await tester.pump();
    await tester.tap(_primary(_download));
    await tester.pump();
    expect(local.calls, isEmpty);
    local.slowStatus = null;
    pending.complete(local.status);
    await _pump(tester);
    expect(local.calls, ['runtime.bootstrap']);
    expect(find.text(_download), findsNothing);
    local.bootstrap.complete({'ok': false, 'error': '存储空间不足'});
    await _pump(tester);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(local.calls, ['runtime.bootstrap']);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    await _close(tester);
  });

  testWidgets('Android runtime resumes an existing download explicitly after pause and failure', (t) async {
    final messenger = t.binding.defaultBinaryMessenger;
    final native = GrassBagNativeBridge.instance;
    native.resetEventStream();
    final eventCalls = <String>[];
    messenger.setMockMethodCallHandler(_events, (call) async {
      eventCalls.add(call.method);
      return null;
    });
    addTearDown(() {
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, null);
    });
    Future<void> emit(String type, Map<String, Object> data) async {
      await messenger.handlePlatformMessage(
        _events.name,
        _events.codec.encodeSuccessEnvelope({'type': type, 'data': data}),
        (_) {},
      );
      await _pump(t);
    }

    Future<void> progress(int percent, String message) => emit('runtime_progress', {
          'stage': 'downloading',
          'percent': percent,
          'message': message,
          'canCancel': true,
        });

    final c = await _app(t, local, manageEvents: false);
    expect(eventCalls, contains('listen'));
    await t.tap(_primary(_download));
    await _pump(t);
    await t.tap(find.text('下载并部署'));
    await _pump(t);
    await progress(27, '正在下载容器 · 合成测试');
    expect(find.text('正在下载本机运行环境 (27%)'), findsOneWidget);
    await t.tap(find.text('暂停'));
    await _pump(t);
    local.status = {..._status, 'hasPartialDownload': true, 'runtimeDownloadBytes': 91 * 1024 * 1024};
    local.bootstrap.complete({'ok': false, 'cancelled': true});
    await _pump(t);
    expect(_primary('继续下载').hitTestable(), findsOneWidget);
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap']);

    Future<void> tapResume() async {
      local.bootstrap = Completer<Object?>();
      await t.tap(_primary('继续下载'));
      await _pump(t);
      expect(find.textContaining('还需下载约 91 MB'), findsOneWidget);
      await t.tap(find.text('继续下载').hitTestable());
      await _pump(t);
    }

    await tapResume();
    await progress(27, '正在续传容器 · 合成测试');
    expect(find.text('正在下载本机运行环境 (27%)'), findsOneWidget);
    await progress(6, '当前线路不支持续传，正在尝试完整下载容器（原断点已保留）');
    expect(find.text('正在下载本机运行环境 (27%)'), findsNothing);
    expect(find.text('正在下载本机运行环境 (6%)'), findsOneWidget);
    expect(find.textContaining('原断点已保留'), findsOneWidget);
    local.bootstrap.complete({'ok': false, 'error': '下载中断'});
    await _pump(t);
    expect(find.text('正在下载本机运行环境 (6%)'), findsNothing);
    expect(_primary('继续下载').hitTestable(), findsOneWidget);
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap', 'runtime.bootstrap']);

    await tapResume();
    const paired = ManagedHost(
      id: 'paired-fixture',
      isLocal: false,
      online: false,
      bridged: false,
      name: '离线电脑测试主机',
      address: 'fixture://offline', // Exercise switchHost without creating a network client.
      latency: '--',
    );
    c.state = c.state.copyWith(hosts: [c.state.localHost, paired]);
    await c.switchHost(paired.id, announce: false);
    // Engine/status notifications may arrive late while another host is active;
    // an installed but stopped Android runtime must not be started from there.
    local.status = {'initialized': true, 'engineState': 'stopped', 'engineRunning': false};
    await emit('engine_state', {'state': 'stopped'});
    local.bootstrap.complete({'ok': false, 'cancelled': true});
    await _pump(t);
    expect(c.state.activeHostId, paired.id);
    expect(c.state.nativeRuntimeStatus.initialized, isTrue);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    expect(local.calls, [
      'runtime.bootstrap',
      'runtime.cancelBootstrap',
      'runtime.bootstrap',
      'runtime.bootstrap',
    ]);
    await _close(t);
  });

  testWidgets('Android retry retains its own status when the previous read arrives late', (t) async {
    local.status = {..._status, 'isMeteredNetwork': false};
    final c = await _app(t, local);
    await t.tap(_primary(_download));
    await _pump(t);
    expect(local.calls, ['runtime.bootstrap']);

    final stale = local.slowStatus = Completer<Object?>();
    final before = local.checks;
    final staleRead = c.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _pump(t);
    expect(local.checks - before, 1);
    local.slowStatus = null;

    local.status = {...local.status, 'hasPartialDownload': true};
    local.bootstrap.complete({'ok': false, 'error': '本机环境部署失败'});
    await _pump(t);
    expect(_primary('继续下载').hitTestable(), findsOneWidget);

    local.bootstrap = Completer<Object?>();
    await t.tap(_primary('继续下载'));
    await _pump(t);
    expect(local.calls, ['runtime.bootstrap', 'runtime.bootstrap']);
    final second = {...local.status, 'bootstrapActive': true, 'runtimeDownloadBytes': 44 * 1024 * 1024};
    local.status = second;
    final liveRead = c.refreshNativeStatus(skipAutoConnect: true, forceFresh: true);
    await _pump(t);
    await liveRead;
    expect(c.state.nativeRuntimeStatus.bootstrapActive, isTrue);

    stale.complete({..._status, 'bootstrapActive': false, 'runtimeDownloadBytes': 170 * 1024 * 1024});
    await _pump(t);
    await staleRead;
    expect(c.state.nativeRuntimeStatus.bootstrapActive, isTrue);
    expect(c.state.nativeRuntimeStatus.runtimeDownloadBytes, second['runtimeDownloadBytes']);
    expect(_primary('继续下载'), findsNothing);
    expect(local.calls, ['runtime.bootstrap', 'runtime.bootstrap']);

    // A successful native completion belongs to the phone, not the paired conversation.
    const paired = ManagedHost(
      id: 'paired-second',
      isLocal: false,
      name: '运行期间切换的离线测试主机',
      address: 'fixture://offline',
      latency: '--',
      online: false,
      bridged: false,
    );
    c.state = c.state.copyWith(hosts: [c.state.localHost, paired]);
    await c.switchHost(paired.id, announce: false);
    local.status = {
      'bootstrapActive': false,
      'initialized': true,
      'engineState': 'running',
      'engineRunning': true,
    };
    local.bootstrap.complete({'ok': true, 'engineStarted': true, 'status': local.status});
    await _pump(t);
    expect(c.state.activeHostId, paired.id);
    expect(c.state.nativeRuntimeStatus.bootstrapActive, isFalse);
    expect(c.state.nativeRuntimeStatus.engineRunning, isTrue);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    expect(local.calls, ['runtime.bootstrap', 'runtime.bootstrap']);
    await _close(t);
  });

  testWidgets('Android local setup never replaces a ready engine or a paired host', (tester) async {
    final ctrl = await _app(tester, local);
    ctrl.state = ctrl.state.copyWith(nativeStatusHydrated: false);
    await _pump(tester);
    expect(find.text(_download), findsNothing);
    ctrl.state = ctrl.state.copyWith(
        nativeStatusHydrated: true,
        nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true, engineState: 'running', engineRunning: true),
        connectionPhase: ConnectionPhase.connected);
    await _pump(tester);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    _pair(ctrl);
    await _pump(tester);
    expect(find.text(_download), findsNothing);
    expect(find.byKey(const ValueKey('chat-local-runtime-setup')), findsNothing);
    expect(local.calls, isEmpty);
    await _close(tester);
  });

  testWidgets('Android installed engine error: restart is not a deployment', (tester) async {
    final ctrl = await _app(tester, local);
    local.status = {'initialized': true, 'engineState': 'error', 'engineError': '启动超时'};
    ctrl.state = ctrl.state.copyWith(
        nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
        connectionPhase: ConnectionPhase.error);
    await _pump(tester);
    await _type(tester);
    expect(find.text('启动超时'), findsOneWidget);
    expect(find.text(_download), findsNothing);
    await tester.tap(find.text('重试启动'));
    await _pump(tester);
    expect(local.calls, ['runtime.restartEngine']);
    local.engine.complete({'ok': false, 'error': '启动超时'});
    await _pump(tester);
    expect(find.text('重试启动'), findsOneWidget);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    ctrl.state = ctrl.state.copyWith(
        nativeRuntimeStatus: const NativeRuntimeStatus(
            initialized: true, engineState: 'running', engineRunning: true),
        connectionPhase: ConnectionPhase.error);
    await _pump(tester);
    expect(find.text('重试连接'), findsOneWidget);
    expect(find.text('本机 DSH 引擎启动异常'), findsNothing);
    expect(local.calls, ['runtime.restartEngine']);
    await _close(tester);
  });

  testWidgets('Android temporary typing keeps setup explicit and private', (tester) async {
    final ctrl = await _app(tester, local);
    ctrl.startTemporaryChat(announce: false);
    await _pump(tester);
    await _type(tester);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(find.textContaining('不进历史'), findsWidgets);
    expect(find.byKey(_draftFailure), findsNothing);
    expect(ctrl.activeDraftScope, isNull);
    expect(ctrl.getComposerDraftForActiveHost(), '检查这份布局');
    ctrl.exitTemporaryChat(silent: true);
    await _pump(tester);
    expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
    expect(local.calls, isEmpty);
    await _close(tester);
  });

  testWidgets('Android local setup discards a delayed status after changing host', (tester) async {
    final ctrl = await _app(tester, local);
    final pending = local.slowStatus = Completer<Object?>();
    final previous = local.checks;
    await tester.tap(_primary(_download));
    await tester.pump();
    await tester.tap(_primary(_download));
    await tester.pump();
    _pair(ctrl);
    await _pump(tester);
    local.slowStatus = null;
    pending.complete({..._status, 'isMeteredNetwork': false});
    await _pump(tester);
    expect(local.calls, isEmpty);
    expect(local.checks - previous, 1);
    expect(find.text(_download), findsNothing);
    await _close(tester);
  });

  testWidgets('Android setup no stale approval after switching to temporary chat', (tester) async {
    final ctrl = await _app(tester, local);
    await tester.tap(_primary(_download));
    await _pump(tester);
    expect(find.text('当前网络按流量计费'), findsOneWidget);
    ctrl.startTemporaryChat(announce: false);
    await _pump(tester);
    await tester.tap(find.text('下载并部署'));
    await _pump(tester);
    expect(ctrl.state.isTemporaryChat, isTrue);
    expect(local.calls, isEmpty);
    ctrl.exitTemporaryChat(silent: true);
    await _pump(tester);
    await _close(tester);
  });

  testWidgets('Android local setup: a fresh ready status supersedes a stale download button',
      (tester) async {
    final ctrl = await _app(tester, local);
    local.status = {'initialized': true, 'engineRunning': true, 'engineState': 'running'};
    await tester.tap(_primary(_download));
    await _pump(tester);
    expect(local.calls, isEmpty);
    expect(ctrl.state.activeHost.isLocal, isTrue);
    expect(ctrl.state.nativeRuntimeStatus.initialized, isTrue);
    expect(find.text(_download), findsNothing);
    await _close(tester);
  });

  testWidgets(
      'Android local setup: an active native bootstrap without percent cannot start a second download',
      (tester) async {
    local.status = {..._status, 'bootstrapActive': true};
    await _app(tester, local);
    expect(find.text(_download), findsNothing);
    expect(find.text('正在部署本机运行环境'), findsOneWidget);
    expect(local.calls, isEmpty);
    await _close(tester);
  });
  testWidgets('Local drawer: one setup action, explicit consent and a single cancellable download',
      (t) async {
    final c = await _app(t, local);
    await _openDrawer(t);
    expect(_side(find.textContaining('局域网')), findsNothing);
    expect(_caption('主机设置'), findsNothing);
    expect(_caption('重新连接'), findsNothing);
    expect(_caption('尚未部署本机环境'), findsOneWidget);
    // The adjacent chat stays mounted behind the drawer, but is excluded
    // from both hit testing and the actual accessibility tree.
    expect(find.semantics.byLabel(_download), findsOne);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    final action = _side(_primary(_download));
    expect(action.hitTestable(), findsOneWidget);
    expect(t.getSize(action).height, greaterThanOrEqualTo(48));
    expect(local.calls, isEmpty);
    await t.tap(action);
    await _pump(t);
    expect(find.text('当前网络按流量计费'), findsOneWidget);
    expect(local.calls, isEmpty);
    await t.tap(find.text('暂不下载'));
    await _pump(t);
    expect(local.calls, isEmpty);
    await t.tap(action);
    await _pump(t);
    await t.tap(find.text('下载并部署'));
    await _pump(t);
    expect(local.calls, ['runtime.bootstrap']);
    expect(_caption(_download), findsNothing);
    await t.tap(_caption('暂停'));
    await _pump(t);
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap']);
    local.status = {..._status, 'hasPartialDownload': true};
    local.bootstrap.complete({'cancelled': true});
    await _pump(t);
    expect(_caption('继续下载').hitTestable(), findsOneWidget);
    expect(c.state.activeHost.isLocal, isTrue);
    await _close(t);
  });

  testWidgets('Local drawer: checking, deployment and start precede stale session sync/errors',
      (t) async {
    final c = await _app(t, local);
    await _openDrawer(t);
    c.state = c.state.copyWith(nativeStatusHydrated: false);
    await _pump(t);
    expect(_caption('等待本机环境信息'), findsOneWidget);
    await t.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 3));
    expect(_side(find.textContaining('未下载环境')), findsNothing);
    expect(_caption(_download), findsNothing);
    c.state = c.state.copyWith(
        nativeStatusHydrated: true,
        loadingSessions: true,
        nativeRuntimeStatus: const NativeRuntimeStatus(bootstrapActive: true, engineState: 'error'),
        connectionPhase: ConnectionPhase.error);
    await _pump(t);
    expect(_caption('正在部署本机环境…'), findsOneWidget);
    expect(_side(find.textContaining('未下载环境')), findsNothing);
    expect(_caption(_download), findsNothing);
    c.state = c.state.copyWith(
        nativeRuntimeStatus: const NativeRuntimeStatus(initialized: true, engineState: 'starting'),
        connectionPhase: ConnectionPhase.connecting);
    await _pump(t);
    expect(_caption('正在启动本机引擎…'), findsOneWidget);
    expect(_side(find.textContaining('正在同步')), findsNothing);
    expect(_caption('重试启动'), findsNothing);
    c.state = c.state.copyWith(
        loadingSessions: false,
        nativeRuntimeStatus: const NativeRuntimeStatus(initialized: true),
        connectionPhase: ConnectionPhase.disconnected);
    await _pump(t);
    expect(_caption('启动').hitTestable(), findsOneWidget);
    expect(_caption('重新连接'), findsNothing);
    c.state = c.state
        .copyWith(nativeRuntimeStatus: const NativeRuntimeStatus(hasBundledRuntimePayloads: true));
    await _pump(t);
    expect(_caption('一键部署').hitTestable(), findsOneWidget);
    expect(_caption(_download), findsNothing);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Local drawer: restart failed engine, reconnect only a running one; never deploy',
      (t) async {
    final c = await _app(t, local);
    final phone = c.state.localHost.copyWith(lastError: 'internal-test-marker');
    local.status = {
      'initialized': true,
      'engineState': 'error',
      'engineError': 'internal-test-marker'
    };
    c.state = c.state.copyWith(
        hosts: [phone],
        nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
        connectionPhase: ConnectionPhase.error);
    await _openDrawer(t);
    expect(_side(find.textContaining('internal-test-marker')), findsNothing);
    expect(c.state.nativeRuntimeStatus.engineError, 'internal-test-marker');
    expect(_caption('本机引擎启动失败'), findsOneWidget);
    expect(_caption(_download), findsNothing);
    await t.tap(_caption('重试启动'));
    await _pump(t);
    expect(local.calls, ['runtime.restartEngine']);
    expect(_caption('重试启动'), findsNothing);
    expect(_caption('正在启动本机引擎…'), findsOneWidget);
    local.engine.complete({'ok': false, 'error': '启动超时'});
    await _pump(t);
    expect(_caption('重试启动'), findsOneWidget);
    local.status = {'initialized': true, 'engineState': 'running', 'engineRunning': true};
    c.state = c.state.copyWith(
        nativeRuntimeStatus: NativeRuntimeStatus.fromMap(local.status),
        connectionPhase: ConnectionPhase.error);
    await _pump(t);
    expect(_caption('重试启动'), findsNothing);
    expect(_caption('本机引擎连接中断'), findsOneWidget);
    await t.tap(_caption('重试连接'));
    await _pump(t);
    expect(local.calls, ['runtime.restartEngine', 'runtime.ensureHealthy']);
    await _close(t);
  });

  testWidgets('Local drawer: cached conversations stay available, no remote probe on setup',
      (t) async {
    final c = await _app(t, local);
    c.state = c.state
        .copyWith(sessions: [const ChatSessionItem(id: 'draft', title: '本周回顾', group: '本机')]);
    await _openDrawer(t);
    expect(_caption('本周回顾'), findsOneWidget);
    expect(_side(find.textContaining('缓存')), findsOneWidget);
    expect(_side(find.textContaining('重试连接')), findsNothing);
    final action = _side(_primary(_download));
    expect(action.hitTestable(), findsOneWidget);
    await t.tap(action);
    await _pump(t);
    c.startTemporaryChat(announce: false);
    await _pump(t);
    await t.tap(find.text('下载并部署'));
    await _pump(t);
    expect(local.calls, isEmpty);
    expect(c.activeDraftScope, isNull);
    c.exitTemporaryChat(silent: true);
    await _close(t);
  });

  testWidgets('Drawer: remote settings, auth and online sessions never inherit local setup',
      (t) async {
    final c = await _app(t, local);
    _pair(c);
    await _openDrawer(t);
    expect(_caption('还没有历史对话'), findsOneWidget);
    expect(_caption(_download), findsNothing);
    final other = c.state.activeHost.copyWith(online: false, bridged: false);
    c.state =
        c.state.copyWith(hosts: [c.state.localHost, other], connectionPhase: ConnectionPhase.error);
    await _pump(t);
    expect(_caption('无法连接到「桌面」'), findsOneWidget);
    expect(_caption('重新连接').hitTestable(), findsOneWidget);
    expect(_caption('主机设置').hitTestable(), findsOneWidget);
    expect(_caption(_download), findsNothing);
    c.state = c.state.copyWith(connectionPhase: ConnectionPhase.needsAuth);
    await _pump(t);
    expect(_caption('立即授权').hitTestable(), findsOneWidget);
    expect(_caption('重新连接'), findsNothing);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Local drawer: ignore delayed repeated setup after host changes', (t) async {
    final c = await _app(t, local);
    await _openDrawer(t);
    final gate = local.slowStatus = Completer<Object?>();
    final before = local.checks;
    final button = _caption(_download);
    await t.tap(button);
    await t.pump();
    await t.tap(button);
    await t.pump();
    _pair(c);
    await _pump(t);
    local.slowStatus = null;
    gate.complete({..._status, 'isMeteredNetwork': false});
    await _pump(t);
    expect(local.checks - before, 1);
    expect(local.calls, isEmpty);
    expect(_caption(_download), findsNothing);
    await _close(t);
  });

  testWidgets('Local drawer: search and large text remain reachable as status changes', (t) async {
    final c = await _app(t, local, size: const Size(320, 695), scale: 2, dark: true);
    await _openDrawer(t);
    final setup = _side(_primary(_download));
    expect(setup.hitTestable(at: const Alignment(0, 0.85)), findsOneWidget);
    final search = _side(find.byType(EditableText));
    await t.enterText(search, '周末');
    t.view.padding = const FakeViewPadding(top: 44);
    t.view.viewInsets = const FakeViewPadding(bottom: 305);
    await _pump(t);
    c.state = c.state.copyWith(
        nativeRuntimeStatus: const NativeRuntimeStatus(initialized: true, engineState: 'error'),
        connectionPhase: ConnectionPhase.error);
    await _pump(t);
    expect(t.widget<EditableText>(search).controller.text, '周末');
    expect(t.widget<EditableText>(search).focusNode.hasFocus, isTrue);
    final button = _side(_primary('重试启动'));
    expect(button, findsOneWidget);
    await t.ensureVisible(button);
    await _pump(t);
    expect(button.hitTestable(), findsOneWidget);
    expect(t.getRect(button).bottom, lessThanOrEqualTo(695 - 305));
    expect(t.widget<EditableText>(search).focusNode.hasFocus, isTrue);
    expect(t.getSize(button).height, greaterThanOrEqualTo(48));
    expect(local.calls, isEmpty);
    await _close(t);
  });
  testWidgets('Local drawer: closed drawer discards a slow unmetered approval check', (t) async {
    await _app(t, local);
    await _openDrawer(t);
    final gate = local.slowStatus = Completer<Object?>();
    await t.tap(_caption(_download));
    await t.pump();
    await t.tapAt(const Offset(400, 435));
    await _pump(t);
    expect(_caption(_download), findsNothing);
    local.slowStatus = null;
    gate.complete({..._status, 'isMeteredNetwork': false});
    await _pump(t);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Local drawer: a stale bundled action never starts a network download', (t) async {
    local.status = {'hasBundledRuntimePayloads': true};
    await _app(t, local);
    await _openDrawer(t);
    local.status = {..._status, 'isMeteredNetwork': false};
    await t.tap(_caption('一键部署'));
    await _pump(t);
    expect(local.calls, isEmpty);
    expect(_caption(_download), findsOneWidget);
    await _close(t);
  });

  testWidgets('Local drawer: docked tablet offers only one installation command', (t) async {
    final c = await _app(t, local, size: const Size(1152, 855));
    c.setTabletSidebarOpen(true);
    await _pump(t);
    expect(_caption('尚未部署本机环境'), findsOneWidget);
    expect(_caption(_download), findsNothing);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Phone drawer owns the visible action but leaves chat geometry intact', (t) async {
    await _app(t, local);
    final banner = find.byKey(const ValueKey('chat-local-runtime-setup'));
    final size = t.getSize(banner);
    expect(Visibility.of(t.element(banner)), isTrue);
    await _openDrawer(t);
    expect(Visibility.of(t.element(banner)), isFalse);
    expect(t.getSize(banner), size);
    expect(_caption(_download).hitTestable(), findsOneWidget);
    await t.binding.handlePopRoute();
    await _pump(t);
    expect(Visibility.of(t.element(banner)), isTrue);
    expect(t.getSize(banner), size);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Cached chat and dock share recovery precedence even with a stale socket error',
      (t) async {
    final c = await _app(t, local, size: const Size(1152, 855));
    c.setTabletSidebarOpen(true);
    c.state = c.state.copyWith(
      sessions: [const ChatSessionItem(id: 'saved', title: '周末安排', group: '常用')],
      activeSessionId: 'saved',
      connectionPhase: ConnectionPhase.error,
    );
    await _pump(t);
    expect(_primary(_download).hitTestable(), findsOneWidget);
    expect(find.text('本机 DSH 引擎启动异常'), findsNothing);
    expect(find.text('本机运行环境尚未下载'), findsOneWidget);
    c.state = c.state.copyWith(
      nativeRuntimeStatus:
          const NativeRuntimeStatus(initialized: true, engineRunning: true, engineState: 'running'),
      connectionPhase: ConnectionPhase.disconnected,
    );
    await _pump(t);
    expect(_primary('重试连接').hitTestable(), findsOneWidget);
    expect(_caption('重试连接'), findsNothing);
    expect(_primary(_download), findsNothing);
    expect(local.calls, isEmpty);
    await _close(t);
  });

  testWidgets('Android core update uses real elapsed feedback and never shows a 48% download',
      (t) async {
    local.status = {..._status, 'initialized': true, 'slotExtracted': true,
      'dshVersion': '0.2.2-rc.5', 'runtimeDownloadBytes': 0};
    final native = GrassBagNativeBridge.instance;
    native.resetEventStream();
    final messenger = t.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_events, (call) async => null);
    addTearDown(() {
      native.resetEventStream();
      messenger.setMockMethodCallHandler(_events, null);
    });
    final ctrl = await _app(t, local, manageEvents: false);
    final automaticBoot = List<String>.of(local.calls);
    Future<void> progress(String stage, int percent, String message, bool canCancel) async {
      await messenger.handlePlatformMessage(
        _events.name,
        _events.codec.encodeSuccessEnvelope({
          'type': 'runtime_progress',
          'data': {'stage': stage, 'percent': percent, 'message': message, 'canCancel': canCancel},
        }), (_) {},
      );
      await _pump(t);
    }

    await progress('upgrade_npm', 48, '正在镜像下载并解包 DSH · 已等待 15 秒', true);
    expect(find.text('正在更新本机 DSH'), findsOneWidget);
    expect(find.textContaining('已等待 15 秒'), findsOneWidget);
    expect(find.textContaining('48%'), findsNothing);
    expect(find.bySemanticsLabel('取消更新'), findsOneWidget);
    expect(ctrl.state.hostStatusBadge(ctrl.state.localHost), '更新 DSH 中');
    expect(ctrl.state.nativeRuntimeStatus.dshVersion, '0.2.2-rc.5');
    expect(local.calls, automaticBoot);

    await _openDrawer(t);
    expect(_caption('正在更新本机 DSH'), findsOneWidget);
    final drawerCancel = _caption('取消更新').hitTestable();
    expect(drawerCancel, findsOneWidget);
    await t.tap(drawerCancel);
    await _pump(t);
    expect(local.calls, [...automaticBoot, 'runtime.cancelBootstrap']);
    expect(find.textContaining('正在取消更新'), findsOneWidget);

    // A late already-started slot switch must never offer cancellation.
    await progress('upgrade_switch', 82, '已校验，正在切换并验证启动…', false);
    expect(_caption('正在更新本机 DSH'), findsOneWidget);
    expect(_caption('取消更新'), findsNothing);
    expect(find.textContaining('82%'), findsNothing);
    await progress('cancelled', 0, '已取消 DSH 更新', false);
    expect(_caption('正在更新本机 DSH'), findsNothing);
    expect(local.calls, [...automaticBoot, 'runtime.cancelBootstrap']);
    await _close(t);
  });

  testWidgets('Android maintenance refused during live core stage without clearing cancellation',
      (t) async {
    local.status = {..._status, 'initialized': true, 'engineRunning': true,
      'slotExtracted': true, 'dshVersion': '0.3.0-rc.2', 'runtimeDownloadBytes': 0};
    final c = await _app(t, local);
    final nav = t.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(nav.push(MaterialPageRoute<void>(
      builder: (_) => SettingsPage(initialSection: SettingsSection.local, onOpenWebUi: () {}),
    )));
    await _pump(t);
    final auto = List<String>.of(local.calls);
    for (final (stage, pct, cancel) in [
      ('upgrade_prepare', 30, true), ('upgrade_npm', 48, true),
      ('upgrade_verify', 70, true), ('upgrade_switch', 82, false),
    ]) {
      await local.progress!(stage, pct, '升级测试 $stage', cancel);
      await _pump(t);
      final repair = find.text('校验 / 修复本机容器');
      await t.ensureVisible(repair);
      await t.tap(repair);
      await _pump(t);
      expect(find.text('正在更新 DSH，更新结束后可校验或修复'), findsOneWidget);
      await c.bootstrapLocalRuntime();
      await c.rebuildLocalContainer('never-send-test-token');
      expect(local.calls, auto);
      expect(local.rebuilds, isEmpty);
      expect(c.state.runtimeProgressStage, stage);
      expect(c.state.runtimeProgressCanCancel, cancel);
    }
    await _close(t);
  });

  testWidgets('Android native refusal cannot clear newer progress before or after its response',
      (t) async {
    final c = await _app(t, local);
    local.admitBootstrap = false;
    final task = c.bootstrapLocalRuntime();
    await c.bootstrapLocalRuntime(); // no second IPC before the first native event
    await _pump(t);
    expect(c.state.runtimeProgressStage, isEmpty);
    expect(local.calls, ['runtime.bootstrap']);
    await local.progress!('upgrade_npm', 48, '现有核心更新', true);
    await _pump(t);
    local.bootstrap.complete({'ok': false, 'error': 'native mutex busy'});
    await task;
    await _pump(t);
    expect(c.state.runtimeProgressStage, 'upgrade_npm');
    expect(c.state.runtimeProgressMsg, '现有核心更新');
    expect(c.state.runtimeProgressCanCancel, isTrue);
    await c.cancelLocalRuntimeBootstrap();
    expect(local.calls, ['runtime.bootstrap', 'runtime.cancelBootstrap']);
    await _close(t);
  });

  testWidgets('core update finished behind a metered approval invalidates it',
      (t) async {
    final c = await _app(t, local);
    await _type(t);
    await t.tap(_primary(_download));
    await _pump(t);
    expect(find.text('当前网络按流量计费'), findsOneWidget);
    final k = c.bootstrapCoreEpoch;
    await local.progress!('upgrade_npm', 48, '另一个核心更新', true);
    await local.progress!('ready', 100, '完成', false);
    await _pump(t);
    expect(c.bootstrapCoreEpoch, greaterThan(k));
    await t.tap(find.text('下载并部署'));
    await _pump(t);
    expect(local.calls, isEmpty);
    expect(find.text('核心状态已变化，请重新确认容器操作。'), findsOneWidget);
    await _close(t);
  });

  test('Android deployment target is not the installed DSH version', () {
    final before = NativeRuntimeStatus.fromMap({
      'dshVersion': '未安装', 'dshBootstrapVersion': '0.3.0-rc.2',
    });
    expect(before.dshVersion, '未安装');
    expect(before.bootstrapCoreLabel, 'DSH v0.3.0-rc.2');
    final after = before.copyWith(dshVersion: '0.2.2-rc.5');
    expect(after.dshVersion, '0.2.2-rc.5');
    expect(after.bootstrapCoreLabel, before.bootstrapCoreLabel);
    expect(before, isNot(after));
    expect(const NativeRuntimeStatus().bootstrapCoreLabel, 'DSH');
  });
}

void _pair(GrassBagController ctrl) {
  const paired = ManagedHost(
      id: 'paired',
      isLocal: false,
      online: true,
      bridged: true,
      name: '桌面',
      address: 'https://example.invalid',
      latency: '4ms');
  ctrl.state = ctrl.state.copyWith(
      hosts: [ctrl.state.localHost, paired],
      activeHostId: paired.id,
      nativeRuntimeStatus: NativeRuntimeStatus.fromMap(_status),
      nativeStatusHydrated: true,
      connectionPhase: ConnectionPhase.connected);
}
