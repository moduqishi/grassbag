import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show Capabilities, NormalizedTurn, NormalizedUserMessage;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ContextButtonTestController extends GrassBagController {
  _ContextButtonTestController({
    required int pct,
    bool isCompacting = false,
    bool hasTurn = true,
    bool hasTelemetry = true,
    GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  }) {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      onboardingCompleted: true,
      activeSessionId: 'sess-ctx-test',
      activeWorkspace: '/workspace/grassbag',
      connectionPhase: ConnectionPhase.connected,
      glassTier: tier,
      isStreaming: false,
      isCompactingContext: isCompacting,
      hosts: [host],
      activeModelId: 'aurora-pro',
      modelShort: 'Aurora Pro',
      modelEffort: '高',
      modelEffortId: 'high',
      contextPct: pct,
      contextMaxK: 128,
      contextUsedK: (128 * pct) / 100.0,
      turns: hasTurn
          ? const [
              NormalizedTurn(
                turnId: 'turn-1',
                status: 'completed',
                userMessage: NormalizedUserMessage(id: 'u-1', text: '帮我检查上下文占用按钮'),
                assistantText: '好的，我来排查。',
              ),
            ]
          : const [],
      sessionTelemetry: hasTelemetry
          ? SessionTelemetry(
              contextWindow: 128000,
              pressureTokens: 1280 * pct,
              messageTokens: 1280 * pct,
              outputTokens: pct == 0 ? 120 : 0,
            )
          : const SessionTelemetry(),
      liveCapabilities: Capabilities.fromJson({
        'v': 1,
        'bootId': 'boot-ctx-test',
        'domains': {
          'chat': {
            'ok': true,
            'features': ['queue', 'steer'],
          },
        },
      }),
    );
  }
}

