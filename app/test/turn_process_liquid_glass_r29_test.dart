import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

/// Minimal valid 1x1 PNG bytes for synchronous raster thumbnail testing.
final Uint8List _kSamplePngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

/// A long multi-line reasoning body (>220 chars and >38 lines? No, >=8 lines so
/// header '全屏' + bottom '复制'/'引用'/'收起思考' actions are all visible).
const String _kThinkingBody =
    '第一步：梳理对话消息流中的 5 处附件缩略图外框，确认全部改用 _wrapAttachmentThumbRim 统一渲染 Fresnel 细光边。\n'
    '第二步：检查文件胶囊、思考操作按钮、底部收起思考按钮、子代理实时预览条与 Markdown 脚注块的容器形状与底色。\n'
    '第三步：移除亮色模式下的 t.primary 与 t.dusk 脏染底色和生硬灰框，统一为 RoundedSuperellipseBorder 超椭圆圆角。\n'
    '第四步：展开态思考卡片在 liquid 与 frosted 档切换为清透中性白玻璃垂直微渐变，并挂载 GrassBagFresnelRimPainter。\n'
    '第五步：代码块语言徽章补齐 solid 与 highContrast 档去阴影及轻边降级，确保无障碍与低算力设备清晰可读。\n'
    '第六步：在真实活跃多色穿底背景上渲染改前与改后对比拼图，核验亮暗两色系和三档材质层次清晰度。\n'
    '第七步：补充完整 Widget 单测覆盖 liquid/frosted/solid 三档及 highContrast 高对比度模式。\n'
    '第八步：执行 flutter analyze 与单测验证，确认零告警零回归。';

class _R29StaticController extends GrassBagController {
  _R29StaticController({
    required GrassBagGlassTier glassTier,
    required List<SubagentItem> subagents,
  }) {
    state = state.copyWith(
      glassTier: glassTier,
      subagents: subagents,
    );
  }
}

String _readTurnProcessSource() {
  for (final path in [
    'lib/ui/chat/turn_process_widget.dart',
    'app/lib/ui/chat/turn_process_widget.dart',
  ]) {
    final file = File(path);
    if (file.existsSync()) return file.readAsStringSync();
  }
  throw StateError('Could not locate turn_process_widget.dart');
}

GrassBagFresnelRimPainter? _findNearestFresnelPainter(
  WidgetTester tester,
  Finder target,
) {
  final ancestors = find.ancestor(
    of: target,
    matching: find.byType(CustomPaint),
  );
  for (final el in ancestors.evaluate()) {
    final cp = el.widget as CustomPaint;
    if (cp.foregroundPainter is GrassBagFresnelRimPainter) {
      return cp.foregroundPainter! as GrassBagFresnelRimPainter;
    }
  }
  return null;
}

DecoratedBox? _findNearestForegroundDecoratedBox(
  WidgetTester tester,
  Finder target,
) {
  final ancestors = find.ancestor(
    of: target,
    matching: find.byType(DecoratedBox),
  );
  for (final el in ancestors.evaluate()) {
    final db = el.widget as DecoratedBox;
    if (db.position == DecorationPosition.foreground &&
        db.decoration is ShapeDecoration) {
      return db;
    }
  }
  return null;
}

Container? _findNearestShapeContainer(
  WidgetTester tester,
  Finder target, {
  double? minRadius,
}) {
  final ancestors = find.ancestor(
    of: target,
    matching: find.byType(Container),
  );
  for (final el in ancestors.evaluate()) {
    final c = el.widget as Container;
    final deco = c.decoration;
    if (deco is ShapeDecoration) {
      if (minRadius == null) return c;
      final shape = deco.shape;
      if (shape is RoundedSuperellipseBorder &&
          shape.borderRadius is BorderRadius &&
          (shape.borderRadius as BorderRadius).topLeft.x >= minRadius) {
        return c;
      }
    }
  }
  return null;
}

