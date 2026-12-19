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
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/feature_state_widgets.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/jobs_page.dart';
import 'package:grassbag/ui/features/schedules_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())));
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SFMono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  final pubCache = Directory('${Platform.environment['HOME'] ?? ''}/.pub-cache/hosted/pub.dev');
  if (pubCache.existsSync()) {
    for (final entry in pubCache.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final ttf = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(ttf).existsSync()) {
          await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
          await tryLoad('CupertinoIcons', [ttf]);
          break;
        }
      }
    }
  }
}

class _DeferredTestController extends GrassBagController {
  Completer<void>? jobsGate;
  Completer<void>? schedulesGate;

  @override
  Future<void> refreshJobs({bool silent = false}) async {
    final g = jobsGate;
    if (g != null && !g.isCompleted) await g.future;
  }

  @override
  Future<void> refreshSchedules({bool silent = false}) async {
    final g = schedulesGate;
    if (g != null && !g.isCompleted) await g.future;
  }

  @override
  void subscribeJobStream(String jobId, {String? sessionId}) {}

  @override
  void unsubscribeJobStream(String jobId, {String? sessionId}) {}

  @override
  Future<bool> loadScheduleHistory(String id, {bool silent = false}) async => true;

  void releaseAllGates() {
    for (final g in [jobsGate, schedulesGate]) {
      if (g != null && !g.isCompleted) g.complete();
    }
  }
}

List<BackgroundJobRecord> _sampleJobs() => const [
      BackgroundJobRecord(
        id: 'job-run-1',
        command: 'flutter test --no-pub test/jobs_schedules_liquid_glass_r25_test.dart',
        cwd: '/Users/dev/grassbag/app',
        status: 'running',
        startedAtLabel: '20:14:32',
        outputLines: [
          '\$ flutter test --no-pub test/jobs_schedules_liquid_glass_r25_test.dart',
          '[pass] JobsPage floating loading capsule (light/dark)',
          '[pass] SchedulesPage borderless inner wells (3 tiers)',
          '[pass] Zero nested Fresnel rims inside GrassBagCard',
        ],
        sessionId: 'sess-main',
      ),
      BackgroundJobRecord(
        id: 'job-fail-1',
        command: 'npm run build:release',
        cwd: '/Users/dev/grassbag/server',
        status: 'failed',
        startedAtLabel: '19:58:10',
        outputLines: [
          'ERR! Missing env var SIGNING_CERT_PATH',
          'Process exited with code 1',
        ],
        sessionId: 'sess-main',
      ),
      BackgroundJobRecord(
        id: 'job-done-1',
        command: 'git status -sb',
        cwd: '/Users/dev/grassbag',
        status: 'completed',
        startedAtLabel: '19:42:05',
        outputLines: [
          '## style/r25-b1-jobs-schedules-liquid-glass',
          ' M app/lib/ui/features/jobs_page.dart',
        ],
        sessionId: 'sess-main',
      ),
    ];

List<ScheduleTaskRecord> _sampleSchedules() => const [
      ScheduleTaskRecord(
        id: 'sched-1',
        name: '每日工作区晨间巡检',
        cronExpr: '0 9 * * *',
        humanSchedule: '每天 09:00',
        timezone: 'Asia/Shanghai',
        prompt: '检查当前工作区的 git 状态、未提交改动、待办 Issue 与 CI 健康度，输出一份简洁清晰的晨间巡检报告，并标出需要优先处理的阻塞项。',
        enabled: true,
        lastRunAt: '今天 09:00',
        nextRunAt: '明天 09:00',
        lastStatus: 'ok',
        history: [
          '2026-12-19 09:00 · succeeded · 已汇总 3 条待审 PR',
          '2026-12-18 09:00 · succeeded · 工作区健康无阻塞',
          '2026-12-17 09:00 · failed · 主机短暂离线已自动跳过',
        ],
      ),
      ScheduleTaskRecord(
        id: 'sched-2',
        name: '每周依赖安全检查',
        cronExpr: '30 18 * * 5',
        humanSchedule: '每周五 18:30',
        timezone: 'Asia/Shanghai',
        prompt: '扫描 Flutter 与 Node 依赖的安全公告，整理可升级补丁版本。',
        enabled: false,
        status: 'paused',
        lastRunAt: '上周五 18:30',
        lastStatus: 'ok',
        history: [],
      ),
    ];

