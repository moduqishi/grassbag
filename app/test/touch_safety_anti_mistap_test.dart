import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui/terminal/terminal_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

class _LoopbackHttpOverrides extends HttpOverrides {}

Widget _wrapGlassTestApp(
  Widget child, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) {
  final lt = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final dk = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  return ProviderScope(
    child: GrassBagGlassTierScope(
      tier: tier,
      opticalStrength: GrassBagGlassConfig.defaultOpticalStrength,
      child: LiquidGlassWidgets.wrap(
        brightnessResolver: Theme.maybeBrightnessOf,
        theme: GrassBagGlassConfig.themeDataFor(lt, dk, tier),
        child: MaterialApp(
          theme: lt.toMaterialTheme(),
          darkTheme: dk.toMaterialTheme(),
          home: Scaffold(body: child),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Anti-Mis-Tap & Touch Gesture Disambiguation Regressions', () {
    testWidgets(
      'GrassBagSegmentedControl ignores off-thumb drags during vertical scroll across Liquid & Solid tiers while allowing clean tap and on-thumb drag',
      (tester) async {
        for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.solid]) {
          var selected = 0;
          final scrollCtrl = ScrollController();
          addTearDown(scrollCtrl.dispose);

          await tester.pumpWidget(
            _wrapGlassTestApp(
              tier: tier,
              SingleChildScrollView(
                controller: scrollCtrl,
                child: Column(
                  children: [
                    const SizedBox(height: 24),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      child: StatefulBuilder(
                        builder: (_, setLocal) => GrassBagSegmentedControl(
                          key: ValueKey('effort-seg-${tier.name}'),
                          labels: const ['关闭', '低', '中', '高', '超高'],
                          selectedIndex: selected,
                          tier: tier,
                          onSelected: (idx) => setLocal(() => selected = idx),
                        ),
                      ),
                    ),
                    const SizedBox(height: 1200),
                  ],
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          final segFinder = find.byKey(ValueKey('effort-seg-${tier.name}'));
          final segRect = tester.getRect(segFinder);

          // 1. Diagonal scroll starting over an UNSELECTED right segment ('超高' at 90% width):
          //    MUST scroll the sheet vertically and NEVER teleport `selected` away from 0!
          final offThumbPos = Offset(segRect.left + segRect.width * 0.90, segRect.center.dy);
          await tester.dragFrom(offThumbPos, const Offset(-32, -110));
          await tester.pumpAndSettle();
          expect(selected, 0, reason: 'Off-thumb diagonal scroll must not mutate effort ($tier)');
          expect(scrollCtrl.offset, greaterThan(20.0));

          // Scroll back to top so the segmented control is visible again.
          scrollCtrl.jumpTo(0);
          await tester.pumpAndSettle();

          // 2. Pure horizontal swipe starting on an UNSELECTED segment ('高' at 70% width):
          //    MUST NOT teleport selection when the user did not grab the active thumb!
          final unselectedHorizPos = Offset(segRect.left + segRect.width * 0.70, segRect.center.dy);
          await tester.dragFrom(unselectedHorizPos, const Offset(48, 0));
          await tester.pumpAndSettle();
          expect(selected, 0, reason: 'Off-thumb horizontal brush must not teleport thumb ($tier)');

          // 3. Clean stationary tap on '高' (segment index 3) selects it cleanly!
          final tapHighPos = Offset(segRect.left + segRect.width * 0.70, segRect.center.dy);
          await tester.tapAt(tapHighPos);
          await tester.pumpAndSettle();
          expect(selected, 3);

          // 4. Dragging starting ON the currently selected thumb ('高' at 70% width) left to '低' (30% width) works!
          final onThumbDrag = await tester.startGesture(tapHighPos);
          await tester.pump(const Duration(milliseconds: 24));
          for (var i = 0; i < 8; i++) {
            await onThumbDrag.moveBy(Offset(-segRect.width * 0.05, 0));
            await tester.pump(const Duration(milliseconds: 16));
          }
          await onThumbDrag.up();
          await tester.pumpAndSettle();
          expect(selected, 1, reason: 'On-thumb horizontal drag should select segment 1 ($tier)');
        }
      },
    );

    testWidgets(
      'GrassBagGlassSwitch and GrassBagGlassSlider inside vertical ListView never hijack diagonal vertical scrolls',
      (tester) async {
        var switchVal = false;
        var sliderVal = 0.25;
        final scrollCtrl = ScrollController();
        addTearDown(scrollCtrl.dispose);

        await tester.pumpWidget(
          _wrapGlassTestApp(
            ListView(
              controller: scrollCtrl,
              children: [
                const SizedBox(height: 24),
                StatefulBuilder(
                  builder: (_, setLocal) => Column(
                    children: [
                      Center(
                        child: GrassBagGlassSwitch(
                          key: const ValueKey('scroll-safe-switch'),
                          value: switchVal,
                          tier: GrassBagGlassTier.liquid,
                          onChanged: (v) => setLocal(() => switchVal = v),
                        ),
                      ),
                      const SizedBox(height: 24),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: GrassBagGlassSlider(
                          key: const ValueKey('scroll-safe-slider'),
                          value: sliderVal,
                          min: 0.0,
                          max: 1.0,
                          tier: GrassBagGlassTier.liquid,
                          onChanged: (v) => setLocal(() => sliderVal = v),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 1200),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Diagonal vertical scroll starting directly on the switch (6px horizontal jitter > old 3px slop!)
        final swCenter = tester.getCenter(find.byKey(const ValueKey('scroll-safe-switch')));
        await tester.dragFrom(swCenter, const Offset(6, -120));
        await tester.pumpAndSettle();
        expect(switchVal, isFalse);
        expect(scrollCtrl.offset, greaterThan(40.0));

        scrollCtrl.jumpTo(0);
        await tester.pumpAndSettle();

        // Diagonal vertical scroll starting directly on the slider (8px horizontal jitter > old 4px slop!)
        final slRight = tester.getRect(find.byKey(const ValueKey('scroll-safe-slider')));
        await tester.dragFrom(
          Offset(slRight.right - 24, slRight.center.dy),
          const Offset(8, -120),
        );
        await tester.pumpAndSettle();
        expect(sliderVal, closeTo(0.25, 0.001));
        expect(scrollCtrl.offset, greaterThan(40.0));
      },
    );

    testWidgets(
      'GrassBagGlassLongPressTrigger ignores horizontal drift inside wide trigger and blocks accidental 1-motion release on destructive items',
      (tester) async {
        var safeSelected = false;
        var destructiveSelected = false;

        await tester.pumpWidget(
          _wrapGlassTestApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 48),
                child: GrassBagGlassLongPressTrigger(
                  key: const ValueKey('wide-pill-trigger'),
                  tier: GrassBagGlassTier.frosted,
                  menuBuilder: (_) => GrassBagLongPressMenuSpec(
                    headerTitle: '防误触菜单',
                    preferAbove: true,
                    items: [
                      GrassBagContextMenuItem(
                        icon: CupertinoIcons.sparkles,
                        label: '安全选项',
                        onTap: () => safeSelected = true,
                      ),
                      GrassBagContextMenuItem(
                        icon: CupertinoIcons.trash,
                        label: '清空当前草稿',
                        destructive: true,
                        onTap: () => destructiveSelected = true,
                      ),
                    ],
                  ),
                  child: Container(
                    width: 220,
                    height: 40,
                    alignment: Alignment.center,
                    decoration: const ShapeDecoration(
                      color: Color(0x220088FF),
                      shape: StadiumBorder(),
                    ),
                    child: const Text('宽胶囊按钮'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final pillRect = tester.getRect(find.byKey(const ValueKey('wide-pill-trigger')));

        // 1. Hold to open menu, drift 40px horizontally STAYING INSIDE the wide pill, then lift:
        //    Menu MUST stay open and zero items may auto-fire!
        final g1 = await tester.startGesture(Offset(pillRect.left + 30, pillRect.center.dy));
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump(const Duration(milliseconds: 260));
        expect(find.text('安全选项'), findsOneWidget);

        await g1.moveBy(const Offset(45, 0));
        await tester.pump(const Duration(milliseconds: 60));
        await g1.up();
        await tester.pumpAndSettle();
        expect(safeSelected, isFalse);
        expect(destructiveSelected, isFalse);
        expect(find.text('安全选项'), findsOneWidget);

        // Dismiss open menu
        await tester.tapAt(const Offset(16, 20));
        await tester.pumpAndSettle();
        expect(find.text('安全选项'), findsNothing);

        // 2. Hold to open menu, slide onto destructive '清空当前草稿', and release in 1 gesture:
        //    Destructive item MUST NOT auto-execute on 1-motion release (requires explicit 2nd tap)!
        final g2 = await tester.startGesture(pillRect.center);
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump(const Duration(milliseconds: 260));
        final destructiveCenter = tester.getCenter(find.text('清空当前草稿'));
        await g2.moveTo(destructiveCenter);
        await tester.pump(const Duration(milliseconds: 80));
        await g2.up();
        await tester.pumpAndSettle();
        expect(destructiveSelected, isFalse);
        expect(find.text('清空当前草稿'), findsOneWidget);

        // Explicit 2nd tap on the destructive row executes it intentionally!
        await tester.tap(find.text('清空当前草稿'));
        await tester.pumpAndSettle();
        expect(destructiveSelected, isTrue);
      },
    );

    testWidgets(
      'showGrassBagSheet does not slam closed when flinging a scrolled list back up to offset 0',
      (tester) async {
        late BuildContext hostCtx;
        await tester.pumpWidget(
          _wrapGlassTestApp(
            Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox(width: 100, height: 40);
              },
            ),
          ),
        );
        await tester.pumpAndSettle();

        showGrassBagSheet<void>(
          hostCtx,
          title: '模型与思考深度弹窗',
          bodyBuilder: (_) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < 30; i++)
                SizedBox(
                  height: 52,
                  child: Center(child: Text('模型选项 #$i')),
                ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('模型与思考深度弹窗'), findsOneWidget);

        final scrollFinder = find.byType(SingleChildScrollView).first;
        // Scroll down first
        await tester.drag(scrollFinder, const Offset(0, -320));
        await tester.pumpAndSettle();

        // Fast downward fling from scrolled offset back toward top (offset 0):
        // Sheet MUST remain open at offset 0 instead of slamming closed!
        await tester.fling(scrollFinder, const Offset(0, 560), 1600);
        await tester.pumpAndSettle();
        expect(find.text('模型与思考深度弹窗'), findsOneWidget);
      },
    );

    testWidgets(
      'Right-edge chat vertical thumb scrolling never teleports turns via _ChatTurnScrubberRail unless long-pressed',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        GrassBagController.disableAutoAppUpdateCheck = true;
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        final turns = List<NormalizedTurn>.generate(
          10,
          (i) => NormalizedTurn(
            turnId: 'turn-$i',
            userMessage: NormalizedUserMessage(id: 'u-$i', text: '第 $i 轮提问'),
            assistantText: List.filled(8, '第 $i 轮长段回答内容，用于撑满页面高度进行右侧边缘滚动测试。').join('\n\n'),
            status: 'done',
          ),
        );
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          activeSessionId: 'sess-scrub-safe',
          sessions: const [
            ChatSessionItem(id: 'sess-scrub-safe', title: '防误触滚动对话', group: '今天'),
          ],
          turns: turns,
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
              home: const GrassBagShell(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final scrollCtrl =
            tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
        // Conversation opens at bottom; scroll upward slightly into interior so both directions can move.
        await tester.drag(find.byType(CustomScrollView), const Offset(0, 320));
        await tester.pumpAndSettle();
        final settledOffset = scrollCtrl.offset;
        expect(settledOffset, greaterThan(180.0));

        // Tap right on the top of the right-edge scrubber zone (x = 380, y = 180):
        // Must NOT teleport straight back to Turn 0 (offset 0.0)!
        await tester.tapAt(const Offset(380, 180));
        await tester.pumpAndSettle();
        expect((scrollCtrl.offset - settledOffset).abs(), lessThan(5.0));

        // Vertical drag along the right bezel (x = 380) scrolls normally instead of scrubbing turns!
        await tester.dragFrom(const Offset(380, 420), const Offset(0, -140));
        await tester.pumpAndSettle();
        expect(scrollCtrl.offset, greaterThan(settledOffset + 40.0));

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'Upward long-press menus place quickActions and primary items closest to thumb and retain selection across ±48dp curved scrub arc',
      (tester) async {
        var primaryFired = false;
        var quickFired = false;

        await tester.pumpWidget(
          _wrapGlassTestApp(
            Align(
              alignment: Alignment.bottomLeft,
              child: Padding(
                padding: const EdgeInsets.only(left: 24, bottom: 36),
                child: GrassBagGlassLongPressTrigger(
                  key: const ValueKey('bottom-thumb-trigger'),
                  tier: GrassBagGlassTier.liquid,
                  isCircle: true,
                  menuBuilder: (_) => GrassBagLongPressMenuSpec(
                    headerTitle: '拇指就近菜单',
                    preferAbove: true,
                    quickActions: [
                      GrassBagContextMenuQuickAction(
                        label: '相册',
                        icon: CupertinoIcons.photo_fill,
                        onTap: () => quickFired = true,
                      ),
                      GrassBagContextMenuQuickAction(
                        label: '终端',
                        icon: CupertinoIcons.chevron_left_slash_chevron_right,
                        onTap: () {},
                      ),
                    ],
                    items: [
                      GrassBagContextMenuItem(
                        label: '首选高频操作',
                        icon: CupertinoIcons.bolt_fill,
                        onTap: () => primaryFired = true,
                      ),
                      GrassBagContextMenuItem(
                        label: '次级设置项',
                        icon: CupertinoIcons.gear,
                        dividerBefore: true,
                        onTap: () {},
                      ),
                    ],
                  ),
                  child: const SizedBox(
                    width: 40,
                    height: 40,
                    child: Center(child: Icon(CupertinoIcons.add)),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final trigCenter = tester.getCenter(find.byKey(const ValueKey('bottom-thumb-trigger')));
        final g = await tester.startGesture(trigCenter);
        await tester.pump(const Duration(milliseconds: 380));
        await tester.pump(const Duration(milliseconds: 120));

        // 1. Ergonomic bottom-up layout: quickActions ('相册') closest to bottom trigger,
        //    then items[0] ('首选高频操作'), while items.last ('次级设置项') sits furthest at top!
        final quickY = tester.getCenter(find.text('相册')).dy;
        final primaryY = tester.getCenter(find.text('首选高频操作')).dy;
        final secondaryY = tester.getCenter(find.text('次级设置项')).dy;
        expect(quickY, greaterThan(primaryY));
        expect(primaryY, greaterThan(secondaryY));

        // 2. Curved thumb arc drifting 30dp outside the right edge of the row (< 48dp corridor)
        //    STILL selects and commits '首选高频操作' on finger release!
        final primaryRowRect = tester.getRect(
          find.ancestor(
            of: find.text('首选高频操作'),
            matching: find.byType(GestureDetector),
          ).first,
        );
        await g.moveTo(Offset(primaryRowRect.right + 30.0, primaryRowRect.center.dy));
        await tester.pump(const Duration(milliseconds: 60));
        await g.up();
        await tester.pumpAndSettle();
        expect(primaryFired, isTrue);
        expect(quickFired, isFalse);
      },
    );

    testWidgets(
      'Composer keeps separate Android touch targets around 36dp controls and supports one-trip model and effort selection',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 892));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await HttpOverrides.runWithHttpOverrides(() async {
          late final HttpServer server;
          var rev = 1;
          await tester.runAsync(() async {
            server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            server.listen((req) async {
              if (req.uri.path == '/gbridge/v1/stream') {
                final ws = await WebSocketTransformer.upgrade(req);
                ws.add(jsonEncode({
                  'type': 'welcome',
                  'serverVersion': '0.2.0',
                  'dshVersion': '0.2.2-rc.5',
                  'seq': 1,
                }));
                ws.listen((_) {}, onError: (_) {});
                return;
              }
              req.response.statusCode = 200;
              req.response.headers.contentType = ContentType.json;
              if (req.uri.path == '/gbridge/v1/connect') {
                req.response.write(jsonEncode({'ok': true, 'token': 't'}));
              } else if (req.uri.path == '/gbridge/v1/capabilities') {
                req.response.write(jsonEncode({
                  'v': 1,
                  'dshVersion': '0.2.2-rc.5',
                  'bridgeVersion': '0.2.0',
                  'endpoints': ['settings/describe', 'settings/mutate'],
                }));
              } else if (req.uri.path == '/gbridge/v1/settings' && req.method == 'GET') {
                req.response.write(jsonEncode({
                  'v': 1,
                  'namespaces': [
                    {
                      'ns': 'agent-default-model',
                      'revision': rev,
                      'value': {'provider': 'deepseek', 'model': 'deepseek-chat'},
                    },
                  ],
                }));
              } else if (req.uri.path == '/gbridge/v1/settings' && req.method == 'PATCH') {
                await utf8.decoder.bind(req).join();
                rev++;
                req.response.write(jsonEncode({
                  'v': 1,
                  'result': {'revision': rev},
                }));
              } else {
                req.response.write(jsonEncode({'ok': true, 'v': 1}));
              }
              await req.response.close();
            });
          });
          addTearDown(() => tester.runAsync(() => server.close(force: true)));

          GrassBagController.disableAutoAppUpdateCheck = true;
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          final localHost = ctrl.state.localHost.copyWith(
            address: 'http://127.0.0.1:${server.port}',
            token: 't',
            online: true,
            bridged: true,
          );
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            hosts: [localHost],
            activeHostId: localHost.id,
          );
          await tester.runAsync(() async {
            await ctrl.switchHost(localHost.id, savePreviousContext: false);
            for (var i = 0; i < 30 && ctrl.liveClient == null; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 25));
            }
          });
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            connectionPhase: ConnectionPhase.connected,
            activeModelProvider: 'deepseek',
            activeModelId: 'deepseek-chat',
            modelName: 'DeepSeek-Chat',
            modelShort: 'DeepSeek-Chat',
            routableProviders: const ['deepseek'],
            modelGroups: const [
              ModelCatalogGroup(
                id: 'deepseek',
                name: 'DeepSeek',
                routable: true,
                models: [
                  ModelCatalogEntry(
                    id: 'deepseek-chat',
                    name: 'DeepSeek-Chat',
                    providerId: 'deepseek',
                    providerName: 'DeepSeek',
                  ),
                  ModelCatalogEntry(
                    id: 'deepseek-r1',
                    name: 'DeepSeek-R1',
                    providerId: 'deepseek',
                    providerName: 'DeepSeek',
                    defaultEffort: 'medium',
                    efforts: [
                      ModelEffortOption(id: 'low', name: 'Low'),
                      ModelEffortOption(id: 'medium', name: 'Medium'),
                      ModelEffortOption(id: 'high', name: 'High'),
                    ],
                  ),
                ],
              ),
            ],
          );

          final textCtrl = TextEditingController();
          final focusNode = FocusNode();
          addTearDown(textCtrl.dispose);
          addTearDown(focusNode.dispose);

          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
                home: Scaffold(
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: Padding(
                      padding: const EdgeInsets.all(12),
                      child: ChatComposerDock(
                        controller: textCtrl,
                        focusNode: focusNode,
                        onOpenTerminal: () {},
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Tap Model Pill -> open showModelSheet -> tap reasoning model 'DeepSeek-R1':
          // Sheet stays open so user can pick effort '高' in the SAME trip, then auto-closes!
          await tester.tap(find.byKey(const ValueKey('composer-model-pill')));
          await tester.pumpAndSettle();
          expect(find.text('模型与思考深度'), findsOneWidget);

          await tester.tap(find.text('DeepSeek-R1'));
          for (var i = 0;
              i < 30 &&
                  (container.read(appProvider).activeModelId != 'deepseek-r1' ||
                      rev < 2);
              i++) {
            await tester.pump(const Duration(milliseconds: 20));
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          }
          await tester.pumpAndSettle();
          expect(container.read(appProvider).activeModelId, 'deepseek-r1');
          // Sheet stays open with '完成' badge and live effort selector!
          expect(find.byKey(const ValueKey('model-sheet-done-btn')), findsOneWidget);

          await tester.tap(find.text('高').first);
          for (var i = 0;
              i < 30 &&
                  (container.read(appProvider).modelEffortId != 'high' ||
                      rev < 3);
              i++) {
            await tester.pump(const Duration(milliseconds: 20));
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          }
          await tester.pumpAndSettle();
          expect(container.read(appProvider).modelEffortId, 'high');
          expect(find.text('模型与思考深度'), findsNothing);

          // The visible glass remains compact; its independent hit target is larger.
          Rect checkPill(String key) {
            final pill = find.byKey(ValueKey(key));
            final hit = tester.getRect(pill);
            final glass = tester.getRect(find.descendant(
              of: pill,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ));
            expect(hit.height, 48.0);
            expect(hit.width, greaterThanOrEqualTo(48.0));
            expect(glass.height, 36.0);
            expect(glass.center.dy, closeTo(hit.center.dy, 0.01));
            return hit;
          }

          final modelRect = checkPill('composer-model-pill');
          final effortRect = checkPill('composer-effort-chip');
          expect(effortRect.left, greaterThanOrEqualTo(modelRect.right + 4.0));

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 32));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
        }, _LoopbackHttpOverrides());
      },
    );

    testWidgets(
      'Phone active chat exposes 1-tap Title Pill conversation menu + dedicated Workbench button, and Drawer rows support swipe-to-pin & swipe-left actions',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(390, 844));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        GrassBagController.disableAutoAppUpdateCheck = true;
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'pending-session-phone-nav',
          sessions: const [
            ChatSessionItem(
              id: 'pending-session-phone-nav',
              title: '手机端顶栏与抽屉手势测试',
              group: '今天',
            ),
          ],
          turns: const [
            NormalizedTurn(
              turnId: 't-1',
              status: 'completed',
              userMessage: NormalizedUserMessage(id: 'u-1', text: '测试顶栏'),
              assistantText: '已完成。',
            ),
          ],
        );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: const GrassBagShell(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Dedicated Phone Workbench button exists while keeping Title Pill dead-centered!
        expect(find.byKey(const ValueKey('top-right-workbench-phone')), findsOneWidget);
        final titlePill = find
            .ancestor(
              of: find.text('手机端顶栏与抽屉手势测试'),
              matching: find.byType(GrassBagGlassPillButton),
            )
            .first;
        expect(tester.getRect(titlePill).center.dx, closeTo(195.0, 0.5));

        // 2. Short-tapping Title Pill on Phone opens Conversation Action Menu (Search / Outline / Rename)!
        await tester.tap(titlePill);
        await tester.pumpAndSettle();
        expect(find.text('搜索'), findsOneWidget);
        expect(find.text('大纲'), findsOneWidget);
        expect(find.text('重命名对话'), findsOneWidget);
        await tester.tapAt(const Offset(16, 20));
        await tester.pumpAndSettle();

        // 3. Open Phone Drawer and test swipe-right to Pin & swipe-left to reveal Archive/Delete!
        await tester.tap(find.byKey(const ValueKey('top-left-false')));
        await tester.pumpAndSettle();

        final rowFinder = find.byKey(const ValueKey('row-pending-session-phone-nav'));
        expect(rowFinder, findsOneWidget);
        expect(container.read(appProvider).sessions.first.pinned, isFalse);

        // Swipe right >= 52dp across real vsync frames (`timedDrag`) -> never freezes mid-drag & pins session!
        await tester.timedDrag(
          rowFinder,
          const Offset(88, 0),
          const Duration(milliseconds: 240),
        );
        await tester.pumpAndSettle();
        expect(container.read(appProvider).sessions.first.pinned, isTrue);

        // Swipe left across real vsync frames (`timedDrag`) -> reveals swipe-archive & swipe-delete smoothly!
        await tester.timedDrag(
          find.byKey(const ValueKey('row-pending-session-phone-nav')),
          const Offset(-140, 0),
          const Duration(milliseconds: 240),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('swipe-archive-pending-session-phone-nav')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('swipe-delete-pending-session-phone-nav')),
          findsOneWidget,
        );

        // Swiping right on an already-open left tray closes the tray cleanly WITHOUT accidentally unpinning!
        await tester.timedDrag(
          find.byKey(const ValueKey('row-pending-session-phone-nav')),
          const Offset(160, 0),
          const Duration(milliseconds: 220),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('swipe-delete-pending-session-phone-nav')),
          findsNothing,
        );
        expect(container.read(appProvider).sessions.first.pinned, isTrue);

        // Swipe left again and tap Archive -> archives cleanly!
        await tester.timedDrag(
          find.byKey(const ValueKey('row-pending-session-phone-nav')),
          const Offset(-140, 0),
          const Duration(milliseconds: 240),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('swipe-archive-pending-session-phone-nav')),
          findsOneWidget,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );

    testWidgets(
      'Terminal Ctrl key single-tap toggles once <-> off cleanly without accidental CTRL lock while long-press locks CTRL',
      (tester) async {
        await tester.binding.setSurfaceSize(const Size(412, 820));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        GrassBagController.disableAutoAppUpdateCheck = true;
        final container = ProviderContainer();
        addTearDown(container.dispose);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: const TerminalPage(),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final ctrlKey = find.byKey(const ValueKey('term-extra-key-ctrl'));
        expect(ctrlKey, findsOneWidget);
        expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl')), findsOneWidget);

        // 1st tap -> 'Ctrl•' (once)
        await tester.tap(ctrlKey);
        await tester.pumpAndSettle();
        expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl•')), findsOneWidget);

        // 2nd tap -> immediately cancels back to 'Ctrl' (NEVER locks 'CTRL'!)
        await tester.tap(ctrlKey);
        await tester.pumpAndSettle();
        expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl')), findsOneWidget);
        expect(find.text('CTRL'), findsNothing);

        // Long-press -> intentionally locks 'CTRL'
        await tester.longPress(ctrlKey);
        await tester.pumpAndSettle();
        expect(find.descendant(of: ctrlKey, matching: find.text('CTRL')), findsOneWidget);

        // Single tap clears locked 'CTRL' -> 'Ctrl'
        await tester.tap(ctrlKey);
        await tester.pumpAndSettle();
        expect(find.descendant(of: ctrlKey, matching: find.text('Ctrl')), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });
}
