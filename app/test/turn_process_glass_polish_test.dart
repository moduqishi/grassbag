import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

String _readTurnProcessSource() {
  final candidates = [
    'lib/ui/chat/turn_process_widget.dart',
    'app/lib/ui/chat/turn_process_widget.dart',
  ];
  for (final p in candidates) {
    final f = File(p);
    if (f.existsSync()) return f.readAsStringSync();
  }
  throw StateError('Could not locate lib/ui/chat/turn_process_widget.dart');
}

Future<void> _pumpShowcase(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required String suffix,
  bool expandThinking = true,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = const Size(440, 1600);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = ProviderContainer();
  addTearDown(container.dispose);
  final ctrl = container.read(appProvider.notifier);
  ctrl.setGlassTier(tier);

  final mainTurn = NormalizedTurn(
    turnId: 'gp-main-$suffix',
    status: 'completed',
    userMessage: const NormalizedUserMessage(
      id: 'gp-msg',
      text: '验证用户气泡、思考展开卡、工具状态徽章与引用提示块的液态玻璃质感。',
    ),
    steps: const [
      ReasoningStep(
        id: 'gp-think',
        text: '思考过程正文：对齐主题语义 token，移除硬编码暗色冷灰底色与 45° 斜向渐变。',
        collapsedPreview: '思考过程正文',
        durationMs: 1200,
      ),
      ToolStep(
        callId: 'gp-ok',
        name: 'edit_file',
        title: 'app/lib/ui/chat/turn_process_widget.dart',
        status: 'ok',
        summary: '+12 -8',
        durationMs: 240,
      ),
      ToolStep(
        callId: 'gp-cancel',
        name: 'bash',
        title: 'flutter test test/turn_process_glass_polish_test.dart',
        status: 'cancelled',
        durationMs: 420,
      ),
      ToolStep(
        callId: 'gp-err',
        name: 'bash',
        title: 'dart analyze --fatal-infos',
        status: 'error',
        summary: 'exit 1',
        durationMs: 880,
      ),
    ],
    assistantText: '> 普通引用块文本内容\n\n'
        '> [!NOTE]\n'
        '> 备注提示块内容\n\n'
        '> [!TIP]\n'
        '> 提示块内容',
  );

  final errTurn = NormalizedTurn(
    turnId: 'gp-err-turn-$suffix',
    status: 'error',
    errorCode: 'ERR_UPSTREAM_502',
    errorMessage: 'Upstream gateway timeout (HTTP 502 Bad Gateway).',
  );

  ctrl.toggleTurnProcessFor(mainTurn.stableKey, currentlyOpen: false);
  if (expandThinking) {
    ctrl.toggleStepExpanded('gp-think');
  }

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        home: GrassBagGlassTierScope(
          tier: tier,
          child: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  TurnView(
                    turn: mainTurn,
                    isLastTurn: false,
                    onOpenTerminal: () {},
                    onOpenHostSettings: () {},
                  ),
                  const SizedBox(height: 10),
                  TurnView(
                    turn: errTurn,
                    isLastTurn: true,
                    onOpenTerminal: () {},
                    onOpenHostSettings: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

bool _hasFresnelRimPainter(Finder root) {
  final customPaints = find.descendant(of: root, matching: find.byType(CustomPaint));
  for (final element in customPaints.evaluate()) {
    final widget = element.widget as CustomPaint;
    if (widget.foregroundPainter is GrassBagFresnelRimPainter) {
      return true;
    }
  }
  return false;
}

void main() {
  test('turn_process_widget eliminates 45° diagonal gradients, hardcoded thinking colors, and cancelled fill1 alpha overwrite', () {
    final src = _readTurnProcessSource();

    // No diagonal LinearGradient (begin: Alignment.topLeft).
    expect(
      src.contains('begin: Alignment.topLeft'),
      isFalse,
      reason: 'turn_process_widget.dart must not contain 45° diagonal LinearGradient fills.',
    );

    // No hardcoded muddy cool-slate colors in expanded thinking card.
    expect(src.contains('0xFF162233'), isFalse);
    expect(src.contains('0xFF0D1521'), isFalse);
    expect(src.contains('0xFFF3F7FC'), isFalse);

    // Cancelled tool card must preserve t.fill1 base alpha instead of overwriting with 0.55/0.65.
    expect(
      src.contains('t.fill1.withValues(alpha: t.isDark ? 0.55 : 0.65)'),
      isFalse,
    );
  });

  for (final brightness in Brightness.values) {
    final mode = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets('liquid tier $mode renders clean Fresnel surfaces, recessed status capsules, and zero rail glow', (tester) async {
      await _pumpShowcase(
        tester,
        brightness: brightness,
        tier: GrassBagGlassTier.liquid,
        suffix: 'liq-$mode',
      );
      expect(tester.takeException(), isNull);

      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

      // 1. User message bubble: vertical micro-gradient, borderless shape, single restrained neutral shadow.
      final userTextFinder = find.text('验证用户气泡、思考展开卡、工具状态徽章与引用提示块的液态玻璃质感。');
      expect(userTextFinder, findsOneWidget);
      final userContainer = tester.widget<Container>(
        find.ancestor(of: userTextFinder, matching: find.byType(Container)).first,
      );
      final userDeco = userContainer.decoration! as ShapeDecoration;
      final userGrad = userDeco.gradient! as LinearGradient;
      expect(userGrad.begin, Alignment.topCenter);
      expect(userGrad.end, Alignment.bottomCenter);
      expect(userDeco.shadows?.length ?? 0, 1);
      final userShape = userDeco.shape as RoundedSuperellipseBorder;
      expect(userShape.side, BorderSide.none);
      expect(find.ancestor(of: userTextFinder, matching: find.byType(CustomPaint)), findsWidgets);

      // 2. Thinking expanded card: vertical micro-gradient + Fresnel rim.
      final thinkCardFinder = find.byKey(const ValueKey('thinking-expanded-card'));
      expect(thinkCardFinder, findsOneWidget);
      final thinkContainer = tester.widget<Container>(
        find.descendant(of: thinkCardFinder, matching: find.byType(Container)).first,
      );
      final thinkDeco = thinkContainer.decoration! as ShapeDecoration;
      final thinkGrad = thinkDeco.gradient! as LinearGradient;
      expect(thinkGrad.begin, Alignment.topCenter);
      expect(thinkGrad.end, Alignment.bottomCenter);
      expect(_hasFresnelRimPainter(thinkCardFinder), isTrue);

      // 3. Tool status badges ('已中断' / '失败') use recessed GrassBagFresnelGlassSurface capsules.
      for (final label in ['已中断', '失败']) {
        final badgeAncestor = find.ancestor(
          of: find.text(label),
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        expect(badgeAncestor, findsOneWidget, reason: '$label badge should use GrassBagFresnelGlassSurface');
        final badge = tester.widget<GrassBagFresnelGlassSurface>(badgeAncestor);
        expect(badge.isPill, isTrue);
        expect(badge.innerWell, isTrue);
      }

      // Cancelled tool card background preserves subtle translucent alpha.
      final cancelText = find.text('flutter test test/turn_process_glass_polish_test.dart');
      expect(cancelText, findsOneWidget);
      final cancelCardContainers = find.ancestor(of: cancelText, matching: find.byType(Container));
      ShapeDecoration? cancelDeco;
      for (final el in cancelCardContainers.evaluate()) {
        final c = el.widget as Container;
        if (c.decoration is ShapeDecoration) {
          final sd = c.decoration! as ShapeDecoration;
          if (sd.shape is RoundedSuperellipseBorder && sd.color != null) {
            cancelDeco = sd;
            break;
          }
        }
      }
      expect(cancelDeco, isNotNull);
      expect(cancelDeco!.color!.a, lessThan(tokens.fill1.a + 0.001));

      // Tool left status rails have zero neon boxShadow.
      for (final id in ['gp-ok', 'gp-cancel', 'gp-err']) {
        final railFinder = find.byKey(ValueKey('tool-rail-$id'));
        expect(railFinder, findsOneWidget);
        final rail = tester.widget<DecoratedBox>(railFinder);
        final railDeco = rail.decoration as BoxDecoration;
        expect(railDeco.boxShadow, isNull, reason: 'tool-rail-$id must have no neon boxShadow');
      }

      // 4. Error card: vertical micro-gradient + borderless shape + Fresnel rim.
      final errBodyFinder = find.byKey(const ValueKey('error-card-primary-body'));
      expect(errBodyFinder, findsOneWidget);
      final errContainer = tester.widget<Container>(
        find.ancestor(of: errBodyFinder, matching: find.byType(Container)).first,
      );
      final errDeco = errContainer.decoration! as ShapeDecoration;
      final errGrad = errDeco.gradient! as LinearGradient;
      expect(errGrad.begin, Alignment.topCenter);
      expect(errGrad.end, Alignment.bottomCenter);
      expect((errDeco.shape as RoundedSuperellipseBorder).side, BorderSide.none);

      // 5. Markdown quote & callouts render cleanly with vertical micro-gradient.
      for (final text in ['普通引用块文本内容', '备注提示块内容', '提示块内容']) {
        final qFinder = find.text(text);
        expect(qFinder, findsOneWidget);
        final qDecorated = tester.widget<DecoratedBox>(
          find.ancestor(of: qFinder, matching: find.byType(DecoratedBox)).first,
        );
        final qDeco = qDecorated.decoration as BoxDecoration;
        final qGrad = qDeco.gradient! as LinearGradient;
        expect(qGrad.begin, Alignment.topCenter);
        expect(qGrad.end, Alignment.bottomCenter);
      }
    });

    testWidgets('solid fallback tier $mode preserves opaque colors, hairlines, and zero shadows', (tester) async {
      await _pumpShowcase(
        tester,
        brightness: brightness,
        tier: GrassBagGlassTier.solid,
        suffix: 'solid-$mode',
      );
      expect(tester.takeException(), isNull);

      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

      // User message bubble solid fallback.
      final userTextFinder = find.text('验证用户气泡、思考展开卡、工具状态徽章与引用提示块的液态玻璃质感。');
      final userContainer = tester.widget<Container>(
        find.ancestor(of: userTextFinder, matching: find.byType(Container)).first,
      );
      final userDeco = userContainer.decoration! as ShapeDecoration;
      expect(userDeco.gradient, isNull);
      expect(userDeco.color, tokens.userBubble);
      expect(userDeco.shadows, isEmpty);

      // Thinking expanded card solid fallback.
      final thinkCardFinder = find.byKey(const ValueKey('thinking-expanded-card'));
      final thinkContainer = tester.widget<Container>(
        find.descendant(of: thinkCardFinder, matching: find.byType(Container)).first,
      );
      final thinkDeco = thinkContainer.decoration! as ShapeDecoration;
      expect(thinkDeco.gradient, isNull);
      expect(thinkDeco.color, tokens.cardSolid);
      expect(_hasFresnelRimPainter(thinkCardFinder), isFalse);

      // Error card solid fallback.
      final errBodyFinder = find.byKey(const ValueKey('error-card-primary-body'));
      final errContainer = tester.widget<Container>(
        find.ancestor(of: errBodyFinder, matching: find.byType(Container)).first,
      );
      final errDeco = errContainer.decoration! as ShapeDecoration;
      expect(errDeco.gradient, isNull);
      expect(errDeco.color, isNotNull);

      // Markdown quote solid fallback.
      final qDecorated = tester.widget<DecoratedBox>(
        find.ancestor(of: find.text('普通引用块文本内容'), matching: find.byType(DecoratedBox)).first,
      );
      final qDeco = qDecorated.decoration as BoxDecoration;
      expect(qDeco.gradient, isNull);
      expect(qDeco.color, isNotNull);
    });
  }
}