void _configureViewport(WidgetTester tester, {Size size = const Size(390, 844)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

_DeferredTestController _makeController({
  required GrassBagGlassTier tier,
  List<BackgroundJobRecord> jobs = const [],
  List<ScheduleTaskRecord> schedules = const [],
  Completer<void>? jobsGate,
  Completer<void>? schedulesGate,
}) {
  final ctrl = _DeferredTestController()
    ..jobsGate = jobsGate
    ..schedulesGate = schedulesGate;
  final activeHost = ctrl.state.activeHost.copyWith(
    online: true,
    bridged: true,
    directMode: true,
  );
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
    hosts: [for (final h in ctrl.state.hosts) h.id == activeHost.id ? activeHost : h],
    activeSessionId: 'sess-main',
    activeWorkspace: '/Users/dev/grassbag/app',
    jobs: jobs,
    schedules: schedules,
  );
  return ctrl;
}

Widget _wrapApp(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool disableAnimations = false,
  bool highContrast = false,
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
          Widget body = GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
            ),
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
          if (disableAnimations || highContrast) {
            body = MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: disableAnimations,
                highContrast: highContrast,
              ),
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

Future<void> _maybeSavePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    await File('${outDir.path}/$filename').writeAsBytes(data.buffer.asUint8List());
  });
}