Future<void> _pumpR29Showcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required String suffix,
  bool highContrast = false,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(440, 2200);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer(
    overrides: [
      appProvider.overrideWith(
        (ref) => _R29StaticController(
          glassTier: tier,
          subagents: const [
            SubagentItem(
              id: 'sa-r29',
              name: 'UI 精修子代理',
              role: '视觉审计',
              status: 'running',
              taskSummary: '核验三档液态玻璃质感',
              outputPreview: '正在比对亮暗双模式 Fresnel 细光边…',
              model: 'Pro',
              durationLabel: '8s',
            ),
          ],
        ),
      ),
    ],
  );
  addTearDown(container.dispose);

  final ctrl = container.read(appProvider.notifier);
  final turn = NormalizedTurn(
    turnId: 'r29-turn-$suffix',
    status: 'completed',
    userMessage: NormalizedUserMessage(
      id: 'r29-msg-$suffix',
      text: '请审查附件缩略图、思考卡片、子代理预览条与 Markdown 脚注的液态玻璃效果。',
      attachments: [
        {
          'id': 'img-1',
          'name': 'preview.png',
          'type': 'image',
          'mimeType': 'image/png',
          'bytes': _kSamplePngBytes,
        },
        {
          'id': 'file-1',
          'name': 'glass-spec.md',
          'mimeType': 'text/markdown',
          'size': 4096,
        },
      ],
    ),
    steps: [
      ReasoningStep(
        id: 'r29-think-$suffix',
        text: _kThinkingBody,
        collapsedPreview: '梳理 5 处缩略图外框与胶囊材质',
        durationMs: 2400,
      ),
      ToolStep(
        callId: 'r29-sub-$suffix',
        name: 'subagent',
        title: '视觉审计子代理',
        status: 'running',
        subagentSessionId: 'sa-r29',
        durationMs: 8100,
      ),
    ],
    assistantText: '已完成 iOS 27 三档液态玻璃精修[^1]。\n\n'
        '```dart\n'
        'final tier = resolveAmbientGlassTier(context);\n'
        'final rim = GrassBagFresnelRimPainter(isDark: t.isDark);\n'
        '```\n\n'
        '[^1]: 脚注示例：liquid / frosted 档去硬框并改用清透中性白玻璃，solid 与高对比度保留细实边。',
  );

  ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
  ctrl.toggleStepExpanded('r29-think-$suffix');

  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        builder: (context, child) {
          final mq = MediaQuery.of(context);
          return MediaQuery(
            data: mq.copyWith(highContrast: highContrast),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: child ?? const SizedBox.shrink(),
            ),
          );
        },
        home: Scaffold(
          backgroundColor: tokens.bgGrouped,
          body: SingleChildScrollView(
            padding: const EdgeInsets.all(14),
            child: TurnView(
              turn: turn,
              isLastTurn: false,
              onOpenTerminal: () {},
              onOpenHostSettings: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 260));
}

