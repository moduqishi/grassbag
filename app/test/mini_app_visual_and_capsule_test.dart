import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

Widget _wrapHostApp(Widget child, {Brightness brightness = Brightness.light}) {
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
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
        builder: (_, c) => GrassBagGlobalToastHost(child: c ?? const SizedBox.shrink()),
        home: child,
      ),
    ),
  );
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
  });

  group('GbMiniAppCapsuleLayoutSolver & Auto-Dodging Floating Overlay', () {
    test('parks at top_right when clear, dodges occluded top_right & bottom bar, respects macOS traffic lights', () {
      const viewport = Size(390, 844);
      const safe = EdgeInsets.only(top: 20, bottom: 20);

      // 1. Clear viewport -> ergonomic top_right
      final clear = GbMiniAppCapsuleLayoutSolver.solveBestPosition(
        viewport: viewport,
        safePadding: safe,
        obstacles: const [],
      );
      expect(clear.slotId, 'top_right');
      expect(clear.dodged, isFalse);

      // 2. Top-right button + bottom tab bar -> dodges with 0 collision
      final obstacles = <GbMiniAppObstacle>[
        const GbMiniAppObstacle(rect: Rect.fromLTRB(300, 20, 382, 64), weight: 4.0),
        const GbMiniAppObstacle(rect: Rect.fromLTRB(0, 770, 390, 844), weight: 4.0),
      ];
      final dodged = GbMiniAppCapsuleLayoutSolver.solveBestPosition(
        viewport: viewport,
        safePadding: safe,
        obstacles: obstacles,
      );
      expect(dodged.dodged, isTrue);
      expect(dodged.slotId, isNot('top_right'));
      expect(
        GbMiniAppCapsuleLayoutSolver.computeCollisionScore(
          dodged.offset & GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize,
          obstacles,
        ),
        closeTo(0.0, 0.1),
      );

      // 3. macOS traffic lights reserved on top-left
      final macSlots = GbMiniAppCapsuleLayoutSolver.buildCandidateSlots(
        viewport: const Size(1024, 720),
        safePadding: EdgeInsets.zero,
        reserveMacTrafficLights: true,
      );
      expect(macSlots.any((s) => s.id == 'top_left'), isFalse);
      final snappedLeftTop = GbMiniAppCapsuleLayoutSolver.snapToNearestEdge(
        rawOffset: const Offset(10, 6),
        viewport: const Size(1024, 720),
        safePadding: EdgeInsets.zero,
        reserveMacTrafficLights: true,
      );
      expect(snappedLeftTop.dy, greaterThanOrEqualTo(50.0));

      // 4. Manual drag anchor honored when clear, auto-dodged if new obstacle appears there
      final manualClear = GbMiniAppCapsuleLayoutSolver.solveBestPosition(
        viewport: viewport,
        safePadding: safe,
        obstacles: const [],
        userAnchor: const Offset(300, 360),
      );
      expect(manualClear.slotId, 'user_custom');
      expect(manualClear.dodged, isFalse);

      final manualCollided = GbMiniAppCapsuleLayoutSolver.solveBestPosition(
        viewport: viewport,
        safePadding: safe,
        obstacles: [
          GbMiniAppObstacle(
            rect: (manualClear.offset & GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize).inflate(10),
            weight: 3.0,
          ),
        ],
        userAnchor: manualClear.offset,
      );
      expect(manualCollided.dodged, isTrue);
      expect(
        GbMiniAppCapsuleLayoutSolver.computeCollisionScore(
          manualCollided.offset & GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize,
          [
            GbMiniAppObstacle(
              rect: (manualClear.offset & GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize).inflate(10),
              weight: 3.0,
            ),
          ],
        ),
        closeTo(0.0, 0.1),
      );
    });

    testWidgets('GbMiniAppFloatingOverlay live scanner dodges rendered top-right toolbar button & bottom bar',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _wrapHostApp(
          Scaffold(
            body: GbMiniAppFloatingOverlay(
              layoutSignal: 1,
              onOpenMenu: () {},
              onBackOrClose: () {},
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                    child: Row(
                      children: [
                        const Text('页面标题'),
                        const Spacer(),
                        GbMiniAppAvoidanceRegion(
                          weight: 4.2,
                          label: 'trailing_save',
                          child: Container(
                            key: const Key('save_btn'),
                            width: 72,
                            height: 36,
                            alignment: Alignment.center,
                            child: const Text('保存'),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  GbMiniAppAvoidanceRegion(
                    weight: 4.0,
                    label: 'tab_bar',
                    child: Container(
                      key: const Key('bottom_bar'),
                      height: 64,
                      width: double.infinity,
                      alignment: Alignment.center,
                      child: const Text('底部标签栏'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 350));

      final menuRect = tester.getRect(find.bySemanticsLabel('小程序菜单'));
      final closeRect = tester.getRect(find.bySemanticsLabel('关闭小程序'));
      final capsuleRect = menuRect.expandToInclude(closeRect);
      final saveRect = tester.getRect(find.byKey(const Key('save_btn')));
      final tabRect = tester.getRect(find.byKey(const Key('bottom_bar')));

      expect(capsuleRect.overlaps(saveRect), isFalse, reason: 'Capsule must not overlap top-right button');
      expect(capsuleRect.overlaps(tabRect), isFalse, reason: 'Capsule must not overlap bottom tab bar');
    });
  });

  group('SwiftUI Visual Fidelity, Dark PreferredColorScheme, Modifiers & Real-App Runtime Parity', () {
    test('resolveColor handles all semantic UIKit/SwiftUI names accurately and resolveIcon covers SF Symbols', () {
      final light = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      final dark = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

      expect(GrassBagUiAdapter.resolveColor('secondarySystemBackground', light), light.cardSolid);
      expect(GrassBagUiAdapter.resolveColor('secondarySystemBackground', dark), dark.cardSolid);
      expect(GrassBagUiAdapter.resolveColor('systemGroupedBackground', dark), dark.bgGrouped);
      expect(GrassBagUiAdapter.resolveColor('systemGray2', dark), const Color(0xFF636366));
      expect(GrassBagUiAdapter.resolveColor('systemGray6', light), const Color(0xFFF2F2F7));
      expect(GrassBagUiAdapter.resolveColor({'light': '#111111', 'dark': '#EEEEEE'}, dark), const Color(0xFFEEEEEE));

      expect(GrassBagUiAdapter.resolveIcon('play.tv.fill'), CupertinoIcons.tv_fill);
      expect(GrassBagUiAdapter.resolveIcon('server.rack'), CupertinoIcons.square_stack_3d_up_fill);
      expect(GrassBagUiAdapter.resolveIcon('captions.bubble.fill'), CupertinoIcons.captions_bubble_fill);
      expect(GrassBagUiAdapter.resolveIcon('gobackward.10'), CupertinoIcons.gobackward_10);
      expect(GrassBagUiAdapter.resolveIcon('speaker.slash.fill'), CupertinoIcons.speaker_slash_fill);
    });

    testWidgets(
      'Emby-pattern dark TabView + PageBackdrop + glassEffect + DisclosureGroup VNode + Toolbar + Positioned toast render crisply in Light Mode host',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(1024, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        const appTsx = r'''
import {
  Navigation, NavigationStack, TabView, Tab, ZStack, Rectangle, ScrollView,
  VStack, HStack, Text, Image, Button, DisclosureGroup, EditButton, useState, useObservable,
} from "scripting";

function App() {
  const selection = useObservable<number>(0);
  const showToast = useObservable<boolean>(true);
  const [query, setQuery] = useState<string>("");
  const [expanded, setExpanded] = useState<boolean>(true);
  const glass = UIGlass.regular().tint("#52b54b").interactive();

  return (
    <TabView
      selection={selection}
      preferredColorScheme="dark"
      toast={{ isPresented: showToast, message: "直连已就绪", position: "bottom" }}
    >
      <Tab title="首页" systemImage="house.fill" value={0}>
        <NavigationStack>
          <ZStack>
            <ZStack frame={{ maxWidth: "infinity", maxHeight: "infinity" }} ignoresSafeArea>
              <Rectangle fill={{ colors: ["#0C0E13", "#11141B", "#08090C"], startPoint: "top", endPoint: "bottom" }} />
              <Rectangle fill={{ stops: [{ color: "rgba(82,181,75,0.22)", location: 0 }, { color: "rgba(0,0,0,0)", location: 1 }], startPoint: "top", endPoint: "center" }} />
            </ZStack>
            <ScrollView
              navigationTitle="首页"
              navigationBarTitleDisplayMode="inline"
              searchable={{ value: query, prompt: "搜索影片…", onChanged: setQuery }}
              toolbar={{
                topBarLeading: [<Button key="close" title="关闭" action={() => {}} />],
                topBarTrailing: [<EditButton key="edit" />],
              }}
            >
              <VStack alignment="leading" spacing={14} padding={{ horizontal: 16, top: 18 }} frame={{ maxWidth: 640 }}>
                <Text font="title2" fontWeight="bold" foregroundStyle="white">欢迎回来</Text>
                <Button buttonStyle="plain" action={() => {}}>
                  <HStack spacing={8} frame={{ width: 320, height: 52 }} background={{ style: "white", shape: "capsule" }}>
                    <Image systemName="plus.circle.fill" font="title3" foregroundStyle="black" />
                    <Text font="headline" foregroundStyle="black">添加媒体库</Text>
                  </HStack>
                </Button>
                <Button buttonStyle="plain" action={() => {}}>
                  <HStack spacing={8} frame={{ width: 320, height: 52 }} glassEffect={{ glass, shape: "capsule" }}>
                    <Image systemName="link" font={16} foregroundStyle="white" />
                    <Text font="headline" foregroundStyle="white">播放链接或文件</Text>
                  </HStack>
                </Button>
                <DisclosureGroup
                  isExpanded={expanded}
                  onChanged={setExpanded}
                  label={
                    <HStack spacing={8}>
                      <Text font="headline" foregroundStyle="white">高级分组</Text>
                      <Text font="caption" foregroundStyle="secondary">3 项</Text>
                    </HStack>
                  }
                >
                  <Text foregroundStyle="white">杜比视界直连</Text>
                </DisclosureGroup>
              </VStack>
            </ScrollView>
          </ZStack>
        </NavigationStack>
      </Tab>
      <Tab title="设置" systemImage="gearshape.fill" value={1}>
        <NavigationStack navigationTitle="设置">
          <VStack spacing={10}>
            <Text foregroundStyle="white">播放器设置页</Text>
          </VStack>
        </NavigationStack>
      </Tab>
    </TabView>
  );
}

Navigation.present(<App />);
''';

        final pkg = GbMiniAppPackage(
          id: 'emby-visual-parity-test',
          name: 'Visual Parity Test',
          subtitle: 'Dark mode & modifiers test',
          icon: 'play.tv.fill',
          accent: 'teal',
          initialPage: 'home',
          pages: const {},
          runtimeKind: GbMiniAppRuntimeKind.scripting,
          entryFile: 'index.tsx',
          files: const {'index.tsx': appTsx},
        );

        // Host is explicitly in LIGHT MODE; app requests preferredColorScheme="dark"
        await tester.pumpWidget(_wrapHostApp(GbMiniAppHostRunner(package: pkg), brightness: Brightness.light));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump(const Duration(milliseconds: 350));

        expect(tester.takeException(), isNull);
        expect(find.text('欢迎回来'), findsOneWidget);
        expect(find.text('添加媒体库'), findsOneWidget);
        expect(find.text('播放链接或文件'), findsOneWidget);
        expect(find.text('高级分组'), findsOneWidget);
        expect(find.text('杜比视界直连'), findsOneWidget);
        expect(find.text('编辑'), findsOneWidget);
        expect(find.text('直连已就绪'), findsOneWidget);

        // Zero leaked "Instance of 'ScriptingVNode'" text anywhere!
        final allTexts = find
            .byType(Text)
            .evaluate()
            .map((e) => (e.widget as Text).data ?? '')
            .toList();
        expect(allTexts.where((s) => s.contains('Instance of')), isEmpty);

        // Single non-duplicated search bar (not rendered twice!)
        expect(find.text('搜索影片…'), findsOneWidget);

        // Toast pill stays compact (< 120px tall, never fills screen!)
        final toastRect = tester.getRect(find.text('直连已就绪'));
        expect(toastRect.height, lessThan(60.0));

        // Preferred dark theme took effect even inside a Light Mode host!
        final welcomeCtx = tester.element(find.text('欢迎回来'));
        expect(GrassBagTokens.of(welcomeCtx).isDark, isTrue);

        // Bottom TabView switches cleanly to 设置 tab
        await tester.tap(find.text('设置'));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.text('播放器设置页'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    test('Parser & Runtime real-app parity: generic type alias, as function type, Date.UTC, BigInt, Uint8Array.fill, substr, sync Keychain, LiveActivity factory, MapCameraPosition',
        () async {
      const tsx = r'''
import { Navigation, Text, Keychain, LiveActivity, Device, Script, AppEvents, MapCameraPosition } from "scripting";

export type Track = <T>(label: string, fn: () => T) => T;
const rawReplace = ((s: string) => s.toUpperCase()) as (s: string, ...args: unknown[]) => string;

const utcMs = Date.UTC(2026, 0, 15, 12, 30, 0);
const big = BigInt(1000) + BigInt("234");
const bytes = new Uint8Array(8).fill(7);
const sub = "GrassBagRuntime".substr(5, 3);

Keychain.set("token", "secret-42");
const kcGot = Keychain.get("token");
const kcHas = Keychain.contains("token");
Keychain.remove("token");
const kcAfter = Keychain.get("token");

const MyLA = LiveActivity.register("DemoLA", (s: any) => <Text>{s.title}</Text>);
const laInst = MyLA();
const cam = MapCameraPosition.region({ center: { latitude: 39.9, longitude: 116.4 } });
const unsubNet = Device.addNetworkChangeListener(() => {});
const unsubTab = Script.onHomeTabEvent(() => {});
const unsubPhase = AppEvents.scenePhase.addListener(() => {});
unsubNet();
unsubTab();
unsubPhase();

const summary = [
  rawReplace("ok"),
  utcMs > 0,
  big.toString(),
  bytes.length,
  bytes[3],
  sub,
  kcGot,
  kcHas,
  kcAfter === null,
  typeof laInst.start === "function",
  cam.type,
  Device.screen.width > 0,
].join("|");

Navigation.present(<Text>{summary}</Text>);
''';

      final pkg = GbMiniAppPackage(
        id: 'runtime-parity-test',
        name: 'Runtime Parity',
        subtitle: '',
        icon: 'sparkles',
        accent: 'teal',
        initialPage: 'home',
        pages: const {},
        runtimeKind: GbMiniAppRuntimeKind.scripting,
        entryFile: 'index.tsx',
        files: const {'index.tsx': tsx},
      );

      final bridge = MiniAppHostBridge(package: pkg, persistKv: false);
      await bridge.hydrate();
      final engine = ScriptingEngine(
        files: pkg.files,
        entryFile: pkg.entryFile,
        hostBindingsBuilder: bridge.buildBindings,
      );
      await engine.start();

      expect(engine.lastError, isNull);
      final tree = engine.renderResolvedTree();
      expect(tree, isNotNull);
      expect(
        tree!.children.join(),
        'OK|true|1234|8|7|Bag|secret-42|true|true|true|region|true',
      );
      engine.dispose();
      bridge.dispose();
    });
  });
}
