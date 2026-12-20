import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_queue.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _R39QueueTestController extends GrassBagController {
  _R39QueueTestController({
    required List<QueuedMessageItem> queued,
    required GrassBagGlassTier tier,
  }) {
    state = state.copyWith(
      onboardingCompleted: true,
      activeSessionId: 'sess-r39-b1-test',
      connectionPhase: ConnectionPhase.connected,
      glassTier: tier,
      isStreaming: true,
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      liveCapabilities: Capabilities.fromJson({
        'v': 1,
        'bootId': 'boot-r39-b1',
        'domains': {
          'chat': {
            'ok': true,
            'features': ['queue', 'steer', 'queue-next-v1'],
          },
        },
      }),
      queuedMessages: queued,
    );
  }
}

List<QueuedMessageItem> _sampleQueue() => const [
      QueuedMessageItem(
        id: 'steer-1',
        text: '先执行静态检查确认无警告',
        mode: 'steer',
      ),
      QueuedMessageItem(
        id: 'next-2',
        text: '验证浅色和深色高对比度轮廓',
        mode: 'queue',
      ),
      QueuedMessageItem(
        id: 'plain-3',
        text: '确认队列序号徽章无冷蓝灰硬编码',
        mode: 'queue',
      ),
    ];

Future<GrassBagTokens> _pumpQueueDeck(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool reduceTransparency = false,
  bool highContrast = false,
  bool initialExpanded = true,
  List<QueuedMessageItem>? items,
  GrassBagGlassTier? ambientScopeTier,
}) async {
  SharedPreferences.setMockInitialValues({});
  final queue = items ?? _sampleQueue();
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final ctrl = _R39QueueTestController(queued: queue, tier: tier);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [appProvider.overrideWith((_) => ctrl)],
      child: GrassBagGlassTierScope(
        tier: ambientScopeTier ?? tier,
        child: MaterialApp(
          theme: tokens.toMaterialTheme(),
          darkTheme: tokens.toMaterialTheme(),
          themeMode:
              brightness == Brightness.dark ? ThemeMode.dark : ThemeMode.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              highContrast: highContrast,
              disableAnimations: true,
            ),
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              reduceMotion: true,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 420,
                child: ComposerQueueDeck(
                  queuedMessages: queue,
                  lastRemovedItem: null,
                  isStreaming: true,
                  tier: tier,
                  initialExpanded: initialExpanded,
                  onBeforeRecall: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return tokens;
}

ShapeDecoration _readFrameDecoration(WidgetTester tester) {
  final box = tester.widget<DecoratedBox>(
    find.byKey(const ValueKey('composer-queue-glass-frame')),
  );
  return box.decoration as ShapeDecoration;
}

void main() {
  test('composer_queue.dart removes hardcoded cold blue-gray colors', () {
    final source = File('lib/ui/chat/composer_queue.dart').readAsStringSync();
    expect(source, isNot(contains('0x0D162E42')));
    expect(source, isNot(contains('0x070E2238')));
    expect(source, isNot(contains('0x070E1E32')));
    expect(
      source,
      contains('GlassAccessibilityData.of(context).reduceTransparency'),
    );
  });

  for (final brightness in Brightness.values) {
    final modeLabel = brightness == Brightness.dark ? 'dark' : 'light';

    group('ComposerQueueDeck glass matrix ($modeLabel)', () {
      testWidgets('liquid vs frosted tiers have distinct blur and tint levels',
          (tester) async {
        await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        );

        final liquidDec = _readFrameDecoration(tester);
        final liquidFilters = find.byType(BackdropFilter);
        expect(liquidFilters, findsOneWidget);
        final liquidFresnel = tester.widget<GrassBagFresnelGlassSurface>(
          find.byType(GrassBagFresnelGlassSurface),
        );
        final liquidBackdrop = tester.widget<BackdropFilter>(liquidFilters);
        expect(liquidBackdrop.filter.toString(), contains('14.0'));
        expect(liquidFresnel.paintTopSheen, isFalse);

        final liquidShadows = liquidDec.shadows ?? const <BoxShadow>[];
        if (brightness == Brightness.dark) {
          expect(liquidShadows, isEmpty);
        } else {
          expect(liquidShadows, hasLength(1));
          final c = liquidShadows.single.color;
          expect(c.r, closeTo(0.0, 0.001));
          expect(c.g, closeTo(0.0, 0.001));
          expect(c.b, closeTo(0.0, 0.001));
          expect(c.a, lessThanOrEqualTo(0.06));
        }

        final liquidAlpha = liquidFresnel.tintColor!.a;
        if (brightness == Brightness.dark) {
          expect(liquidAlpha, closeTo(0.54, 0.01));
        } else {
          expect(liquidAlpha, closeTo(0.68, 0.01));
        }

        await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.frosted,
        );

        final frostedDec = _readFrameDecoration(tester);
        final frostedFilters = find.byType(BackdropFilter);
        expect(frostedFilters, findsOneWidget);
        final frostedBackdrop = tester.widget<BackdropFilter>(frostedFilters);
        expect(frostedBackdrop.filter.toString(), contains('22.0'));

        final frostedFresnel = tester.widget<GrassBagFresnelGlassSurface>(
          find.byType(GrassBagFresnelGlassSurface),
        );
        expect(frostedFresnel.tintColor!.a, greaterThan(liquidAlpha));
        if (brightness == Brightness.dark) {
          expect(frostedFresnel.tintColor!.a, closeTo(0.72, 0.01));
          expect(frostedDec.shadows ?? const <BoxShadow>[], isEmpty);
        } else {
          expect(frostedFresnel.tintColor!.a, closeTo(0.84, 0.01));
          final s = frostedDec.shadows!;
          expect(s, hasLength(1));
          expect(s.single.color.r, closeTo(0.0, 0.001));
          expect(s.single.color.g, closeTo(0.0, 0.001));
          expect(s.single.color.b, closeTo(0.0, 0.001));
        }
      });

      testWidgets('solid tier disables BackdropFilter and shadows',
          (tester) async {
        final tokens = await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.solid,
          ambientScopeTier: GrassBagGlassTier.liquid,
        );

        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.byType(GrassBagFresnelGlassSurface), findsNothing);

        final dec = _readFrameDecoration(tester);
        expect(dec.color, tokens.cardSolid);
        expect(dec.shadows, isEmpty);
        final shape = dec.shape as RoundedSuperellipseBorder;
        expect(shape.side.color, tokens.sep);
        expect(shape.side.width, closeTo(0.65, 0.01));
      });

      testWidgets('reduceTransparency overrides liquid tier to solid flat card',
          (tester) async {
        final tokens = await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          reduceTransparency: true,
        );

        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.byType(GrassBagFresnelGlassSurface), findsNothing);

        final dec = _readFrameDecoration(tester);
        expect(dec.color, tokens.cardSolid);
        expect(dec.shadows, isEmpty);
        final shape = dec.shape as RoundedSuperellipseBorder;
        expect(shape.side.color, tokens.sep);
        expect(shape.side.width, closeTo(0.65, 0.01));
      });

      testWidgets('highContrast enforces sepStrong 1.0px border and zero blur/shadow',
          (tester) async {
        final tokens = await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        );

        expect(find.byType(BackdropFilter), findsNothing);
        expect(find.byType(GrassBagFresnelGlassSurface), findsNothing);

        final dec = _readFrameDecoration(tester);
        expect(dec.color, tokens.cardSolid);
        expect(dec.shadows, isEmpty);
        final shape = dec.shape as RoundedSuperellipseBorder;
        expect(shape.side.color, tokens.sepStrong);
        expect(shape.side.width, closeTo(1.0, 0.01));

        final plainBadge = tester.widget<Container>(
          find.byKey(const ValueKey('queue-inline-index-plain-3')),
        );
        final badgeDec = plainBadge.decoration as BoxDecoration;
        final badgeBorder = badgeDec.border as Border;
        expect(badgeBorder.top.color, tokens.sepStrong);
        expect(badgeBorder.top.width, closeTo(0.85, 0.01));

        final plainText = tester.widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('queue-inline-index-plain-3')),
            matching: find.byType(Text),
          ),
        );
        expect(plainText.style?.color, tokens.text);
      });

      testWidgets('plain queue index badge uses neutral fill in standard mode',
          (tester) async {
        await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        );

        final plainBadge = tester.widget<Container>(
          find.byKey(const ValueKey('queue-inline-index-plain-3')),
        );
        final badgeDec = plainBadge.decoration as BoxDecoration;
        final color = badgeDec.color!;
        expect(badgeDec.border, isNull);
        if (brightness == Brightness.dark) {
          expect(color.r, closeTo(1.0, 0.001));
          expect(color.g, closeTo(1.0, 0.001));
          expect(color.b, closeTo(1.0, 0.001));
          expect(color.a, closeTo(0.07, 0.005));
        } else {
          expect(color.r, closeTo(0.0, 0.001));
          expect(color.g, closeTo(0.0, 0.001));
          expect(color.b, closeTo(0.0, 0.001));
          expect(color.a, closeTo(0.055, 0.005));
        }
      });

      testWidgets('collapsed pill mode respects accessibility solid & highContrast (iOS)',
          variant: TargetPlatformVariant.only(TargetPlatform.iOS),
          (tester) async {
        final tokens = await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          initialExpanded: false,
          items: const [
            QueuedMessageItem(
              id: 'single-1',
              text: '单条排队消息测试',
              mode: 'queue',
            ),
          ],
          highContrast: true,
        );

        expect(find.byType(BackdropFilter), findsNothing);
        final dec = _readFrameDecoration(tester);
        expect(dec.color, tokens.cardSolid);
        expect(dec.shadows, isEmpty);
        final shape = dec.shape as StadiumBorder;
        expect(shape.side.color, tokens.sepStrong);
        expect(shape.side.width, closeTo(1.0, 0.01));
      });

      testWidgets('collapsed pinned deck respects accessibility solid & highContrast (Android)',
          variant: TargetPlatformVariant.only(TargetPlatform.android),
          (tester) async {
        final tokens = await _pumpQueueDeck(
          tester,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          initialExpanded: false,
          items: const [
            QueuedMessageItem(
              id: 'single-1',
              text: '单条排队消息测试',
              mode: 'queue',
            ),
          ],
          highContrast: true,
        );

        expect(find.byType(BackdropFilter), findsNothing);
        final dec = _readFrameDecoration(tester);
        expect(dec.color, tokens.cardSolid);
        expect(dec.shadows, isEmpty);
        final shape = dec.shape as RoundedSuperellipseBorder;
        expect(shape.side.color, tokens.sepStrong);
        expect(shape.side.width, closeTo(1.0, 0.01));
      });
    });
  }
}
