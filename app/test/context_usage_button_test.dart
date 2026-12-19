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

Text _findContextPctText(WidgetTester tester, String label) {
  final btn = find.byKey(const ValueKey('composer-context-ring-btn'));
  final match = find.descendant(of: btn, matching: find.text(label));
  expect(match, findsOneWidget);
  return tester.widget<Text>(match);
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final modeName = brightness == Brightness.dark ? 'dark' : 'light';

    testWidgets(
      '[$modeName] always displays crisp percentage without chart_pie across 0/18/56/78/94%',
      (tester) async {
        final prev = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final cases = <(int pct, Color expectedText, FontWeight expectedWeight)>[
          (0, tokens.text3, FontWeight.w600),
          (18, tokens.text2, FontWeight.w600),
          (56, tokens.text2, FontWeight.w600),
          (78, tokens.warn, FontWeight.w700),
          (94, tokens.err, FontWeight.w700),
        ];

        for (final entry in cases) {
          final container = ProviderContainer(
            overrides: [
              appProvider.overrideWith(
                (_) => _ContextButtonTestController(pct: entry.$1),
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
          expect(btn, findsOneWidget, reason: 'pct=${entry.$1}% should render');

          // Never regress back to the mysterious chart_pie icon.
          expect(
            find.descendant(of: btn, matching: find.byIcon(CupertinoIcons.chart_pie)),
            findsNothing,
          );

          final pctText = _findContextPctText(tester, '${entry.$1}%');
          expect(pctText.style?.color, entry.$2, reason: 'pct=${entry.$1}% color');
          expect(
            pctText.style?.fontWeight,
            entry.$3,
            reason: 'pct=${entry.$1}% fontWeight',
          );
          expect(
            pctText.style?.fontFeatures,
            contains(const FontFeature.tabularFigures()),
          );

          // Consistent capsule height aligned with sibling composer controls.
          final surface = tester.widget<GrassBagFresnelGlassSurface>(
            find.descendant(
              of: btn,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ),
          );
          expect(surface.height, 36.0);
          expect(surface.isPill, isTrue);
          expect(surface.innerWell, isTrue);

          // Neutral well below 70%, soft semantic tint at >=70% and >=90%.
          if (entry.$1 < 70) {
            expect(surface.tintColor, isNull);
          } else if (entry.$1 < 90) {
            expect(surface.tintColor, isNotNull);
            expect(
              surface.tintColor!.toARGB32(),
              tokens.warn.withValues(alpha: tokens.isDark ? 0.18 : 0.11).toARGB32(),
            );
          } else {
            expect(surface.tintColor, isNotNull);
            expect(
              surface.tintColor!.toARGB32(),
              tokens.err.withValues(alpha: tokens.isDark ? 0.18 : 0.11).toARGB32(),
            );
          }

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

  testWidgets('compacting state shows activity indicator and status label', (tester) async {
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
      find.descendant(of: btn, matching: find.text('精简中')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders cleanly across liquid/frosted/solid tiers and narrow widths without overflow', (tester) async {
    for (final tier in GrassBagGlassTier.values) {
      for (final width in [320.0, 360.0, 402.0]) {
        final container = ProviderContainer(
          overrides: [
            appProvider.overrideWith(
              (_) => _ContextButtonTestController(pct: 78, tier: tier),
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

        final btn = find.byKey(const ValueKey('composer-context-ring-btn'));
        expect(btn, findsOneWidget, reason: 'tier=$tier width=$width');
        _findContextPctText(tester, '78%');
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
