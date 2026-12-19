import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/command/command_palette_registry.dart';
import 'package:grassbag/ui/command/command_palette_sheet.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

CommandPaletteRegistry _sampleRegistry() {
  const caps = CommandPaletteCapabilities();
  return CommandPaletteRegistry(
    items: CommandPaletteRegistry.buildDefaultItems(
      capabilities: caps,
      callbacks: const CommandPaletteCallbacks(),
      sessions: const [
        CommandPaletteSessionEntry(
          id: 'sess-1',
          title: '液态玻璃模糊边缘裁剪与降级适配',
          workspaceName: 'grassbag / main',
          updatedAtMs: 1766060400000,
          isActive: true,
        ),
      ],
      files: const [
        CommandPaletteFileEntry(
          path: 'app/lib/ui/command/command_palette_sheet.dart',
          name: 'command_palette_sheet.dart',
        ),
      ],
      isApplePlatform: true,
    ),
  );
}

Widget _wrapGlassHarness({
  required Widget home,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool reduceTransparency = false,
  bool highContrast = false,
  ProviderContainer? container,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(highContrast: highContrast),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: home,
    ),
  );
  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  }
  return app;
}

class _InboxSheetLauncher extends ConsumerStatefulWidget {
  const _InboxSheetLauncher();

  @override
  ConsumerState<_InboxSheetLauncher> createState() =>
      _InboxSheetLauncherState();
}

