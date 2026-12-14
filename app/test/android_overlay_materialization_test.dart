import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _tier = GrassBagGlassTier.liquid;

Widget _theme(Widget child) => GrassBagGlassTierScope(
      tier: _tier,
      opticalStrength: .5,
      child: MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        home: Scaffold(body: Center(child: child)),
      ),
    );

void main() {
  setUp(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
  });
  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
  });

  testWidgets('platter never paints floating ink, in either direction',
      (tester) async {
    final animation = AnimationController(vsync: tester);
    addTearDown(animation.dispose);
    final key = GlobalKey();
    final target = GlobalKey();
    final panel = GrassBagGlass(
      tier: _tier,
      useSheetSettings: true,
      width: 240,
      height: 112,
      tintColor: Colors.white.withValues(alpha: .72),
      child: Center(
          child: GestureDetector(
        key: target,
        onTap: () {},
        child: const ColoredBox(
          color: Color(0xffff0000),
          child: SizedBox(width: 32, height: 20),
        ),
      )),
    );
    Widget tree(Widget child) => _theme(RepaintBoundary(
          key: key,
          child: ColoredBox(color: const Color(0xff404040), child: child),
        ));
    // Probe a solid foreground mark and the same material without ink.
    // The Flutter software runner exercises Kyant's fallback, not Impeller.
    Future<(int, int, int)> sample() async {
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final value = await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        try {
          final bytes =
              (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
          int channel(int x, int c) =>
              bytes.getUint8((56 * image.width + x) * 4 + c);
          return (channel(120, 0), channel(120, 1), channel(170, 0));
        } finally {
          image.dispose();
        }
      });
      return value!;
    }

    await tester.pumpWidget(tree(GrassBagMaterializeTransition(
      animation: animation,
      tier: _tier,
      scaleFrom: 1,
      child: panel,
    )));
    final samples = <(int, int, int)>[];
    const progress = [0.0, .08, .2, .5, 1.0, .25, 0.0];
    final hit = <bool>[];
    for (final t in progress) {
      animation.value = t;
      await tester.pump();
      samples.add(await sample());
      hit.add(find.byKey(target).hitTestable().evaluate().isNotEmpty);
    }
    for (final (i, t) in progress.indexed) {
      final (red, green, surface) = samples[i];
      expect(red - green, closeTo(255 * t, 2), reason: 'ink at $t');
      expect(surface, closeTo(64 + (samples[4].$3 - 64) * t, 3),
          reason: 'glass at $t');
      expect(hit[i], t > 0);
    }
    expect(samples[4].$3, greaterThan(150));
    await tester.pumpWidget(tree(panel));
    expect(await sample(), samples[4], reason: 'unchanged final appearance');
  });

  testWidgets(
      'real + panel shows its lens before legible ink and keeps the draft',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pump(const Duration(seconds: 16));
    ctrl.setGlassTier(_tier);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    final field = find.byType(EditableText).first;
    await tester.enterText(field, '明天');
    await tester.tap(find.byKey(const ValueKey('composer-plus-btn')));
    await tester.pump();
    final label = find.text('拍照');
    expect(label, findsOneWidget);
    for (final ms in [0, 16, 64, 240]) {
      await tester.pump(Duration(milliseconds: ms));
      _expectSynced(tester, label,
          atStart: ms == 0, atRest: ms == 240, stagedInk: true);
      if (ms == 16) expect(label.hitTestable(), findsNothing);
    }
    await tester.tap(find.byKey(const ValueKey('composer-plus-reference')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.widget<EditableText>(field).controller.text, '明天 @');
    expect(tester.widget<EditableText>(field).focusNode.hasFocus, isTrue);
    expect(label, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets(
      'fade is consumed once, not compounded on inset controls or pages',
      (tester) async {
    final animation = AnimationController(vsync: tester, value: .4);
    addTearDown(animation.dispose);
    const panel = GrassBagGlass(
      tier: _tier,
      useSheetSettings: true,
      padding: EdgeInsets.all(12),
      child: GrassBagGlass(tier: _tier, child: Text('操作')),
    );
    await tester.pumpWidget(_theme(MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: GrassBagMaterializeTransition(
        animation: animation,
        tier: _tier,
        child: panel,
      ),
    )));
    _expectSynced(tester, find.text('操作'));
    expect(
        find.ancestor(
            of: find.text('操作'), matching: find.byType(ScaleTransition)),
        findsNothing);
    // Pages that explicitly fade their own subtree must not gain a second fade.
    await tester.pumpWidget(_theme(GrassBagMaterializeScope(
      animation: animation,
      child: const GrassBagControlledOpacity(
        opacity: .4,
        child: GrassBagGlass(tier: _tier, child: Text('页面')),
      ),
    )));
    expect(
        find.ancestor(
            of: find.text('页面'),
            matching: find.byType(GrassBagControlledOpacity)),
        findsOneWidget);
  });

  testWidgets('context menu shares the reveal, no nested full-plate opacity',
      (tester) async {
    var actions = 0;
    await tester.pumpWidget(_theme(Builder(
        builder: (context) => TextButton(
              onPressed: () => showGrassBagGlassContextMenu(
                context,
                tier: _tier,
                globalAnchor: const Offset(240, 200),
                items: [
                  GrassBagContextMenuItem(
                      label: '置顶对话',
                      icon: Icons.push_pin,
                      onTap: () {
                        actions++;
                      })
                ],
              ),
              child: const Text('打开菜单'),
            ))));
    await tester.tap(find.text('打开菜单'));
    await tester.pump();
    final label = find.text('置顶对话');
    expect(label, findsOneWidget);
    _expectSynced(tester, label, atStart: true);
    await tester.pump(const Duration(milliseconds: 48));
    _expectSynced(tester, label);
    await tester.pumpAndSettle();
    _expectSynced(tester, label, atRest: true);
    await tester.tap(label);
    await tester.pumpAndSettle();
    expect(actions, 1);
    expect(label, findsNothing);
  });
}

void _expectSynced(WidgetTester t, Finder label,
    {bool atStart = false, bool atRest = false, bool stagedInk = false}) {
  final glass =
      find.ancestor(of: label, matching: find.byType(KyantLiquidGlass)).first;
  final vis = t.widget<KyantLiquidGlass>(glass).visibility;
  final ink = find.descendant(
      of: glass,
      matching: find.ancestor(
        of: label,
        matching: find.byType(GrassBagControlledOpacity),
      ));
  if (atStart) {
    expect(vis, 0);
    expect(label.hitTestable(), findsNothing);
  } else if (atRest) {
    expect(vis, 1);
  } else {
    expect(vis, allOf(greaterThan(0), lessThan(1)));
  }
  expect(ink, findsOneWidget);
  final expectedInk = stagedInk
      ? vis * const Interval(0.22, 0.86, curve: Curves.easeInOut).transform(vis)
      : vis;
  expect(t.widget<GrassBagControlledOpacity>(ink).opacity, expectedInk);
  if (atRest || atStart) expect(t.renderObject(ink).debugLayer, isNull);
}
