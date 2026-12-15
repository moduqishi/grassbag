import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/plugin_detail_page.dart';
import 'package:grassbag/ui/features/plugins_center_page.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';

class _TestAppController extends GrassBagController {
  _TestAppController(
    GrassBagAppState Function(GrassBagAppState base) configure, {
    this.presetDetailResult,
  }) : super() {
    state = configure(state);
  }

  final PresetDetail? presetDetailResult;
  final List<String> setPresetCalls = [];

  @override
  Future<void> refreshPresets({bool silent = true}) async {}

  @override
  Future<PresetDetail?> readPresetDetail(String presetId) async => presetDetailResult;

  @override
  Future<void> setPreset(String presetId, {bool alsoSetDefault = true}) async {
    setPresetCalls.add(presetId);
  }

  @override
  Future<void> refreshPluginsAndCordis({bool silent = false}) async {}

  @override
  Future<PluginBundleDetail> fetchPluginBundleDetail(String name, {bool refresh = false}) async {
    return const PluginBundleDetail(
      status: 'found',
      origin: 'disk',
      path: 'README.md',
      markdown: '# 小码插件文档\n\n支持**独立交互面板**与自定义参数。',
    );
  }
}

Widget _wrapWithState(
  GrassBagAppState Function(GrassBagAppState base) configure,
  Widget child, {
  PresetDetail? presetDetailResult,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  return ProviderScope(
    overrides: [
      appProvider.overrideWith((_) => _TestAppController(configure, presetDetailResult: presetDetailResult)),
    ],
    child: MaterialApp(
      theme: tokens.toMaterialTheme(),
      home: child,
    ),
  );
}

void main() {
  testWidgets('Preset shortcuts stay available past the card and keep offline writes disabled', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_wrapWithState(
      (s) => s.copyWith(
        glassTier: GrassBagGlassTier.solid,
        nativeStatusHydrated: true,
        connectionPhase: ConnectionPhase.disconnected,
        presets: List.generate(14, (i) => PresetOption(
          id: 'builtin-$i', name: '角色 $i', desc: '说明', source: 'builtin',
        )),
      ),
      const PresetsManagerPage(),
    ));
    await tester.pumpAndSettle();
    expect(find.text('智能体角色预设包'), findsOneWidget);

    Future<void> check(Finder action, String field, String submit) async {
      expect(action.hitTestable(), findsOneWidget);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(find.text(field), findsOneWidget);
      final button = find.byWidgetPredicate((w) => w is GrassBagPrimaryGlassButton && w.label == submit);
      expect(tester.widget<GrassBagPrimaryGlassButton>(button).onTap, isNull);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
    }

    await check(find.text('还没有本地预设'), '点击选择本地预设文件', '立即导入预设');
    await tester.drag(find.byType(CustomScrollView).first, const Offset(0, -670));
    await tester.pumpAndSettle();
    expect(find.text('智能体角色预设包').hitTestable(), findsNothing);
    await check(find.byTooltip('导入本地预设'), '点击选择本地预设文件', '立即导入预设');
    await check(find.byTooltip('新建本地预设'), '新建本地预设', '创建并启用预设');
  });

  for (final mode in ['uninstalled', 'disconnected', 'direct', 'connected']) {
    testWidgets('Preset actions are visible once and open both real forms: $mode', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 740);
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final online = mode == 'connected' || mode == 'direct';
      final local = mode == 'uninstalled';
      final host = ManagedHost(
        id: 'desk', name: '电脑', isLocal: false, address: 'https://example.invalid',
        directMode: mode == 'direct', online: online, bridged: mode == 'connected', latency: '--',
      );
      await tester.pumpWidget(_wrapWithState(
        (s) => s.copyWith(
          glassTier: GrassBagGlassTier.solid,
          nativeStatusHydrated: true,
          hosts: [s.localHost, host],
          activeHostId: local ? s.localHost.id : host.id,
          connectionPhase: online ? ConnectionPhase.connected : ConnectionPhase.disconnected,
        ),
        const PresetsManagerPage(),
      ));
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(PresetsManagerPage)), listen: false,
      ).read(appProvider.notifier);
      final hint = mode == 'direct' ? '直连仅支持' : local && !kIsWeb ? '部署并连接' : '连接 DSH 后';
      if (mode != 'connected') expect(find.textContaining(hint), findsOneWidget);
      for (final action in ['导入', '新建']) {
        expect(find.text(action), findsOneWidget);
        expect(find.text(action).hitTestable(), findsOneWidget);
      }
      Future<void> open(String action, String field, String submit) async {
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        expect(find.text(field), findsOneWidget);
        final primary = find.byWidgetPredicate((w) => w is GrassBagPrimaryGlassButton && w.label == submit);
        expect(tester.widget<GrassBagPrimaryGlassButton>(primary).onTap != null, mode == 'connected');
      }
      await open('导入', '点击选择本地预设文件', '立即导入预设');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await open('新建', '新建本地预设', '创建并启用预设');
      final name = find.byWidgetPredicate((w) => w is GrassBagTextField && w.placeholder == '例如：小码酱 / 严谨架构师');
      await tester.enterText(name, 'Only on this host');
      if (!online) {
        controller.state = controller.state.copyWith(connectionPhase: ConnectionPhase.connected);
        await tester.pumpAndSettle();
        expect(find.text('Only on this host'), findsOneWidget);
      }
      controller.state = controller.state.copyWith(activeHostId: local ? host.id : controller.state.localHost.id);
      await tester.pumpAndSettle();
      expect(find.textContaining('主机或对话已切换'), findsOneWidget);
      expect(find.text('Only on this host'), findsNothing);
      expect(find.text('创建并启用预设'), findsNothing);
    });
  }

  testWidgets('PresetsManagerPage displays local vs builtin presets, restart banner, and broken status', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrapWithState(
        (base) => base.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activePresetId: 'lcs',
          presets: const [
            PresetOption(
              id: 'lcs',
              name: '小码酱',
              desc: '纯提示词人设预设',
              isDefault: true,
              source: 'local',
              managedByGrassbag: true,
              editable: true,
              removable: true,
              pendingRestart: true,
              pluginCount: 22,
              hasPersona: true,
            ),
            PresetOption(
              id: 'standard',
              name: '标准模式',
              desc: '官方默认全能力预设',
              isDefault: false,
              source: 'builtin',
            ),
            PresetOption(
              id: 'broken-one',
              name: '故障预设',
              desc: '测试异常展示',
              source: 'plugin',
              broken: 'missing dependency',
            ),
          ],
        ),
        const PresetsManagerPage(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('预设管理'), findsOneWidget);
    expect(find.text('导入本地预设'), findsOneWidget);
    expect(find.text('小码酱'), findsOneWidget);
    expect(find.text('标准模式'), findsOneWidget);
    expect(find.text('新导入或修改的预设待重启生效'), findsOneWidget);
    expect(find.textContaining('missing dependency'), findsOneWidget);
  });

  testWidgets('PresetsManagerPage surfaces bundled (shipped) presets in the built-in section', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrapWithState(
        (base) => base.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activePresetId: 'standard',
          presets: const [
            PresetOption(
              id: 'lcs',
              name: '小码酱',
              desc: '纯提示词人设预设',
              source: 'local',
              managedByGrassbag: true,
              editable: true,
              removable: true,
              bundled: true,
              bundledRev: 1,
              pluginCount: 22,
              hasPersona: true,
            ),
            PresetOption(
              id: 'standard',
              name: '标准模式',
              desc: '官方默认全能力预设',
              isDefault: true,
              source: 'builtin',
            ),
          ],
        ),
        const PresetsManagerPage(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('小码酱'), findsOneWidget);
    expect(find.text('内置'), findsOneWidget);
    expect(find.text('本地'), findsNothing);
    expect(find.textContaining('1 个内置'), findsOneWidget);
    // Bundled presets must not be counted as user-imported local presets.
    expect(find.text('还没有本地预设'), findsOneWidget);
  });

  testWidgets('Preset search survives a shorter refresh, with one recovery and stable export scope', (tester) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    const catalog = [
      PresetOption(id: 'day', name: '日常写作', desc: '润色文字', source: 'local'),
      PresetOption(id: 'brief', name: '会议助手', desc: '整理要点', source: 'local'),
      PresetOption(id: 'standard', name: '标准模式', desc: '日常任务'),
      PresetOption(id: 'light', name: '轻量', desc: '日常问答'),
    ];
    await tester.pumpWidget(_wrapWithState(
      (base) => base.copyWith(
        glassTier: GrassBagGlassTier.solid,
        connectionPhase: ConnectionPhase.connected,
        presets: catalog,
      ),
      const PresetsManagerPage(),
    ));
    await tester.pumpAndSettle();
    final search = find.byType(EditableText);
    await tester.enterText(search, 'STANDARD');
    await tester.pumpAndSettle();
    expect(find.text('标准模式'), findsOneWidget);
    expect(find.text('找到 1 个预设'), findsOneWidget);
    expect(find.text('还没有本地预设'), findsNothing);
    expect(find.byTooltip('导出全部本地预设'), findsOneWidget);

    final scope = ProviderScope.containerOf(tester.element(find.byType(PresetsManagerPage)), listen: false);
    final ctrl = scope.read(appProvider.notifier);
    ctrl.state = ctrl.state.copyWith(presets: catalog.take(2).toList());
    await tester.pumpAndSettle();
    expect(search, findsOneWidget);
    expect(find.text('没有匹配的预设'), findsOneWidget);
    expect(find.text('清除搜索').hitTestable(), findsOneWidget);
    expect(find.byTooltip('导出全部本地预设'), findsOneWidget);
    await tester.tap(find.text('清除搜索'));
    await tester.pumpAndSettle();
    expect(find.text('日常写作'), findsOneWidget);
    expect(find.text('会议助手'), findsOneWidget);
    expect(find.text('没有匹配的预设'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Preset detail sheet shows retry banner on null detail and blocks edit/select when broken', (
    tester,
  ) async {
    await tester.pumpWidget(
      _wrapWithState(
        (base) => base.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activePresetId: 'standard',
          presets: const [
            PresetOption(
              id: 'lcs',
              name: '小码酱',
              desc: '故障测试',
              source: 'local',
              managedByGrassbag: true,
              editable: true,
              removable: true,
              broken: 'workflow-ptc: waiting for ptcRuntime',
            ),
          ],
        ),
        const PresetsManagerPage(),
        presetDetailResult: null,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('小码酱'));
    await tester.pumpAndSettle();

    expect(find.text('预设完整配置读取失败'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('预设存在加载异常（暂不可切换）'), findsOneWidget);
    // Must NEVER show "编辑" when detail is null (otherwise opening edit sheet would open "新建").
    expect(find.text('编辑'), findsNothing);
  });

  testWidgets('PluginsCenterPage fixes third-party toggle lock, hides core bundles, and opens PluginDetailPage with UI launcher', (
    tester,
  ) async {
    final thirdPartyUiPlugin = PluginItem(
      id: 'dshmarket',
      name: '社区插件市场',
      desc: '提供可视化插件浏览与安装面板',
      version: '1.4.2',
      enabled: true,
      removable: true,
      // Upstream DSH sets optional=false on third-party profile plugins — MUST STILL BE TOGGLEABLE!
      optional: false,
      official: false,
      installed: true,
      hasClientUi: true,
      clientPlatform: 'web',
      clientSlots: const ['main', 'sidebar.panellist', 'plugins.bundle.config'],
      clientPanelIds: const ['dshmarket'],
      rows: const [
        PluginRowItem(
          rowId: 'dshmarket-core',
          moduleName: 'dshmarket',
          title: '市场主服务',
          entryId: 'entry-1',
          enabled: true,
          fiberPhase: 'active',
        ),
      ],
    );
    const hiddenBase = PluginItem(
      id: '@deepseek-ai/dsh-base',
      name: 'dsh-base',
      desc: 'hidden core',
      version: '0.2.2',
      enabled: true,
      removable: false,
      optional: false,
      official: true,
      readOnlyReason: 'management-required',
    );

    await tester.pumpWidget(
      _wrapWithState(
        (base) => base.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          plugins: [hiddenBase, thirdPartyUiPlugin],
          dshNamespaces: const [
            DshSettingsNamespace(
              ns: 'dshmarket',
              title: '社区市场配置',
              subtitle: '配置社区插件市场镜像',
              group: 'plugins',
              revision: 1,
              value: {'mirror': 'default'},
              schema: {'type': 'object'},
            ),
          ],
        ),
        const PluginsCenterPage(),
      ),
    );
    await tester.pumpAndSettle();

    // 1. Hidden core bundle is NOT shown; third-party plugin IS shown with a working Switch (NOT "内置核心"!)
    expect(find.text('dsh-base'), findsNothing);
    expect(find.text('内置核心'), findsNothing);
    expect(find.text('社区插件市场'), findsWidgets);
    expect(find.byType(GrassBagGlassSwitch), findsOneWidget);
    expect(find.text('有界面的插件 · 一键打开交互面板'), findsOneWidget);
    expect(find.text('打开'), findsOneWidget);

    // 2. Tapping plugin row opens full Desktop-parity PluginDetailPage!
    await tester.tap(find.text('提供可视化插件浏览与安装面板'));
    await tester.pumpAndSettle();

    expect(find.byType(PluginDetailPage), findsOneWidget);
    expect(find.text('插件交互界面'), findsOneWidget);
    expect(find.text('打开独立面板'), findsOneWidget);
    expect(find.text('打开插件 Web 详情与配置'), findsOneWidget);
    expect(find.text('社区市场配置'), findsOneWidget);
    expect(find.text('市场主服务'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('小码插件文档'),
      250,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('小码插件文档'), findsOneWidget);
  });
}
