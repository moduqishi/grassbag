import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/sdui_extensions_page.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _host = ManagedHost(
  id: 'test-paired',
  isLocal: false,
  name: '测试主机',
  address: 'http://127.0.0.1:1',
  latency: '1ms',
  online: true,
  bridged: true,
);

const _legacyRoot = {
  'type': 'column',
  'gap': 12,
  'children': [
    {
      'type': 'row',
      'children': [
        {'type': 'metric', 'label': 'DSH 版本', 'value': '0.3.0-rc.2'},
        {'type': 'metric', 'label': '可用域', 'value': '9/12', 'tone': 'good'},
        {'type': 'metric', 'label': '已发现 RPC', 'value': '219'},
      ],
    },
    {
      'type': 'card',
      'title': '宿主机信息',
      'children': [
        {
          'type': 'kv_list',
          'items': [
            {'key': '主机名', 'value': '测试主机', 'copyable': true},
          ],
        },
      ],
    },
  ],
};

class _SyntheticHostController extends GrassBagController {
  final requests = <String>[];
  bool replacedInspector = false;

  @override
  Future<void> refreshSduiSurfaces({bool silent = false}) async {
    requests.add('list SDUI');
  }

  @override
  Future<SduiView> loadSduiView(String viewId) async {
    requests.add('load $viewId');
    final view = SduiView(
      viewId: viewId,
      title: viewId == 'host-diagnostics' ? '主机运行状态' : '第三方面板',
      root: replacedInspector && viewId == 'host-diagnostics'
          ? const {
              'type': 'column',
              'children': [
                {
                  'type': 'row',
                  'children': [
                    {'type': 'metric', 'label': '可用域', 'value': '第三方数据值'},
                  ],
                },
                {
                  'type': 'button',
                  'id': 'grassbag:host-capability-details',
                  'label': '执行第三方检查',
                },
              ],
            }
          : _legacyRoot,
    );
    state = state.copyWith(sduiViews: {...state.sduiViews, viewId: view});
    return view;
  }

  @override
  Future<String?> invokeSduiAction(String viewId, String actionId,
      [Map<String, dynamic>? payload]) async {
    requests.add('remote action $viewId $actionId');
    return null;
  }
}

Capabilities _manifest({bool android = false}) => Capabilities.fromJson({
      'v': 1,
      'bridgeMode': android ? 'webServer' : 'lan',
      'bootId': 'synthetic-boot',
      'dshVersion': '0.3.0-rc.2',
      'endpointsCount': 219,
      'host': {'name': _host.name, 'isLocalAndroid': android},
      'domains': {
        for (final key in [
          'chat',
          'files',
          'terminal',
          'subagents',
          'jobs',
          'schedule',
          'plugins',
          'settings',
          'sdui',
        ])
          key: {'ok': true},
        'phoneTools': {
          'ok': android,
          if (!android) 'reason': 'not-android-host'
        },
        'experimental': {'ok': !android},
        'webTicket': {'ok': true, 'clientModulesMounted': false},
      },
    });

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 480));
  await tester.pump();
}

Future<_SyntheticHostController> _pump(
  WidgetTester tester,
  Widget screen, {
  Capabilities? caps,
  bool direct = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(320, 695);
  tester.platformDispatcher.textScaleFactorTestValue = 1.3;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  final ctrl = _SyntheticHostController();
  final container = ProviderContainer(overrides: [
    appProvider.overrideWith((_) => ctrl),
  ]);
  addTearDown(container.dispose);
  await tester.pump();
  final host =
      direct ? _host.copyWith(bridged: false, directMode: true) : _host;
  ctrl.setGlassTier(GrassBagGlassTier.solid);
  ctrl.state = ctrl.state.copyWith(
    hosts: [ctrl.state.localHost, host],
    activeHostId: host.id,
    connectionPhase: ConnectionPhase.connected,
    liveCapabilities: caps,
    clearLiveCapabilities: caps == null,
    sduiSurfaces: const [
      SduiSurfaceMeta(id: 'host-diagnostics', title: '主机运行状态'),
      SduiSurfaceMeta(id: 'other', title: '第三方面板'),
    ],
  );
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
          .toMaterialTheme(),
      home: screen,
    ),
  ));
  await _settle(tester);
  return ctrl;
}