void main() {
  test('source contract: all 5 thumbnail rims use _wrapAttachmentThumbRim', () {
    final src = _readTurnProcessSource();
    final rimCalls = '_wrapAttachmentThumbRim('.allMatches(src).length;
    // 1 declaration + 5 call sites = 6
    expect(rimCalls, 6, reason: 'Expected 1 helper definition + 5 thumbnail call sites');
    expect(
      src.contains('decoration: _buildTurnNeutralGlassDecoration('),
      isTrue,
    );
    expect(
      src.contains('t.dusk.withValues(alpha: t.isDark ? 0.16 : 0.08)'),
      isFalse,
      reason: '_InlineSubagentLivePeekRow must no longer use dirty t.dusk fill',
    );
    expect(
      src.contains('t.primary.withValues(alpha: 0.055)'),
      isFalse,
      reason: 'Thinking mini action capsules must no longer use dirty t.primary fill',
    );
    expect(
      src.contains('t.primary.withValues(alpha: 0.06)'),
      isFalse,
      reason: 'Thinking bottom collapse capsule must no longer use dirty t.primary fill',
    );
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';

    for (final tier in [
      GrassBagGlassTier.liquid,
      GrassBagGlassTier.frosted,
      GrassBagGlassTier.solid,
    ]) {
      testWidgets(
        'R29-B2 material verification ($mode / ${tier.name})',
        (tester) async {
          await _pumpR29Showcase(
            tester,
            brightness: brightness,
            tier: tier,
            suffix: '$mode-${tier.name}',
          );
          expect(tester.takeException(), isNull);

          final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          final isSolid = tier == GrassBagGlassTier.solid;
          final isLiquid = tier == GrassBagGlassTier.liquid;
          final isFrosted = tier == GrassBagGlassTier.frosted;

          // 1. Attachment image thumbnail outer rim
          final thumbImg = find.byType(Image).first;
          expect(thumbImg, findsOneWidget);
          final thumbRim = _findNearestFresnelPainter(tester, thumbImg);
          final thumbSolidBox = _findNearestForegroundDecoratedBox(tester, thumbImg);
          if (isSolid) {
            expect(thumbRim, isNull);
            expect(thumbSolidBox, isNotNull);
            final shape = (thumbSolidBox!.decoration as ShapeDecoration).shape
                as RoundedSuperellipseBorder;
            expect(shape.side.color, t.sepStrong);
          } else {
            expect(thumbRim, isNotNull);
            expect(thumbRim!.frosted, isFrosted);
            expect(thumbRim.paintTopSheen, isFalse);
            expect(thumbSolidBox, isNull);
          }

          // 2. File attachment capsule
          final fileChipText = find.text('glass-spec.md');
          expect(fileChipText, findsOneWidget);
          final fileContainer = _findNearestShapeContainer(tester, fileChipText)!;
          final fileDeco = fileContainer.decoration! as ShapeDecoration;
          final fileShape = fileDeco.shape as RoundedSuperellipseBorder;
          final fileRim = _findNearestFresnelPainter(tester, fileChipText);
          if (isSolid) {
            expect(fileDeco.color, t.fill1);
            expect(fileShape.side.color, t.sep);
            expect(fileRim, isNull);
          } else {
            expect(fileDeco.color!.r, closeTo(1.0, 0.01));
            expect(fileDeco.color!.g, closeTo(1.0, 0.01));
            expect(fileDeco.color!.b, closeTo(1.0, 0.01));
            if (brightness == Brightness.light) {
              expect(fileDeco.color!.a, closeTo(isLiquid ? 0.58 : 0.78, 0.01));
            } else {
              expect(fileDeco.color!.a, closeTo(isLiquid ? 0.06 : 0.10, 0.01));
            }
            expect(fileShape.side, BorderSide.none);
            expect(fileRim, isNotNull);
            expect(fileRim!.frosted, isFrosted);
          }

          // 3. Expanded thinking card
          final thinkCard = find.byKey(const ValueKey('thinking-expanded-card'));
          expect(thinkCard, findsOneWidget);
          final thinkContainer = tester.widget<Container>(
            find.descendant(of: thinkCard, matching: find.byType(Container)).first,
          );
          final thinkDeco = thinkContainer.decoration! as ShapeDecoration;
          final thinkShape = thinkDeco.shape as RoundedSuperellipseBorder;
          final thinkRim = _findNearestFresnelPainter(
            tester,
            find.descendant(of: thinkCard, matching: find.byType(Container)).first,
          );
          if (isSolid) {
            expect(thinkDeco.gradient, isNull);
            expect(thinkDeco.color, t.cardSolid);
            expect(thinkShape.side.color, t.sep);
            expect(thinkRim, isNull);
          } else {
            expect(thinkDeco.gradient, isA<LinearGradient>());
            final grad = thinkDeco.gradient! as LinearGradient;
            expect(grad.begin, Alignment.topCenter);
            expect(grad.end, Alignment.bottomCenter);
            for (final c in grad.colors) {
              expect(c.r, closeTo(1.0, 0.01));
              expect(c.g, closeTo(1.0, 0.01));
              expect(c.b, closeTo(1.0, 0.01));
            }
            expect(thinkShape.side, BorderSide.none);
            expect(thinkRim, isNotNull);
            expect(thinkRim!.frosted, isFrosted);
          }

          // 4. Thinking mini action capsule ('全屏') & bottom collapse ('收起思考')
          for (final label in ['全屏', '收起思考']) {
            final btnText = find.text(label);
            expect(btnText, findsOneWidget, reason: 'Expected $label button');
            final btnContainer = _findNearestShapeContainer(tester, btnText)!;
            final btnDeco = btnContainer.decoration! as ShapeDecoration;
            final btnShape = btnDeco.shape as RoundedSuperellipseBorder;
            final btnRim = _findNearestFresnelPainter(tester, btnText);
            if (isSolid) {
              expect(btnDeco.color, t.fill1);
              expect(btnShape.side.color, t.sep);
            } else {
              expect(btnDeco.color!.r, closeTo(1.0, 0.01));
              expect(btnDeco.color!.g, closeTo(1.0, 0.01));
              expect(btnDeco.color!.b, closeTo(1.0, 0.01));
              expect(btnShape.side, BorderSide.none);
              expect(btnRim, isNotNull);
              expect(btnRim!.isPill, isTrue);
              expect(btnRim.frosted, isFrosted);
            }
          }

          // 5. _InlineSubagentLivePeekRow
          final subPeekText = find.text('查看子代理');
          expect(subPeekText, findsOneWidget);
          final subContainer = _findNearestShapeContainer(tester, subPeekText)!;
          final subDeco = subContainer.decoration! as ShapeDecoration;
          final subShape = subDeco.shape as RoundedSuperellipseBorder;
          final subRim = _findNearestFresnelPainter(tester, subPeekText);
          if (isSolid) {
            expect(subDeco.color, t.fill1);
            expect(subShape.side.color, t.sep);
            expect(subRim, isNull);
          } else {
            expect(subDeco.color!.r, closeTo(1.0, 0.01));
            expect(subDeco.color!.g, closeTo(1.0, 0.01));
            expect(subDeco.color!.b, closeTo(1.0, 0.01));
            expect(subShape.side, BorderSide.none);
            expect(subRim, isNotNull);
            expect(subRim!.frosted, isFrosted);
          }

          // 6. Markdown footnote block
          final fnText = find.textContaining('脚注示例');
          expect(fnText, findsOneWidget);
          DecoratedBox? fnBox;
          for (final el in find.ancestor(of: fnText, matching: find.byType(DecoratedBox)).evaluate()) {
            final db = el.widget as DecoratedBox;
            if (db.decoration is ShapeDecoration) {
              fnBox = db;
              break;
            }
          }
          expect(fnBox, isNotNull);
          final fnDeco = fnBox!.decoration as ShapeDecoration;
          final fnShape = fnDeco.shape as RoundedSuperellipseBorder;
          final fnRim = _findNearestFresnelPainter(tester, fnText);
          if (isSolid) {
            expect(fnDeco.color, t.fill1);
            expect(fnShape.side.color, t.sep);
            expect(fnRim, isNull);
          } else {
            expect(fnDeco.color!.r, closeTo(1.0, 0.01));
            expect(fnDeco.color!.g, closeTo(1.0, 0.01));
            expect(fnDeco.color!.b, closeTo(1.0, 0.01));
            expect(fnShape.side, BorderSide.none);
            expect(fnRim, isNotNull);
            expect(fnRim!.innerWell, isTrue);
            expect(fnRim.frosted, isFrosted);
          }

          // 7. Code block language badge dot shadow downgrade
          final pillFinder = find.byKey(const ValueKey('code-lang-pill-dart'));
          expect(pillFinder, findsOneWidget);
          final pillContainer = tester.widget<Container>(pillFinder);
          final pillDeco = pillContainer.decoration! as ShapeDecoration;
          final pillShape = pillDeco.shape as StadiumBorder;
          final dotContainer = tester.widget<Container>(
            find.descendant(of: pillFinder, matching: find.byType(Container)).first,
          );
          final dotDeco = dotContainer.decoration! as BoxDecoration;
          if (isSolid) {
            expect(dotDeco.boxShadow, isNull);
            expect(
              pillShape.side.color,
              t.sep.withValues(alpha: t.isDark ? 0.70 : 0.90),
            );
          } else {
            expect(dotDeco.boxShadow, isNotNull);
            expect(dotDeco.boxShadow, isNotEmpty);
          }
        },
      );
    }

    testWidgets(
      'R29-B2 highContrast accessibility restoration ($mode)',
      (tester) async {
        await _pumpR29Showcase(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          suffix: 'hc-$mode',
          highContrast: true,
        );
        expect(tester.takeException(), isNull);

        // Attachment thumb restores foreground outline & skips Fresnel rim.
        final thumbImg = find.byType(Image).first;
        expect(_findNearestFresnelPainter(tester, thumbImg), isNull);
        expect(_findNearestForegroundDecoratedBox(tester, thumbImg), isNotNull);

        // File chip & subagent peek & collapse restore high-contrast border.
        for (final label in ['glass-spec.md', '全屏', '收起思考', '查看子代理']) {
          final f = find.text(label);
          final c = _findNearestShapeContainer(tester, f)!;
          final deco = c.decoration! as ShapeDecoration;
          final shape = deco.shape as RoundedSuperellipseBorder;
          expect(shape.side, isNot(BorderSide.none), reason: '$label must show crisp border in highContrast');
          expect(shape.side.width, greaterThanOrEqualTo(0.75));
        }

        // Thinking expanded card uses solid cardSolid + crisp border.
        final thinkCard = find.byKey(const ValueKey('thinking-expanded-card'));
        final thinkContainer = tester.widget<Container>(
          find.descendant(of: thinkCard, matching: find.byType(Container)).first,
        );
        final thinkDeco = thinkContainer.decoration! as ShapeDecoration;
        expect(thinkDeco.gradient, isNull);
        expect((thinkDeco.shape as RoundedSuperellipseBorder).side.width, closeTo(0.9, 0.01));

        // Code language badge removes dot shadow and raises hairline width.
        final pillFinder = find.byKey(const ValueKey('code-lang-pill-dart'));
        final pillContainer = tester.widget<Container>(pillFinder);
        final pillShape = (pillContainer.decoration! as ShapeDecoration).shape as StadiumBorder;
        expect(pillShape.side.width, closeTo(0.85, 0.01));
        final dotContainer = tester.widget<Container>(
          find.descendant(of: pillFinder, matching: find.byType(Container)).first,
        );
        expect((dotContainer.decoration! as BoxDecoration).boxShadow, isNull);
      },
    );
  }
}
