import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
// ignore: implementation_imports
import 'package:liquid_glass_widgets/src/renderer/glass_materialize_scope.dart';

Widget _wrapTestApp(
  Widget child, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  Brightness brightness = Brightness.light,
}) {
  return GrassBagGlassTierScope(
    tier: tier,
    opticalStrength: 0.5,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness)
          .toMaterialTheme(),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  tearDown(() {
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.webOpticalEngineOverrideForTesting = null;
  });

  group('Unified atomic materialize reveal (Item #325)', () {
    testWidgets(
      'liquid_glass_widgets path locks glassProgress == contentOpacity (zero 0..0.35 empty shell) on enter & exit',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        final anim = AnimationController(vsync: tester, value: 0.0);
        addTearDown(anim.dispose);

        GlassMaterializeScope? capturedScope;
        await tester.pumpWidget(
          _wrapTestApp(
            Center(
              child: GrassBagMaterializeTransition(
                animation: anim,
                tier: GrassBagGlassTier.liquid,
                scaleFrom: 0.92,
                child: GrassBagGlass(
                  tier: GrassBagGlassTier.liquid,
                  borderRadius: 999,
                  height: 40,
                  elevated: true,
                  child: Builder(
                    builder: (ctx) {
                      capturedScope = GlassMaterializeScope.maybeOf(ctx);
                      return const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14),
                        child: Text('复制'),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        // Sample early (where old GlassMaterializeChoreography had glass>0, content=0),
        // mid, settled, and reverse/exit frames.
        for (final t in <double>[0.0, 0.12, 0.25, 0.35, 0.65, 1.0, 0.45, 0.20, 0.0]) {
          anim.value = t;
          await tester.pump();
          expect(capturedScope, isNotNull, reason: 'scope present at t=$t');
          expect(
            capturedScope!.glassProgress,
            closeTo(t, 1e-6),
            reason: 'glassProgress at t=$t',
          );
          expect(
            capturedScope!.contentOpacity,
            closeTo(t, 1e-6),
            reason: 'contentOpacity must equal glassProgress at t=$t (never 0 while glass > 0!)',
          );
          expect(
            capturedScope!.contentSigma,
            0.0,
            reason: 'zero content blur lag at t=$t',
          );
        }
      },
    );

    testWidgets(
      'selection toolbar renders complete buttons on Frame 0 and animates glass + text strictly in lock-step (liquid_glass_widgets & Android Kyant)',
      (tester) async {
        for (final useKyant in <bool>[false, true]) {
          GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = useKyant;
          GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

          var copied = 0;
          var quoted = 0;
          var selectedAll = 0;

          await tester.pumpWidget(
            _wrapTestApp(
              Stack(
                children: [
                  Positioned.fill(
                    child: buildGrassBagGlassSelectionToolbar(
                      anchors: const TextSelectionToolbarAnchors(
                        primaryAnchor: Offset(200, 260),
                        secondaryAnchor: Offset(200, 300),
                      ),
                      buttonItems: [
                        ContextMenuButtonItem(
                          type: ContextMenuButtonType.copy,
                          onPressed: () => copied++,
                        ),
                        ContextMenuButtonItem(
                          label: '引用回复',
                          onPressed: () => quoted++,
                        ),
                        ContextMenuButtonItem(
                          type: ContextMenuButtonType.selectAll,
                          onPressed: () => selectedAll++,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              tier: GrassBagGlassTier.liquid,
            ),
          );

          // Frame 0: complete buttons are already mounted — never an empty shell!
          expect(find.text('复制'), findsOneWidget);
          expect(find.text('引用回复'), findsOneWidget);
          expect(find.text('全选'), findsOneWidget);

          void assertSynced(String stage) {
            final copyFinder = find.text('复制');
            if (useKyant) {
              final glassFinder = find.ancestor(
                of: copyFinder,
                matching: find.byType(KyantLiquidGlass),
              );
              expect(glassFinder, findsOneWidget, reason: 'kyant $stage');
              final vis = tester.widget<KyantLiquidGlass>(glassFinder).visibility;
              final inkFinder = find.descendant(
                of: glassFinder,
                matching: find.ancestor(
                  of: copyFinder,
                  matching: find.byType(GrassBagControlledOpacity),
                ),
              );
              expect(inkFinder, findsOneWidget, reason: 'kyant ink $stage');
              final inkOpacity =
                  tester.widget<GrassBagControlledOpacity>(inkFinder).opacity;
              expect(
                inkOpacity,
                closeTo(vis, 1e-6),
                reason: 'kyant shell ($vis) and button text ($inkOpacity) must match at $stage',
              );
            } else {
              final copyCtx = tester.element(copyFinder);
              final scope = GlassMaterializeScope.maybeOf(copyCtx);
              expect(scope, isNotNull, reason: 'lgw scope $stage');
              expect(
                scope!.contentOpacity,
                closeTo(scope.glassProgress, 1e-6),
                reason:
                    'lgw shell (${scope.glassProgress}) and button text (${scope.contentOpacity}) must match at $stage',
              );
              expect(scope.contentSigma, 0.0, reason: 'no blur lag at $stage');
            }
          }

          // Sample Frame 0, early (~24ms), mid (~80ms), and settled (~220ms).
          assertSynced('frame-0');
          await tester.pump(const Duration(milliseconds: 24));
          assertSynced('early-24ms');
          await tester.pump(const Duration(milliseconds: 56));
          assertSynced('mid-80ms');
          await tester.pumpAndSettle();
          assertSynced('settled');

          // Real button actions work 100%.
          await tester.tap(find.text('复制'));
          await tester.pump();
          await tester.tap(find.text('引用回复'));
          await tester.pump();
          await tester.tap(find.text('全选'));
          await tester.pump();
          expect(copied, 1);
          expect(quoted, 1);
          expect(selectedAll, 1);
        }
      },
    );

    testWidgets(
      'SelectionArea quote context menu mounts full buttons immediately and invokes quote callback',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        String selectedPlain = '';
        String? quotedText;

        await tester.pumpWidget(
          _wrapTestApp(
            Center(
              child: SelectionArea(
                onSelectionChanged: (content) {
                  selectedPlain = content?.plainText ?? '';
                },
                contextMenuBuilder: buildGrassBagSelectableContextMenuWithQuote(
                  onQuoteSelectedText: (s) => quotedText = s,
                  getSelectedText: () => selectedPlain,
                ),
                child: const Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('GrassBag 液态玻璃一体显现测试正文'),
                ),
              ),
            ),
          ),
        );

        await tester.longPress(find.text('GrassBag 液态玻璃一体显现测试正文'));
        await tester.pump();

        expect(find.text('复制'), findsOneWidget);
        expect(find.text('引用回复'), findsOneWidget);
        expect(find.text('全选'), findsOneWidget);

        // Early frame (32ms): glassProgress and contentOpacity must be strictly equal > 0.
        await tester.pump(const Duration(milliseconds: 32));
        final scope = GlassMaterializeScope.maybeOf(tester.element(find.text('引用回复')));
        expect(scope, isNotNull);
        expect(scope!.glassProgress, greaterThan(0.0));
        expect(scope.contentOpacity, closeTo(scope.glassProgress, 1e-6));

        await tester.pumpAndSettle();
        await tester.tap(find.text('引用回复'));
        await tester.pumpAndSettle();
        expect(quotedText, isNotNull);
        expect(quotedText!.trim(), isNotEmpty);
      },
    );

    testWidgets(
      'buildGrassBagEditableContextMenuWithPasteFallback skips premature partial shell while ClipboardStatus.unknown',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        final ctrl = TextEditingController(text: '输入框选中文本测试');
        addTearDown(ctrl.dispose);
        final focus = FocusNode();
        addTearDown(focus.dispose);

        var pasteFallbackCalled = 0;

        await tester.pumpWidget(
          _wrapTestApp(
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: TextField(
                  controller: ctrl,
                  focusNode: focus,
                  contextMenuBuilder:
                      buildGrassBagEditableContextMenuWithPasteFallback(
                    onEmptyPlainClipboardPaste: () async {
                      pasteFallbackCalled++;
                      return true;
                    },
                  ),
                ),
              ),
            ),
          ),
        );

        // Collapsed empty field with ClipboardStatus.unknown: rawItems is empty,
        // so builder must NOT flash a premature lone "[粘贴]" shell while clipboard check is pending.
        ctrl.text = '';
        ctrl.selection = const TextSelection.collapsed(offset: 0);
        focus.requestFocus();
        await tester.pump();
        final editableState =
            tester.state<EditableTextState>(find.byType(EditableText));
        editableState.clipboardStatus.value = ClipboardStatus.unknown;
        await tester.pump();

        final unknownWidget = buildGrassBagEditableContextMenuWithPasteFallback(
          onEmptyPlainClipboardPaste: () async {
            pasteFallbackCalled++;
            return true;
          },
        )(tester.element(find.byType(EditableText)), editableState);
        expect(unknownWidget, isA<SizedBox>());

        // Once text is selected and clipboard status resolves to notPasteable,
        // the complete button set appears atomically on Frame 0.
        ctrl.text = '输入框选中文本测试';
        ctrl.selection = const TextSelection(baseOffset: 0, extentOffset: 4);
        editableState.clipboardStatus.value = ClipboardStatus.notPasteable;
        await tester.pump();
        await tester.pumpWidget(
          _wrapTestApp(
            Stack(
              children: [
                Positioned.fill(
                  child: buildGrassBagEditableContextMenuWithPasteFallback(
                    onEmptyPlainClipboardPaste: () async {
                      pasteFallbackCalled++;
                      return true;
                    },
                  )(tester.element(find.byType(EditableText)), editableState),
                ),
              ],
            ),
          ),
        );
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('剪切'), findsOneWidget);
        expect(find.text('粘贴'), findsOneWidget);
        expect(find.text('全选'), findsOneWidget);

        await tester.pumpAndSettle();
        await tester.tap(find.text('粘贴'));
        await tester.pumpAndSettle();
        expect(pasteFallbackCalled, 1);
      },
    );

    testWidgets(
      'showGrassBagGlassContextMenu keeps glassProgress == contentOpacity across entrance and exit',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        var tapped = 0;
        await tester.pumpWidget(
          _wrapTestApp(
            Center(
              child: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => showGrassBagGlassContextMenu(
                    ctx,
                    tier: GrassBagGlassTier.liquid,
                    globalAnchor: const Offset(200, 220),
                    quickActions: [
                      GrassBagContextMenuQuickAction(
                        label: '复制',
                        icon: CupertinoIcons.doc_on_doc,
                        onTap: () => tapped++,
                      ),
                    ],
                    items: [
                      GrassBagContextMenuItem(
                        label: '引用消息',
                        icon: CupertinoIcons.quote_bubble,
                        onTap: () => tapped += 10,
                      ),
                    ],
                  ),
                  child: const Text('打开菜单'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开菜单'));
        await tester.pump();
        expect(find.text('引用消息'), findsOneWidget);

        for (final ms in <int>[16, 48, 96, 260]) {
          await tester.pump(Duration(milliseconds: ms));
          final scope = GlassMaterializeScope.maybeOf(
            tester.element(find.text('引用消息')),
          );
          expect(scope, isNotNull, reason: 'context menu scope at +${ms}ms');
          expect(
            scope!.contentOpacity,
            closeTo(scope.glassProgress, 1e-6),
            reason: 'context menu glass and items must sync at +${ms}ms',
          );
        }

        // Tap item to trigger exit and verify exit frames also stay 1:1 locked (no lingering empty shell).
        await tester.tap(find.text('引用消息'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 80));
        if (find.text('引用消息').evaluate().isNotEmpty) {
          final exitScope = GlassMaterializeScope.maybeOf(
            tester.element(find.text('引用消息')),
          );
          expect(exitScope, isNotNull);
          expect(exitScope!.contentOpacity, closeTo(exitScope.glassProgress, 1e-6));
        }
        await tester.pumpAndSettle();
        expect(tapped, 10);
        expect(find.text('引用消息'), findsNothing);
      },
    );

    testWidgets(
      'floating glass buttons inside GrassBagMaterializeTransition inherit visibility on Android Kyant',
      (tester) async {
        GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
        GrassBagGlassConfig.webOpticalEngineOverrideForTesting = false;

        final anim = AnimationController(vsync: tester, value: 0.35);
        addTearDown(anim.dispose);

        await tester.pumpWidget(
          _wrapTestApp(
            Center(
              child: GrassBagMaterializeTransition(
                animation: anim,
                tier: GrassBagGlassTier.liquid,
                scaleFrom: 0.92,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.chevron_down,
                      tier: GrassBagGlassTier.liquid,
                      onTap: () {},
                    ),
                    const SizedBox(width: 8),
                    GrassBagGlassPillButton(
                      tier: GrassBagGlassTier.liquid,
                      onTap: () {},
                      child: const Text('回到底部'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );

        final kyantWidgets = tester
            .widgetList<KyantLiquidGlass>(find.byType(KyantLiquidGlass))
            .toList();
        expect(kyantWidgets.length, 2);
        for (final k in kyantWidgets) {
          expect(k.visibility, closeTo(0.35, 1e-6));
        }

        anim.value = 1.0;
        await tester.pump();
        for (final k in tester.widgetList<KyantLiquidGlass>(find.byType(KyantLiquidGlass))) {
          expect(k.visibility, closeTo(1.0, 1e-6));
        }
      },
    );

    testWidgets(
      'selection toolbar renders cleanly with zero exceptions across Light/Dark and all 3 glass tiers',
      (tester) async {
        for (final brightness in Brightness.values) {
          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(
              _wrapTestApp(
                Stack(
                  children: [
                    Positioned.fill(
                      child: buildGrassBagGlassSelectionToolbar(
                        anchors: const TextSelectionToolbarAnchors(
                          primaryAnchor: Offset(180, 220),
                        ),
                        buttonItems: [
                          ContextMenuButtonItem(
                            type: ContextMenuButtonType.copy,
                            onPressed: () {},
                          ),
                          ContextMenuButtonItem(
                            label: '引用回复',
                            onPressed: () {},
                          ),
                          ContextMenuButtonItem(
                            type: ContextMenuButtonType.selectAll,
                            onPressed: () {},
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                tier: tier,
                brightness: brightness,
              ),
            );
            await tester.pump(const Duration(milliseconds: 60));
            await tester.pumpAndSettle();
            expect(find.text('复制'), findsOneWidget);
            expect(find.text('引用回复'), findsOneWidget);
            expect(find.text('全选'), findsOneWidget);
            expect(
              tester.takeException(),
              isNull,
              reason: 'zero exception for $brightness / $tier',
            );
          }
        }
      },
    );
  });
}
