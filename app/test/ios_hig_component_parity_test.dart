import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  await tryLoad('Roboto', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('.SF UI Text', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
  ]);
  await tryLoad('packages/cupertino_icons/CupertinoIcons', [
    '/Users/cake/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  ]);
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

Widget _wrapApp(
  Widget child, {
  required GlobalKey boundaryKey,
  Brightness brightness = Brightness.light,
}) {
  return ProviderScope(
    overrides: [
      appProvider.overrideWith((ref) {
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        return ctrl;
      }),
    ],
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
          builder: (_, c) => GrassBagGlobalToastHost(child: c ?? const SizedBox.shrink()),
          home: child,
        ),
      ),
    ),
  );
}

GbMiniAppPackage _makeScriptingPkg(String id, String tsx) => GbMiniAppPackage(
      id: id,
      name: 'iOS HIG Showcase',
      subtitle: 'Component Parity Suite',
      icon: 'sparkles',
      accent: 'teal',
      initialPage: 'home',
      pages: const {},
      runtimeKind: GbMiniAppRuntimeKind.scripting,
      entryFile: 'index.tsx',
      files: {'index.tsx': tsx},
    );

void main() {
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('iOS HIG Component Fidelity & Observable Two-Way Bindings', () {
    testWidgets(
      'Observable two-way bindings work across Toggle, TextField, SearchBar, Stepper, SegmentedControl, and ProgressView',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const tsx = r'''
import {
  Navigation, NavigationStack, List, Section, Text, Toggle, TextField,
  SearchBar, Stepper, Slider, Picker, SegmentedControl, DatePicker, ColorPicker,
  ProgressView, Button, useObservable,
} from "scripting";

function App() {
  const autoSync = useObservable<boolean>(true);
  const favBtn = useObservable<boolean>(false);
  const agreed = useObservable<boolean>(false);
  const name = useObservable<string>("GrassBag");
  const query = useObservable<string>("");
  const count = useObservable<number>(3);
  const volume = useObservable<number>(65);
  const seg = useObservable<number>(0);
  const color = useObservable<string>("#007AFF");
  const mode = useObservable<string>("auto");

  return (
    <NavigationStack navigationTitle="绑定验证">
      <List>
        <Section header="状态回显">
          <Text>{`sync=${autoSync.value};fav=${favBtn.value};agreed=${agreed.value};name=${name.value};q=${query.value};count=${count.value};seg=${seg.value}`}</Text>
        </Section>
        <Section header="交互控件">
          <Toggle title="自动同步" value={autoSync} />
          <Toggle title="收藏" toggleStyle="button" systemImage="star.fill" value={favBtn} />
          <Toggle title="同意条款" toggleStyle="checkbox" value={agreed} />
          <TextField title="名称" value={name} />
          <SearchBar value={query} placeholder="过滤项…" />
          <Stepper title="并发数" value={count} min={1} max={10} step={1} />
          <Slider label="音量" value={volume} min={0} max={100} unit="%" />
          <SegmentedControl options={["日", "周", "月"]} value={seg} />
          <Picker
            title="运行模式"
            value={mode}
            options={[{ value: "auto", label: "自动" }, { value: "fast", label: "极速" }]}
          />
          <DatePicker title="截止时间" value="2026-12-11T09:30:00" mode="dateAndTime" />
          <ColorPicker title="主题色" value={color} />
          <ProgressView value={0.72} progressViewStyle="circular" title="同步进度" tint="green" />
        </Section>
      </List>
    </NavigationStack>
  );
}

Navigation.present(<App />);
''';

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(GbMiniAppHostRunner(package: _makeScriptingPkg('obs-bind-test', tsx)), boundaryKey: key),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);

        // Initial unwrapped Observable values render cleanly (NOT `{__gb_observable__: ...}`!)
        expect(find.textContaining('sync=true;fav=false;agreed=false;name=GrassBag;q=;count=3;seg=0'), findsOneWidget);
        expect(find.textContaining('__gb_observable__'), findsNothing);

        // Toggle button style updates Observable live
        await tester.tap(find.text('收藏'));
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.textContaining('fav=true'), findsOneWidget);

        // Toggle checkbox style updates Observable live
        await tester.tap(find.text('同意条款'));
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.textContaining('agreed=true'), findsOneWidget);

        // Stepper + button updates Observable live
        await tester.tap(find.byIcon(CupertinoIcons.plus));
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.textContaining('count=4'), findsOneWidget);

        // SegmentedControl updates Observable live
        await tester.tap(find.text('周'));
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.textContaining('seg=1'), findsOneWidget);

        // TextField updates Observable live
        await tester.enterText(find.byType(CupertinoTextField).first, 'HelloiOS');
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.textContaining('name=HelloiOS'), findsOneWidget);
      },
    );

    testWidgets(
      'Renders full iOS Settings & Controls showcase cleanly in Light and Dark modes',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const galleryTsx = r'''
import {
  Navigation, NavigationStack, TabView, Tab, List, Section, VStack, HStack,
  Text, Toggle, Slider, Stepper, Picker, SegmentedControl, DatePicker, ColorPicker,
  DisclosureGroup, LabeledContent, Button, Link, ProgressView, Menu, Divider, useState,
} from "scripting";

function ShowcaseApp() {
  const [darkSync, setDarkSync] = useState(true);
  const [fav, setFav] = useState(true);
  const [checked, setChecked] = useState(true);
  const [vol, setVol] = useState(72);
  const [steps, setSteps] = useState(4);
  const [period, setPeriod] = useState(1);
  const [q, setQ] = useState("");

  return (
    <TabView>
      <Tab title="组件" systemImage="square.grid.2x2.fill" badge="3" value={0}>
        <NavigationStack
          navigationTitle="设置与控件"
          searchable={{ value: q, prompt: "搜索组件或选项…", onChanged: setQ }}
          toolbar={{
            topBarTrailing: [
              <Button key="add" systemImage="plus" action={() => {}} />,
              <Button key="done" title="完成" buttonStyle="borderedProminent" action={() => {}} />,
            ],
          }}
        >
          <List>
            <Section header="常用开关与数值" footer="原生 iOS 18 胶囊开关、滑块、步进器与分段控件">
              <Toggle title="液态玻璃材质" subtitle="启用 iOS 26 实时光学折射" value={darkSync} onChanged={setDarkSync} />
              <HStack spacing={8}>
                <Toggle title="收藏置顶" toggleStyle="button" systemImage="star.fill" value={fav} onChanged={setFav} />
                <Toggle title="自动备份" toggleStyle="checkbox" value={checked} onChanged={setChecked} />
              </HStack>
              <Slider label="玻璃折射强度" value={vol} min={0} max={100} unit="%" onChanged={setVol} />
              <Stepper title="最大并发任务" value={steps} min={1} max={12} onChanged={setSteps} />
              <SegmentedControl options={["日视图", "周视图", "月视图"]} value={period} onChanged={setPeriod} />
            </Section>
            <Section header="选择器与展开分组">
              <Picker title="同步策略" value="wifi" options={[{ value: "wifi", label: "仅 Wi-Fi" }, { value: "all", label: "蜂窝与 Wi-Fi" }]} onChanged={() => {}} />
              <DatePicker title="定时提醒" value="2026-12-11T09:30:00" mode="dateAndTime" onChanged={() => {}} />
              <ColorPicker title="主题强调色" value="#007AFF" onChanged={() => {}} />
              <LabeledContent title="引擎版本" value="v2.6.0 (iOS HIG)" />
              <DisclosureGroup title="高级网络配置" subtitle="直连、代理与超时策略" isExpanded={true}>
                <ProgressView value={0.68} title="缓存索引同步" tint="blue" />
                <ProgressView value={0.82} progressViewStyle="circular" title="健康度 82%" tint="green" />
              </DisclosureGroup>
            </Section>
            <Section header="SwiftUI 按钮与菜单样式">
              <HStack spacing={8}>
                <Button title="主操作" buttonStyle="borderedProminent" systemImage="sparkles" action={() => {}} />
                <Button title="柔和" buttonStyle="bordered" tint="indigo" action={() => {}} />
                <Button title="玻璃" buttonStyle="glass" action={() => {}} />
              </HStack>
              <HStack spacing={10}>
                <Button title="无边框" buttonStyle="borderless" action={() => {}} />
                <Button title="删除" role="destructive" buttonStyle="bordered" action={() => {}} />
                <Link title="官方文档" destination="https://scriptingapp.github.io" />
              </HStack>
              <Menu title="更多动作" systemImage="ellipsis.circle">
                <Section>
                  <Button title="导出备份" systemImage="square.and.arrow.up" action={() => {}} />
                  <Button title="检查更新" systemImage="arrow.clockwise" action={() => {}} />
                </Section>
                <Divider />
                <Button title="清空缓存" role="destructive" systemImage="trash" action={() => {}} />
              </Menu>
            </Section>
          </List>
        </NavigationStack>
      </Tab>
      <Tab title="数据" systemImage="chart.bar.fill" value={1}>
        <Text>数据页</Text>
      </Tab>
      <Tab title="我的" systemImage="person.fill" value={2}>
        <Text>我的页</Text>
      </Tab>
    </TabView>
  );
}

Navigation.present(<ShowcaseApp />);
''';

        for (final mode in [Brightness.light, Brightness.dark]) {
          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapApp(
              GbMiniAppHostRunner(package: _makeScriptingPkg('ios-gallery-${mode.name}', galleryTsx)),
              boundaryKey: key,
              brightness: mode,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 260));
          await tester.pump(const Duration(milliseconds: 260));
          expect(tester.takeException(), isNull);
          expect(find.text('设置与控件'), findsOneWidget);
          expect(find.text('3'), findsOneWidget); // Tab badge!
          await _maybeSaveScreenshot(tester, key, '01_controls_${mode.name}.png');

          // Scroll down to inspect Pickers, DatePicker, ColorPicker, DisclosureGroup, Buttons, Menu!
          await tester.drag(find.byType(CustomScrollView).first, const Offset(0, -420));
          await tester.pumpAndSettle();
          await _maybeSaveScreenshot(tester, key, '02_pickers_buttons_${mode.name}.png');
        }
      },
    );

    testWidgets(
      'Renders Swift Charts, Gauges, LiveActivity, horizontally-safe DataTable, and interactive SwipeActions',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const dataTsx = r'''
import {
  Navigation, NavigationStack, List, Section, HStack, VStack, Text,
  BarChart, LineCategoryChart, DonutChart, Gauge, LiveActivityUI, Table, useState,
} from "scripting";

function DataShowcase() {
  const [swipedMsg, setSwipedMsg] = useState("未滑动");
  return (
    <NavigationStack navigationTitle="数据与灵动岛">
      <List>
        <Section header="灵动岛 & 实时活动">
          <LiveActivityUI title="构建中" leadingText="GrassBag" trailingText="01:42" icon="hammer.fill" compact={true} />
          <LiveActivityUI title="AI 技能流水线" subtitle="已通过 12/12 项自测" trailingText="96%" progress={0.96} icon="sparkles" />
        </Section>
        <Section header="仪表盘">
          <HStack spacing={14}>
            <Gauge value={78} min={0} max={100} label="CPU" minLabel="0" maxLabel="100" tint="blue" />
            <Gauge value={92} min={0} max={100} label="电量" minLabel="0" maxLabel="100" tint="green" />
            <Gauge value={44} min={0} max={100} label="内存" minLabel="0" maxLabel="100" tint="orange" />
          </HStack>
        </Section>
        <Section header="Swift Charts 图表">
          <BarChart
            title="每周活跃次数"
            ruleValue={60}
            ruleLabel="目标"
            data={[
              { label: "周一", value: 42 },
              { label: "周二", value: 68 },
              { label: "周三", value: 54 },
              { label: "周四", value: 86 },
              { label: "周五", value: 73 },
            ]}
          />
          <LineCategoryChart
            title="响应延迟趋势 (ms)"
            data={[
              { label: "10:00", value: 120 },
              { label: "11:00", value: 94 },
              { label: "12:00", value: 108 },
              { label: "13:00", value: 76 },
              { label: "14:00", value: 82 },
            ]}
          />
          <DonutChart
            title="任务分布"
            data={[
              { label: "编程", value: 45 },
              { label: "调研", value: 28 },
              { label: "调试", value: 17 },
              { label: "文档", value: 12 },
            ]}
          />
        </Section>
        <Section header="数据表格 & 左滑操作">
          <Table
            columns={[
              { key: "name", title: "服务名" },
              { key: "region", title: "节点" },
              { key: "latency", title: "延迟", align: "right" },
              { key: "uptime", title: "可用率", align: "right" },
              { key: "status", title: "状态", align: "center" },
            ]}
            rows={[
              { name: "DSH Core", region: "本机", latency: "2ms", uptime: "99.9%", status: "在线" },
              { name: "Skill Hub", region: "东京", latency: "38ms", uptime: "99.8%", status: "在线" },
              { name: "Sync Relay", region: "新加坡", latency: "51ms", uptime: "99.5%", status: "良好" },
            ]}
          />
          <VStack
            swipeActions={{
              actions: [
                { title: "归档", systemImage: "archivebox.fill", tint: "orange", action: () => setSwipedMsg("已归档") },
                { title: "删除", systemImage: "trash", role: "destructive", action: () => setSwipedMsg("已删除") },
              ],
            }}
          >
            <Text>{`左滑试试：${swipedMsg}`}</Text>
          </VStack>
        </Section>
      </List>
    </NavigationStack>
  );
}

Navigation.present(<DataShowcase />);
''';

        for (final mode in [Brightness.light, Brightness.dark]) {
          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapApp(
              GbMiniAppHostRunner(package: _makeScriptingPkg('ios-data-${mode.name}', dataTsx)),
              boundaryKey: key,
              brightness: mode,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 280));
          expect(tester.takeException(), isNull);
          await _maybeSaveScreenshot(tester, key, '03_live_gauge_bar_${mode.name}.png');

          await tester.drag(find.byType(CustomScrollView).first, const Offset(0, -680));
          await tester.pumpAndSettle();
          await _maybeSaveScreenshot(tester, key, '04_charts_table_${mode.name}.png');

          if (mode == Brightness.light) {
            // Verify DonutChart renders center summary readout
            expect(find.text('总计'), findsOneWidget);
            expect(find.text('102'), findsOneWidget);

            // Verify SwipeActions smooth drag + tap
            await tester.ensureVisible(find.text('左滑试试：未滑动'));
            await tester.pumpAndSettle();
            await tester.drag(find.text('左滑试试：未滑动'), const Offset(-140, 0));
            await tester.pumpAndSettle();
            expect(find.text('删除'), findsOneWidget);
            await tester.tap(find.text('删除'));
            await tester.pumpAndSettle();
            expect(find.text('左滑试试：已删除'), findsOneWidget);
          }
        }
      },
    );

    testWidgets(
      'Authentic iOS Alert dialog, ActionSheet confirmationDialog, Sheet overlay, and anchored Menu render & dismiss cleanly',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const modalTsx = r'''
import {
  Navigation, NavigationStack, List, Section, Text, Button, Menu, Divider, useObservable, useState,
} from "scripting";

function ModalDemo() {
  const showAlert = useObservable<boolean>(true);
  const showConfirm = useObservable<boolean>(false);
  const showSheet = useObservable<boolean>(false);
  const [log, setLog] = useState("idle");

  return (
    <NavigationStack
      navigationTitle="原生弹窗"
      alert={{
        isPresented: showAlert,
        title: "确认重置工作区？",
        message: "此操作将清空当前临时缓存，不会影响已保存的小程序源码。",
        actions: [
          { title: "取消", action: () => setLog("alert-cancel") },
          { title: "重置", role: "destructive", action: () => setLog("alert-reset") },
        ],
      }}
      confirmationDialog={{
        isPresented: showConfirm,
        title: "导出格式",
        message: "请选择要打包的小程序导出格式",
        actions: [
          { title: "导出为 .scripting 包", systemImage: "shippingbox", action: () => setLog("export-zip") },
          { title: "永久删除副本", role: "destructive", systemImage: "trash", action: () => setLog("delete-copy") },
        ],
      }}
      sheet={{
        isPresented: showSheet,
        title: "新建配置项",
        content: <Text>原生 iOS Sheet 表单内容</Text>,
      }}
    >
      <List>
        <Section header="交互验证">
          <Text>{`状态: ${log}`}</Text>
          <Button title="打开确认列表" action={() => showConfirm.setValue(true)} />
          <Button title="打开弹窗页" action={() => showSheet.setValue(true)} />
          <Menu title="分组菜单">
            <Section>
              <Button title="刷新状态" systemImage="arrow.clockwise" action={() => setLog("menu-refresh")} />
            </Section>
            <Divider />
            <Button title="危险操作" role="destructive" systemImage="trash" action={() => setLog("menu-danger")} />
          </Menu>
        </Section>
      </List>
    </NavigationStack>
  );
}

Navigation.present(<ModalDemo />);
''';

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            GbMiniAppHostRunner(package: _makeScriptingPkg('ios-modals', modalTsx)),
            boundaryKey: key,
            brightness: Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));
        expect(tester.takeException(), isNull);

        // 1. iOS Alert Dialog visible
        expect(find.text('确认重置工作区？'), findsOneWidget);
        await _maybeSaveScreenshot(tester, key, '05_alert_dark.png');
        await tester.tap(find.text('重置'));
        await tester.pumpAndSettle();
        expect(find.text('状态: alert-reset'), findsOneWidget);
        expect(find.text('确认重置工作区？'), findsNothing);

        // 2. iOS ActionSheet confirmationDialog
        await tester.tap(find.text('打开确认列表'));
        await tester.pumpAndSettle();
        expect(find.text('导出为 .scripting 包'), findsOneWidget);
        await _maybeSaveScreenshot(tester, key, '06_actionsheet_dark.png');
        await tester.tap(find.text('导出为 .scripting 包'));
        await tester.pumpAndSettle();
        expect(find.text('状态: export-zip'), findsOneWidget);

        // 3. iOS Sheet Overlay
        await tester.tap(find.text('打开弹窗页'));
        await tester.pumpAndSettle();
        expect(find.text('原生 iOS Sheet 表单内容'), findsOneWidget);
        await _maybeSaveScreenshot(tester, key, '07_sheet_dark.png');
        await tester.tap(find.byIcon(CupertinoIcons.xmark).first);
        await tester.pumpAndSettle();
        expect(find.text('原生 iOS Sheet 表单内容'), findsNothing);

        // 4. Anchored Liquid Glass Menu with nested <Section> + <Divider>
        await tester.tap(find.text('分组菜单'));
        await tester.pumpAndSettle();
        expect(find.text('刷新状态'), findsOneWidget);
        expect(find.text('危险操作'), findsOneWidget);
        await tester.tap(find.text('刷新状态'));
        await tester.pumpAndSettle();
        expect(find.text('状态: menu-refresh'), findsOneWidget);
      },
    );
  });
}
