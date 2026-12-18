import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/feature_state_widgets.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/jobs_page.dart';
import 'package:grassbag/ui/features/plugins_center_page.dart';
import 'package:grassbag/ui/features/schedules_page.dart';
import 'package:grassbag/ui/features/subagents_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct = '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) return direct;
  final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCacheDir.existsSync()) {
    for (final entry in pubCacheDir.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(candidate).existsSync()) return candidate;
      }
    }
  }
  return null;
}

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await tryLoad('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await tryLoad('FlutterTest', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await tryLoad('SFMono', ['/System/Library/Fonts/SFNSMono.ttf']);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf']);
  await tryLoad('Roboto', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

class _DeferredRefreshController extends GrassBagController {
  _DeferredRefreshController();

  Completer<void>? jobsGate;
  Completer<void>? schedulesGate;
  Completer<void>? subagentsGate;
  Completer<void>? pluginsGate;

  @override
  Future<void> refreshJobs({bool silent = false}) async {
    final gate = jobsGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<void> refreshSchedules({bool silent = false}) async {
    final gate = schedulesGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<void> refreshSubagentsOnly({bool silent = false}) async {
    final gate = subagentsGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<void> refreshPluginsAndCordis({bool silent = false}) async {
    final gate = pluginsGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  void releaseAllGates() {
    for (final g in [jobsGate, schedulesGate, subagentsGate, pluginsGate]) {
      if (g != null && !g.isCompleted) g.complete();
    }
  }
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

Widget _wrapFeatureApp(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  Brightness brightness = Brightness.light,
  bool disableAnimations = false,
}) {
  final captureRealFonts = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB', 'ArialUnicode'],
          ),
        )
      : baseTheme;
  return UncontrolledProviderScope(
    container: container,
    child: RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (context, child) {
          Widget body = GlassAccessibilityScope(
            child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
          );
          if (captureRealFonts) {
            body = DefaultTextStyle.merge(
              style: const TextStyle(
                fontFamily: 'SFPro',
                fontFamilyFallback: ['HiraginoSansGB', 'ArialUnicode'],
              ),
              child: body,
            );
          }
          if (disableAnimations) {
            body = MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: body,
            );
          }
          return body;
        },
        home: home,
      ),
    ),
  );
}