class _InboxSheetLauncherState extends ConsumerState<_InboxSheetLauncher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(showPendingInboxSheet(context, ref));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(body: SizedBox.expand());
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('CommandPalettePanel Liquid Glass & Degradation', () {
    for (final brightness in Brightness.values) {
      testWidgets(
        'uses TileMode.clamp blur and Fresnel glass surface in liquid tier ($brightness)',
        (tester) async {
          final registry = _sampleRegistry();
          await tester.pumpWidget(
            _wrapGlassHarness(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              home: Scaffold(
                body: Center(
                  child: CommandPalettePanel(
                    registry: registry,
                    capabilities: const CommandPaletteCapabilities(),
                    autofocus: false,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final backdropFinder = find.byKey(
            const ValueKey('command-palette-live-backdrop-filter'),
          );
          expect(backdropFinder, findsOneWidget);
          final backdrop = tester.widget<BackdropFilter>(backdropFinder);
          expect(
            backdrop.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 26,
                sigmaY: 26,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );
          expect(
            backdrop.filter,
            isNot(
              equals(
                ui.ImageFilter.blur(
                  sigmaX: 26,
                  sigmaY: 26,
                  tileMode: ui.TileMode.decal,
                ),
              ),
            ),
          );

          final glassSurfaceFinder = find.byKey(
            const ValueKey('command-palette-glass-surface'),
          );
          expect(glassSurfaceFinder, findsOneWidget);
          final glassSurface =
              tester.widget<GrassBagFresnelGlassSurface>(glassSurfaceFinder);
          expect(glassSurface.elevated, isFalse);
          expect(glassSurface.innerWell, isFalse);
          expect(glassSurface.paintTopSheen, isFalse);

          expect(
            find.byKey(const ValueKey('command-palette-solid-surface')),
            findsNothing,
          );
        },
      );
    }

    testWidgets(
      'degrades cleanly to solid superellipse card with 0.5px border in solid tier',
      (tester) async {
        final registry = _sampleRegistry();
        final tokens =
            GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

        await tester.pumpWidget(
          _wrapGlassHarness(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.solid,
            home: Scaffold(
              body: Center(
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  autofocus: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.byKey(const ValueKey('command-palette-glass-surface')),
          findsNothing,
        );

        final solidFinder = find.byKey(
          const ValueKey('command-palette-solid-surface'),
        );
        expect(solidFinder, findsOneWidget);
        final solidBox = tester.widget<DecoratedBox>(solidFinder);
        final decoration = solidBox.decoration as ShapeDecoration;
        expect(decoration.color, equals(tokens.cardSolid));
        expect(decoration.shadows, isNotNull);
        expect(decoration.shadows!.length, equals(1));
        expect(decoration.shadows!.first.blurRadius, inInclusiveRange(16.0, 18.0));
        expect(decoration.shadows!.first.blurRadius, lessThan(24.0));
        expect(decoration.shadows!.first.spreadRadius, equals(0.0));
        final border = decoration.shape as RoundedSuperellipseBorder;
        expect(border.side.width, equals(0.5));
        expect(border.side.color, equals(tokens.sep));
      },
    );

    testWidgets(
      'respects explicit glassTier: solid, thermal relief level 3, and reduceTransparency',
      (tester) async {
        final registry = _sampleRegistry();

        // 1. Explicit glassTier: GrassBagGlassTier.solid overrides ambient liquid scope.
        await tester.pumpWidget(
          _wrapGlassHarness(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            home: Scaffold(
              body: Center(
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  glassTier: GrassBagGlassTier.solid,
                  autofocus: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.byKey(const ValueKey('command-palette-solid-surface')),
          findsOneWidget,
        );

        // 2. GlassAccessibilityScope reduceTransparency: true skips BackdropFilter.
        await tester.pumpWidget(
          _wrapGlassHarness(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            reduceTransparency: true,
            home: Scaffold(
              body: Center(
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  autofocus: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.byKey(const ValueKey('command-palette-solid-surface')),
          findsOneWidget,
        );

        // 3. Critical thermal relief (level 3) forces solid degradation.
        GrassBagGlassConfig.thermalReliefLevel = 3;
        await tester.pumpWidget(
          _wrapGlassHarness(
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            home: Scaffold(
              body: Center(
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  autofocus: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(BackdropFilter), findsNothing);
        expect(
          find.byKey(const ValueKey('command-palette-solid-surface')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'uses 1.0px sepStrong border in highContrast accessibility mode',
      (tester) async {
        final registry = _sampleRegistry();
        final tokens =
            GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        await tester.pumpWidget(
          _wrapGlassHarness(
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            home: Scaffold(
              body: Center(
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  autofocus: false,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(BackdropFilter), findsNothing);
        final solidBox = tester.widget<DecoratedBox>(
          find.byKey(const ValueKey('command-palette-solid-surface')),
        );
        final decoration = solidBox.decoration as ShapeDecoration;
        final border = decoration.shape as RoundedSuperellipseBorder;
        expect(border.side.width, equals(1.0));
        expect(border.side.color, equals(tokens.sepStrong));
      },
    );
  });

  group('PendingInboxSheet Liquid Glass & Degradation', () {
    for (final brightness in Brightness.values) {
      testWidgets(
        'uses TileMode.clamp blur and Fresnel glass surface in liquid tier ($brightness)',
        (tester) async {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.liquid,
            connectionPhase: ConnectionPhase.connected,
          );

          await tester.pumpWidget(
            _wrapGlassHarness(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              container: container,
              home: const _InboxSheetLauncher(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          final backdropFinder = find.byKey(
            const ValueKey('inbox-live-backdrop-filter'),
          );
          expect(backdropFinder, findsOneWidget);
          final backdrop = tester.widget<BackdropFilter>(backdropFinder);
          expect(
            backdrop.filter,
            equals(
              ui.ImageFilter.blur(
                sigmaX: 24,
                sigmaY: 24,
                tileMode: ui.TileMode.clamp,
              ),
            ),
          );
          expect(
            backdrop.filter,
            isNot(
              equals(
                ui.ImageFilter.blur(
                  sigmaX: 24,
                  sigmaY: 24,
                  tileMode: ui.TileMode.decal,
                ),
              ),
            ),
          );
          expect(
            find.byKey(const ValueKey('inbox-sheet-glass-surface')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('inbox-sheet-solid-surface')),
            findsNothing,
          );
        },
      );
    }

    testWidgets(
      'degrades cleanly to solid superellipse card in solid tier and reduceTransparency',
      (tester) async {
        final tokens =
            GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        // 1. Solid glassTier from appProvider.
        {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.solid,
            connectionPhase: ConnectionPhase.connected,
          );

          await tester.pumpWidget(
            _wrapGlassHarness(
              brightness: Brightness.light,
              tier: GrassBagGlassTier.solid,
              container: container,
              home: const _InboxSheetLauncher(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.byType(BackdropFilter), findsNothing);
          final solidFinder = find.byKey(
            const ValueKey('inbox-sheet-solid-surface'),
          );
          expect(solidFinder, findsOneWidget);
          final solidBox = tester.widget<DecoratedBox>(solidFinder);
          final decoration = solidBox.decoration as ShapeDecoration;
          expect(decoration.color, equals(tokens.cardSolid));
          final border = decoration.shape as RoundedSuperellipseBorder;
          expect(border.side.width, equals(0.5));
          expect(border.side.color, equals(tokens.sep));
        }

        // 2. reduceTransparency: true even when appProvider requests liquid tier.
        {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = ctrl.state.copyWith(
            glassTier: GrassBagGlassTier.liquid,
            connectionPhase: ConnectionPhase.connected,
          );

          await tester.pumpWidget(
            _wrapGlassHarness(
              brightness: Brightness.light,
              tier: GrassBagGlassTier.liquid,
              reduceTransparency: true,
              container: container,
              home: const _InboxSheetLauncher(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          expect(find.byType(BackdropFilter), findsNothing);
          expect(
            find.byKey(const ValueKey('inbox-sheet-solid-surface')),
            findsOneWidget,
          );
        }
      },
    );
  });
}