Widget _settings() => SettingsPage(
    initialSection: SettingsSection.diagnostics, onOpenWebUi: () {});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);
  final android = TargetPlatformVariant.only(TargetPlatform.android);

  testWidgets(
      'Inspector chrome opens the live details without changing the remote metric',
      (tester) async {
    final ctrl =
        await _pump(tester, const SduiExtensionsPage(), caps: _manifest());
    final details = find.text('能力详情');
    final semantics = tester.ensureSemantics();
    expect(details, findsOneWidget);
    try {
      expect(
          tester
              .getSemantics(details)
              .getSemanticsData()
              .flagsCollection
              .isButton,
          isTrue);
    } finally {
      semantics.dispose();
    }
    expect(find.text('已发现 RPC'), findsOneWidget);
    expect(find.text('219'), findsOneWidget);
    expect(find.text('可用域'), findsOneWidget);
    expect(find.text('9/12'), findsOneWidget);
    expect(find.text('能力详情 · 11/12'), findsNothing);
    final originalCalls = List.of(ctrl.requests);
    await tester.tap(details);
    await _settle(tester);
    expect(find.text('11/12 组可用'), findsOneWidget);
    expect(find.text('手机操作'), findsOneWidget);
    expect(find.text('不适用 · 仅支持本机 Android 容器。'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.textContaining('未加载客户端模块'),
      160,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('可用 · 未加载客户端模块，不影响网页入口。'), findsOneWidget);
    expect(ctrl.requests, originalCalls);
    ctrl.state =
        ctrl.state.copyWith(connectionPhase: ConnectionPhase.reconnecting);
    await _settle(tester);
    expect(find.text('11/12 组可用'), findsNothing);
    expect(find.text('手机操作'), findsNothing);
    expect(find.text('连接主机后可查看能力清单。'), findsOneWidget);
    await tester.tap(find.byTooltip('返回'));
    await _settle(tester);
    expect(find.text('能力详情'), findsOneWidget);
    expect(find.text('11/12 组可用'), findsNothing);
    expect(find.text('9/12'), findsOneWidget);
    await tester.tap(find.text('第三方面板').first);
    await _settle(tester);
    expect(find.text('可用域'), findsOneWidget);
    expect(find.text('9/12'), findsOneWidget);
    expect(find.text('能力详情'), findsNothing);
    expect(tester.takeException(), isNull);
  }, variant: android);

  testWidgets(
      'A replaced host-diagnostics surface keeps its metrics and action identity',
      (tester) async {
    final ctrl =
        await _pump(tester, const SduiExtensionsPage(), caps: _manifest());
    ctrl.replacedInspector = true;
    await ctrl.loadSduiView('host-diagnostics');
    await _settle(tester);
    expect(find.text('可用域'), findsOneWidget);
    expect(find.text('第三方数据值'), findsOneWidget);
    expect(find.text('能力详情'), findsOneWidget);
    await tester.tap(find.text('执行第三方检查'));
    await _settle(tester);
    expect(ctrl.requests.where((value) => value.startsWith('remote action')), [
      'remote action host-diagnostics grassbag:host-capability-details',
    ]);
    expect(find.text('第三方数据值'), findsOneWidget);
    expect(find.text('11/12 组可用'), findsNothing);
    final requests = List.of(ctrl.requests);
    await tester.tap(find.text('能力详情'));
    await _settle(tester);
    expect(find.text('11/12 组可用'), findsOneWidget);
    expect(ctrl.requests, requests);
    expect(tester.takeException(), isNull);
  }, variant: android);

  testWidgets(
      'Settings uses the same availability and hides old details across host changes',
      (tester) async {
    final ctrl =
        await _pump(tester, _settings(), caps: _manifest(android: true));
    final details = find.text('能力详情 · 11/12');
    expect(details, findsOneWidget);
    await tester.tap(details);
    await _settle(tester);
    expect(find.text('11/12 组可用'), findsOneWidget);
    expect(find.text('实验功能'), findsOneWidget);
    expect(find.text('未启用 · 可选功能，不影响正常使用。'), findsOneWidget);
    expect(find.textContaining('仅支持本机 Android 容器'), findsNothing);
    ctrl.state = ctrl.state.copyWith(
      liveCapabilities: Capabilities.fromJson({
        'domains': {
          'chat': {'ok': true},
          'webTicket': {'ok': true, 'clientModulesMounted': false},
          'new-lane': {'ok': false, 'reason': 'synthetic-private-reason'},
        },
      }),
    );
    await _settle(tester);
    expect(find.text('2/3 组可用'), findsOneWidget);
    expect(find.text('11/12 组可用'), findsNothing);
    expect(find.text('其他能力 1'), findsOneWidget);
    expect(find.text('暂不可用 · 主机暂未提供此项。'), findsOneWidget);
    expect(find.textContaining('synthetic-private-reason'), findsNothing);
    expect(ctrl.requests, isEmpty);

    final local = ctrl.state.localHost.copyWith(bridged: true, online: true);
    ctrl.state = ctrl.state.copyWith(
      activeHostId: local.id,
      hosts: [_host, local],
      clearLiveCapabilities: true,
    );
    await _settle(tester);
    expect(find.text('主机已切换，请从当前主机重新打开。'), findsOneWidget);
    expect(find.text('2/3 组可用'), findsNothing);
    expect(find.text('其他能力 1'), findsNothing);
    expect(ctrl.requests, isEmpty);
    expect(tester.takeException(), isNull);
  }, variant: android);

  for (final mode in ['empty', 'null', 'direct']) {
    testWidgets('Settings distinguishes no capability list ($mode)',
        (tester) async {
      await _pump(tester, _settings(),
          caps: switch (mode) {
            'empty' => Capabilities.fromJson({'domains': {}}),
            'direct' => _manifest(),
            _ => null,
          },
          direct: mode == 'direct');
      final label = mode == 'direct' ? '直连' : '尚未收到';
      await tester.tap(find.text('能力详情 · $label'));
      await _settle(tester);
      expect(find.textContaining('组可用'), findsNothing);
      expect(find.text('手机操作'), findsNothing);
      expect(find.text(mode == 'direct' ? '直连模式不提供连接桥的能力清单。' : '尚未收到主机能力清单。'),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: android);
  }
}