Future<void> _drainAndDispose(
  WidgetTester tester,
  ProviderContainer container,
  _DeferredRefreshController ctrl,
) async {
  ctrl.releaseAllGates();
  await tester.pumpWidget(const SizedBox.shrink());
  container.dispose();
  await tester.pump(const Duration(seconds: 4));
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('UI Polish U4 Feature Centers Visual & Behavior Suite', () {
    testWidgets('JobsPage renders staggered job skeleton while loading then upgraded empty card', (
      tester,
    ) async {
      _configurePhoneViewport(tester);

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final tag = brightness == Brightness.light ? 'light' : 'dark';
        final gate = Completer<void>();
        final ctrl = _DeferredRefreshController()..jobsGate = gate;
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        container.read(appProvider);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          jobs: const [],
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapFeatureApp(
            const JobsPage(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: brightness,
          ),
        );
        await tester.pump(const Duration(milliseconds: 520));
        expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        expect(find.textContaining('正在同步'), findsNothing);
        await _maybeSaveScreenshot(tester, boundaryKey, 'jobs_loading_$tag.png');

        gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFeatureSkeletonList), findsNothing);
        expect(find.byType(GrassBagFeatureEmptyCard), findsOneWidget);
        expect(find.text('暂无后台任务'), findsOneWidget);
        expect(find.text('启动一条后台命令'), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'jobs_empty_$tag.png');

        await _drainAndDispose(tester, container, ctrl);
      }
    });

    testWidgets('SchedulesPage renders schedule skeleton while loading then upgraded empty card', (
      tester,
    ) async {
      _configurePhoneViewport(tester);

      for (final brightness in const [Brightness.dark, Brightness.light]) {
        final tag = brightness == Brightness.light ? 'light' : 'dark';
        final gate = Completer<void>();
        final ctrl = _DeferredRefreshController()..schedulesGate = gate;
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        container.read(appProvider);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          connectionPhase: ConnectionPhase.connected,
          schedules: const [],
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapFeatureApp(
            const SchedulesPage(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: brightness,
          ),
        );
        await tester.pump(const Duration(milliseconds: 520));
        expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        expect(find.textContaining('正在同步'), findsNothing);
        await _maybeSaveScreenshot(tester, boundaryKey, 'schedules_loading_$tag.png');

        gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFeatureSkeletonList), findsNothing);
        expect(find.byKey(const ValueKey('schedules-empty-0')), findsOneWidget);
        expect(find.byType(GrassBagFeatureEmptyCard), findsOneWidget);
        expect(find.text('暂无定时任务'), findsOneWidget);
        expect(find.text('新建定时任务'), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'schedules_empty_$tag.png');

        await _drainAndDispose(tester, container, ctrl);
      }
    });

    testWidgets('SubagentsPage renders subagent skeleton while loading then upgraded empty card', (
      tester,
    ) async {
      _configurePhoneViewport(tester);

      for (final brightness in const [Brightness.dark, Brightness.light]) {
        final tag = brightness == Brightness.light ? 'light' : 'dark';
        final gate = Completer<void>();
        final ctrl = _DeferredRefreshController()..subagentsGate = gate;
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        container.read(appProvider);
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          connectionPhase: ConnectionPhase.connected,
          subagents: const [],
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapFeatureApp(
            const SubagentsPage(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: brightness,
          ),
        );
        await tester.pump(const Duration(milliseconds: 520));
        expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
        expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
        expect(find.textContaining('正在同步'), findsNothing);

        gate.complete();
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFeatureEmptyCard), findsOneWidget);
        expect(find.text('暂无协作子代理'), findsOneWidget);
        expect(find.text('去对话试试多代理协作'), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'subagents_empty_$tag.png');

        await _drainAndDispose(tester, container, ctrl);
      }
    });

    testWidgets('PluginsCenterPage renders plugin skeleton while loading then upgraded empty card', (
      tester,
    ) async {
      _configurePhoneViewport(tester);

      final gate = Completer<void>();
      final ctrl = _DeferredRefreshController()..pluginsGate = gate;
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      container.read(appProvider);
      ctrl.state = ctrl.state.copyWith(
        glassTier: GrassBagGlassTier.solid,
        connectionPhase: ConnectionPhase.connected,
        plugins: const [],
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapFeatureApp(
          const PluginsCenterPage(),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump(const Duration(milliseconds: 520));
      expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.textContaining('正在加载'), findsNothing);
      await _maybeSaveScreenshot(tester, boundaryKey, 'plugins_loading_dark.png');

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(GrassBagFeatureEmptyCard), findsOneWidget);
      expect(find.text('暂未发现可用插件'), findsOneWidget);
      expect(find.text('浏览插件市场'), findsOneWidget);
      await _maybeSaveScreenshot(tester, boundaryKey, 'plugins_empty_dark.png');

      await _drainAndDispose(tester, container, ctrl);
    });

    testWidgets(
      'GrassBagFeatureSkeletonList degrades cleanly to static under reduceMotion with zero ticker leaks',
      (tester) async {
        _configurePhoneViewport(tester);

        for (final preset in GrassBagFeatureSkeletonPreset.values) {
          final ctrl = _DeferredRefreshController();
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final boundaryKey = GlobalKey();

          await tester.pumpWidget(
            _wrapFeatureApp(
              Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: GrassBagFeatureSkeletonList(preset: preset),
                ),
              ),
              container: container,
              boundaryKey: boundaryKey,
              brightness: Brightness.dark,
              disableAnimations: true,
            ),
          );
          // Must settle immediately because reduceMotion disables the repeating shimmer ticker.
          await tester.pumpAndSettle();
          expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);

          await _drainAndDispose(tester, container, ctrl);
        }
      },
    );

    testWidgets('GrassBagFeatureStatusPill renders all semantic tones cleanly in Light and Dark', (
      tester,
    ) async {
      _configurePhoneViewport(tester);

      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final ctrl = _DeferredRefreshController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final boundaryKey = GlobalKey();

        await tester.pumpWidget(
          _wrapFeatureApp(
            const Scaffold(
              body: Center(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    GrassBagFeatureStatusPill(
                      label: '运行中',
                      tone: GrassBagFeatureStatusTone.success,
                      showDot: true,
                      pulsing: true,
                    ),
                    GrassBagFeatureStatusPill(
                      label: '执行中',
                      tone: GrassBagFeatureStatusTone.primary,
                      showDot: true,
                      pulsing: true,
                    ),
                    GrassBagFeatureStatusPill(
                      label: '已暂停',
                      tone: GrassBagFeatureStatusTone.warning,
                    ),
                    GrassBagFeatureStatusPill(
                      label: '失败',
                      tone: GrassBagFeatureStatusTone.danger,
                    ),
                    GrassBagFeatureStatusPill(
                      label: '已结束',
                      tone: GrassBagFeatureStatusTone.neutral,
                    ),
                    GrassBagFeatureStatusPill(
                      label: '界面',
                      tone: GrassBagFeatureStatusTone.primary,
                      icon: CupertinoIcons.macwindow,
                      compact: true,
                    ),
                  ],
                ),
              ),
            ),
            container: container,
            boundaryKey: boundaryKey,
            brightness: brightness,
            disableAnimations: true,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(GrassBagFeatureStatusPill), findsNWidgets(6));
        expect(find.text('运行中'), findsOneWidget);
        expect(find.text('已暂停'), findsOneWidget);
        expect(find.text('失败'), findsOneWidget);

        await _drainAndDispose(tester, container, ctrl);
      }
    });
  });
}