Widget _wrapComposer({
  required ProviderContainer container,
  required TextEditingController controller,
  required FocusNode focusNode,
  required Brightness brightness,
  double width = 402,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        builder: (_, child) => GlassAccessibilityScope(
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          backgroundColor: tokens.bgSolid,
          body: Align(
            alignment: Alignment.bottomCenter,
            child: SizedBox(
              width: width,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                child: ChatComposerDock(
                  controller: controller,
                  focusNode: focusNode,
                  immersiveBackdrop: true,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final modeName = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets(
      '[$modeName] renders pure 36x36 circular orb with zero digits and no chart_pie across 0/18/56/78/94/100%',
      (tester) async {
        final prev = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          Size? plusVisualSize;

          for (final pct in [0, 18, 56, 78, 94, 100]) {
            final container = ProviderContainer(
              overrides: [
                appProvider.overrideWith(
                  (_) => _ContextButtonTestController(pct: pct),
                ),
              ],
            );
            final textCtrl = TextEditingController();
            final focusNode = FocusNode();

            await tester.pumpWidget(
              _wrapComposer(
                container: container,
                controller: textCtrl,
                focusNode: focusNode,
                brightness: brightness,
              ),
            );
            await tester.pumpAndSettle();

            final btn = find.byKey(const ValueKey('composer-context-ring-btn'));
            final plusBtn = find.byKey(const ValueKey('composer-plus-btn'));
            expect(btn, findsOneWidget, reason: 'pct=$pct% should render');

            // Never render any numeric text or chart_pie icon on the orb.
            expect(
              find.descendant(of: btn, matching: find.byType(Text)),
              findsNothing,
              reason: 'pct=$pct% must not render percentage text',
            );
            expect(
              find.descendant(of: btn, matching: find.byIcon(CupertinoIcons.chart_pie)),
              findsNothing,
              reason: 'pct=$pct% must never render chart_pie',
            );

            // Pure 36x36 circle matching the adjacent '+' orb identically.
            final ctxSurfaceFinder = find.descendant(
              of: btn,
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            final plusSurfaceFinder = find.descendant(
              of: plusBtn,
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            final surface = tester.widget<GrassBagFresnelGlassSurface>(ctxSurfaceFinder);
            final ctxSize = tester.getSize(ctxSurfaceFinder);
            final plusSize = tester.getSize(plusSurfaceFinder);
            plusVisualSize ??= plusSize;

            expect(surface.isCircle, isTrue, reason: 'pct=$pct% should be pure circle');
            expect(surface.innerWell, isTrue);
            expect(surface.height, 36.0);
            expect(ctxSize, const Size(36, 36), reason: 'pct=$pct% fixed 36x36 geometry');
            expect(ctxSize, plusVisualSize, reason: 'pct=$pct% matches + orb size');

            // Clean neutral glass below 70%, calibrated semantic wash at >=70% and >=90%.
            if (pct < 70) {
              expect(surface.tintColor, isNull, reason: 'pct=$pct% neutral glass well');
            } else if (pct < 90) {
              expect(
                surface.tintColor?.toARGB32(),
                tokens.warn.withValues(alpha: tokens.isDark ? 0.18 : 0.11).toARGB32(),
              );
            } else {
              expect(
                surface.tintColor?.toARGB32(),
                tokens.err.withValues(alpha: tokens.isDark ? 0.18 : 0.11).toARGB32(),
              );
            }

            // Semantics retains exact numeric detail for assistive tech.
            final usedK = ((128 * pct) / 100.0).round();
            expect(
              find.bySemanticsLabel('上下文占用 $pct%（${usedK}K / 128K）'),
              findsOneWidget,
            );
            expect(tester.takeException(), isNull);

            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            textCtrl.dispose();
            focusNode.dispose();
            container.dispose();
          }
        } finally {
          debugDefaultTargetPlatformOverride = prev;
        }
      },
    );
  }

  testWidgets('compacting state renders pure 36x36 orb with centered activity indicator and no text', (tester) async {
    final container = ProviderContainer(
      overrides: [
        appProvider.overrideWith(
          (_) => _ContextButtonTestController(pct: 82, isCompacting: true),
        ),
      ],
    );
    final textCtrl = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(() {
      textCtrl.dispose();
      focusNode.dispose();
      container.dispose();
    });

    await tester.pumpWidget(
      _wrapComposer(
        container: container,
        controller: textCtrl,
        focusNode: focusNode,
        brightness: Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    final btn = find.byKey(const ValueKey('composer-context-ring-btn'));
    expect(
      find.descendant(of: btn, matching: find.byType(GrassBagActivityIndicator)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: btn, matching: find.byType(Text)),
      findsNothing,
    );
    expect(
      tester.getSize(
        find.descendant(of: btn, matching: find.byType(GrassBagFresnelGlassSurface)),
      ),
      const Size(36, 36),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders cleanly across liquid/frosted/solid tiers and narrow widths with consistent spacing', (tester) async {
    final prev = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      for (final tier in GrassBagGlassTier.values) {
        for (final width in [320.0, 360.0, 402.0]) {
          final container = ProviderContainer(
            overrides: [
              appProvider.overrideWith(
                (_) => _ContextButtonTestController(pct: 0, tier: tier),
              ),
            ],
          );
          final textCtrl = TextEditingController();
          final focusNode = FocusNode();

          await tester.binding.setSurfaceSize(Size(width, 260));
          await tester.pumpWidget(
            _wrapComposer(
              container: container,
              controller: textCtrl,
              focusNode: focusNode,
              brightness: Brightness.light,
              width: width,
            ),
          );
          await tester.pumpAndSettle();

          final ctxOrb = find.descendant(
            of: find.byKey(const ValueKey('composer-context-ring-btn')),
            matching: find.byType(GrassBagFresnelGlassSurface),
          );
          final actionOrb = find.descendant(
            of: find.byKey(const ValueKey('composer-action-btn')),
            matching: find.byType(GrassBagFresnelGlassSurface),
          );
          final ctxRect = tester.getRect(ctxOrb);
          final actionRect = tester.getRect(actionOrb);
          expect(ctxRect.size, const Size(36, 36));
          expect(actionRect.left - ctxRect.right, closeTo(8.0, 0.5));
          expect(
            tester.takeException(),
            isNull,
            reason: 'No overflow or error at tier=$tier width=$width',
          );

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          textCtrl.dispose();
          focusNode.dispose();
          container.dispose();
        }
      }
      await tester.binding.setSurfaceSize(null);
    } finally {
      debugDefaultTargetPlatformOverride = prev;
    }
  });

  testWidgets('tap opens context sheet and long-press opens quick menu', (tester) async {
    await tester.binding.setSurfaceSize(const Size(412, 820));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final container = ProviderContainer(
      overrides: [
        appProvider.overrideWith(
          (_) => _ContextButtonTestController(pct: 78),
        ),
      ],
    );
    final textCtrl = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(() {
      textCtrl.dispose();
      focusNode.dispose();
      container.dispose();
    });

    await tester.pumpWidget(
      _wrapComposer(
        container: container,
        controller: textCtrl,
        focusNode: focusNode,
        brightness: Brightness.light,
        width: 412,
      ),
    );
    await tester.pumpAndSettle();

    final btn = find.byKey(const ValueKey('composer-context-ring-btn'));
    expect(
      find.bySemanticsLabel('上下文占用 78%（100K / 128K）'),
      findsOneWidget,
    );

    // Tap -> opens context detail sheet
    await tester.tap(btn);
    await tester.pumpAndSettle();
    expect(find.text('上下文与用量'), findsOneWidget);

    // Dismiss sheet
    await tester.tapAt(const Offset(20, 40));
    await tester.pumpAndSettle();

    // Long-press -> opens iOS quick menu
    await tester.longPress(btn);
    await tester.pumpAndSettle();
    expect(find.text('上下文占用 78%'), findsOneWidget);
    expect(find.text('立即精简上下文'), findsOneWidget);
    expect(find.text('创建分支对话 (Fork)'), findsOneWidget);
    expect(find.text('查看 Token 明细'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