Future<void> _drainAndDispose(
  WidgetTester tester,
  ProviderContainer container,
  _DeferredTestController ctrl,
) async {
  ctrl.releaseAllGates();
  await tester.pumpWidget(const SizedBox.shrink());
  container.dispose();
  await tester.pump(const Duration(seconds: 2));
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
      await _loadRealFontsIfAvailable();
    }
  });

  testWidgets('JobsPage loading state renders across light/dark and captures PNGs', (tester) async {
    _configureViewport(tester);
    for (final brightness in const [Brightness.light, Brightness.dark]) {
      final tag = brightness == Brightness.light ? 'light' : 'dark';
      final gate = Completer<void>();
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid, jobsGate: gate);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const JobsPage(),
          container: container,
          boundaryKey: key,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
      expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.text('正在加载后台任务…'), findsOneWidget);
      expect(find.textContaining('正在同步'), findsNothing);
      await _maybeSavePng(tester, key, 'jobs_loading_$tag.png');
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('JobsPage loading capsule pauses spinner under reduceMotion and adapts across tiers', (tester) async {
    _configureViewport(tester);
    for (final tier in GrassBagGlassTier.values) {
      final gate = Completer<void>();
      final ctrl = _makeController(tier: tier, jobsGate: gate);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const JobsPage(),
          container: container,
          boundaryKey: key,
          brightness: Brightness.light,
          tier: tier,
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final indicator = tester.widget<CupertinoActivityIndicator>(find.byType(CupertinoActivityIndicator));
      expect(indicator.animating, isFalse, reason: 'spinner must pause under reduceMotion for $tier');
      expect(find.text('正在加载后台任务…'), findsOneWidget);
      final capsule = tester.widget<GrassBagFresnelGlassSurface>(
        find.ancestor(
          of: find.text('正在加载后台任务…'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        ).first,
      );
      expect(capsule.elevated, isFalse);
      expect(capsule.paintTopSheen, isFalse);
      expect(capsule.isPill, isTrue);
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('JobsPage cards and expanded log console render across brightness and tiers', (tester) async {
    _configureViewport(tester);
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final tag = '${tier.name}_${brightness == Brightness.light ? 'light' : 'dark'}';
        final ctrl = _makeController(tier: tier, jobs: _sampleJobs());
        final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
        container.read(appProvider);
        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            const JobsPage(),
            container: container,
            boundaryKey: key,
            brightness: brightness,
            tier: tier,
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
        expect(find.text('后台任务'), findsOneWidget);
        // Verify zero nested GrassBagFresnelGlassSurface action pills inside GrassBagCard
        final togglePillAncestor = find.ancestor(
          of: find.text('收起日志'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        // Only the outer GrassBagCard's Fresnel surface should wrap the action pill
        expect(togglePillAncestor, findsOneWidget, reason: 'nested glass pill double-rim in $tag');
        final rerunPillAncestor = find.ancestor(
          of: find.text('重新运行'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        expect(rerunPillAncestor, findsNWidgets(2), reason: 'only outer cards wrap rerun pills in $tag');
        final logAncestor = find.ancestor(
          of: find.textContaining('Zero nested Fresnel rims'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        expect(logAncestor, findsOneWidget, reason: 'log console must not add a second Fresnel rim in $tag');
        final logPainters = tester.widgetList<CustomPaint>(
          find.ancestor(
            of: find.textContaining('Zero nested Fresnel rims'),
            matching: find.byType(CustomPaint),
          ),
        );
        final innerRimPainters = logPainters.where(
          (cp) => cp.foregroundPainter is GrassBagFresnelRimPainter &&
              (cp.foregroundPainter as GrassBagFresnelRimPainter).innerWell,
        );
        expect(innerRimPainters, isEmpty, reason: 'log console must not paint innerWell Fresnel rim in $tag');
        if (tier == GrassBagGlassTier.liquid || tier == GrassBagGlassTier.solid) {
          await _maybeSavePng(tester, key, 'jobs_cards_$tag.png');
        }
        await _drainAndDispose(tester, container, ctrl);
      }
    }
  });

  testWidgets('JobsPage and SchedulesPage honor highContrast border separation', (tester) async {
    _configureViewport(tester);
    for (final page in const <Widget>[JobsPage(), SchedulesPage()]) {
      final ctrl = _makeController(
        tier: GrassBagGlassTier.liquid,
        jobs: _sampleJobs(),
        schedules: _sampleSchedules(),
      );
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          page,
          container: container,
          boundaryKey: key,
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      final probe = page is JobsPage ? find.text('收起日志') : find.text('0 9 * * *');
      final box = tester.widget<DecoratedBox>(
        find.ancestor(of: probe, matching: find.byType(DecoratedBox)).first,
      );
      final shape = (box.decoration as ShapeDecoration).shape;
      final side = shape is StadiumBorder
          ? shape.side
          : (shape is RoundedSuperellipseBorder ? shape.side : BorderSide.none);
      expect(side.width, greaterThan(0), reason: 'highContrast must restore accessible outline');
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('JobsPage launch sheet renders across light/dark', (tester) async {
    _configureViewport(tester);
    for (final brightness in const [Brightness.light, Brightness.dark]) {
      final tag = brightness == Brightness.light ? 'light' : 'dark';
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid, jobs: _sampleJobs());
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const JobsPage(),
          container: container,
          boundaryKey: key,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byTooltip('启动后台命令'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('启动后台命令'), findsOneWidget);
      await _maybeSavePng(tester, key, 'jobs_sheet_$tag.png');
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('SchedulesPage loading state renders across light/dark and captures PNGs', (tester) async {
    _configureViewport(tester);
    for (final brightness in const [Brightness.light, Brightness.dark]) {
      final tag = brightness == Brightness.light ? 'light' : 'dark';
      final gate = Completer<void>();
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid, schedulesGate: gate);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const SchedulesPage(),
          container: container,
          boundaryKey: key,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
      expect(find.byType(GrassBagFeatureSkeletonList), findsOneWidget);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.text('正在加载定时任务…'), findsOneWidget);
      expect(find.textContaining('正在同步'), findsNothing);
      await _maybeSavePng(tester, key, 'schedules_loading_$tag.png');
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('SchedulesPage loading capsule pauses spinner under reduceMotion and adapts across tiers', (tester) async {
    _configureViewport(tester);
    for (final tier in GrassBagGlassTier.values) {
      final gate = Completer<void>();
      final ctrl = _makeController(tier: tier, schedulesGate: gate);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const SchedulesPage(),
          container: container,
          boundaryKey: key,
          brightness: Brightness.dark,
          tier: tier,
          disableAnimations: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      final indicator = tester.widget<CupertinoActivityIndicator>(find.byType(CupertinoActivityIndicator));
      expect(indicator.animating, isFalse, reason: 'spinner must pause under reduceMotion for $tier');
      expect(find.text('正在加载定时任务…'), findsOneWidget);
      final capsule = tester.widget<GrassBagFresnelGlassSurface>(
        find.ancestor(
          of: find.text('正在加载定时任务…'),
          matching: find.byType(GrassBagFresnelGlassSurface),
        ).first,
      );
      expect(capsule.elevated, isFalse);
      expect(capsule.paintTopSheen, isFalse);
      expect(capsule.isPill, isTrue);
      await _drainAndDispose(tester, container, ctrl);
    }
  });

  testWidgets('SchedulesPage cards with expanded history render across brightness and tiers', (tester) async {
    _configureViewport(tester);
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in const [Brightness.light, Brightness.dark]) {
        final tag = '${tier.name}_${brightness == Brightness.light ? 'light' : 'dark'}';
        final ctrl = _makeController(tier: tier, schedules: _sampleSchedules());
        final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
        container.read(appProvider);
        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            const SchedulesPage(),
            container: container,
            boundaryKey: key,
            brightness: brightness,
            tier: tier,
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);
        expect(find.text('定时任务'), findsOneWidget);
        await tester.tap(find.text('记录 (3)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        expect(find.textContaining('已汇总 3 条待审 PR'), findsOneWidget);
        // Verify zero nested GrassBagFresnelGlassSurface inside GrassBagCard for cron pill, prompt, run button, or history panel
        for (final probe in <Finder>[
          find.text('0 9 * * *'),
          find.text('立即执行').first,
          find.textContaining('已汇总 3 条待审 PR'),
          find.textContaining('检查当前工作区的 git 状态'),
        ]) {
          final glassAncestors = find.ancestor(
            of: probe,
            matching: find.byType(GrassBagFresnelGlassSurface),
          );
          expect(glassAncestors, findsOneWidget, reason: 'unexpected nested glass surface in $tag');
        }
        // Verify zero paintTopSheen anywhere on SchedulesPage
        for (final glass in tester.widgetList<GrassBagFresnelGlassSurface>(
          find.byType(GrassBagFresnelGlassSurface),
        )) {
          expect(glass.paintTopSheen, isFalse, reason: 'paintTopSheen must be false in $tag');
        }
        // Verify zero inner border on nested DecoratedBox in non-highContrast mode
        final cronBox = tester.widget<DecoratedBox>(
          find.ancestor(of: find.text('0 9 * * *'), matching: find.byType(DecoratedBox)).first,
        );
        expect((cronBox.decoration as ShapeDecoration).shape, isA<StadiumBorder>());
        expect(((cronBox.decoration as ShapeDecoration).shape as StadiumBorder).side, BorderSide.none);
        if (tier == GrassBagGlassTier.liquid || tier == GrassBagGlassTier.solid) {
          await _maybeSavePng(tester, key, 'schedules_cards_$tag.png');
        }
        await _drainAndDispose(tester, container, ctrl);
      }
    }
  });

  testWidgets('SchedulesPage create sheet renders across light/dark', (tester) async {
    _configureViewport(tester);
    for (final brightness in const [Brightness.light, Brightness.dark]) {
      final tag = brightness == Brightness.light ? 'light' : 'dark';
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid, schedules: _sampleSchedules());
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      container.read(appProvider);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          const SchedulesPage(),
          container: container,
          boundaryKey: key,
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byTooltip('新建定时任务'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 550));
      expect(find.text('新建定时任务'), findsOneWidget);
      await _maybeSavePng(tester, key, 'schedules_sheet_$tag.png');
      await _drainAndDispose(tester, container, ctrl);
    }
  });
}
