import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

GbMiniAppPackage _makeCustomApp({
  required String id,
  required String name,
  String subtitle = '',
  String author = '测试作者',
  String icon = 'sparkles',
  String accent = 'teal',
  List<String> tags = const <String>[],
  bool isScripting = true,
}) {
  return GbMiniAppPackage(
    id: id,
    name: name,
    subtitle: subtitle,
    icon: icon,
    accent: accent,
    author: author,
    builtIn: false,
    runtimeKind: isScripting
        ? GbMiniAppRuntimeKind.scripting
        : GbMiniAppRuntimeKind.declarative,
    initialPage: 'home',
    pages: isScripting
        ? const <String, GbMiniAppPageSpec>{}
        : <String, GbMiniAppPageSpec>{
            'home': GbMiniAppPageSpec(
              id: 'home',
              title: name,
              body: const <String, dynamic>{
                'type': 'column',
                'children': [
                  <String, dynamic>{'type': 'text', 'text': 'Hello'},
                ],
              },
            ),
          },
    entryFile: 'index.tsx',
    files: isScripting
        ? const <String, String>{
            'index.tsx': 'export default function App() { return null; }',
          }
        : const <String, String>{},
    scriptingMeta: tags.isEmpty
        ? const <String, dynamic>{}
        : <String, dynamic>{'tags': tags},
  );
}

Widget _wrapMiniAppsPage({
  required Widget home,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  ProviderContainer? container,
  GlobalKey? boundaryKey,
  bool useRealFonts = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = useRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (ctx, child) {
        final mq = MediaQuery.of(ctx);
        Widget body = MediaQuery(
          data: mq.copyWith(
            padding: const EdgeInsets.only(top: 44, bottom: 28),
            viewPadding: const EdgeInsets.only(top: 44, bottom: 28),
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              child: GrassBagGlobalToastHost(
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          ),
        );
        if (useRealFonts) {
          body = DefaultTextStyle.merge(
            style: const TextStyle(
              fontFamily: 'HiraginoSansGB',
              fontFamilyFallback: ['SFPro', 'ArialUnicode'],
            ),
            child: body,
          );
        }
        return body;
      },
      home: home,
    ),
  );

  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  } else {
    app = ProviderScope(child: app);
  }

  if (boundaryKey != null) {
    return RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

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
          final bytes = await f.readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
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

  const cjk = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjk);
  await tryLoad('Hiragino Sans GB', cjk);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);

  String? cupertinoTtf;
  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
              final candidate = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(candidate).existsSync()) cupertinoTtf = candidate;
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const captureOut = String.fromEnvironment('UX5_CAPTURE_OUT');

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GbMiniAppRegistry.instance.resetForTest();
    await GbMiniAppRegistry.instance.ensureLoaded(force: true);
  });

  group('GbMiniAppRegistry pin, recent & search persistence', () {
    test('togglePin persists pinnedMiniAppIds across cold reload', () async {
      final reg = GbMiniAppRegistry.instance;
      expect(reg.isPinned('calm-breath'), isFalse);
      expect(reg.pinnedMiniAppIds, isEmpty);

      final pinned = await reg.togglePin('calm-breath');
      expect(pinned, isTrue);
      expect(reg.isPinned('calm-breath'), isTrue);
      expect(reg.pinnedMiniAppIds, contains('calm-breath'));

      // Simulate cold restart by resetting in-memory cache and reloading from prefs.
      reg.resetForTest();
      expect(reg.isPinned('calm-breath'), isFalse);
      await reg.ensureLoaded(force: true);
      expect(reg.isPinned('calm-breath'), isTrue);

      final unpinned = await reg.togglePin('calm-breath');
      expect(unpinned, isFalse);
      expect(reg.isPinned('calm-breath'), isFalse);

      reg.resetForTest();
      await reg.ensureLoaded(force: true);
      expect(reg.isPinned('calm-breath'), isFalse);
      expect(reg.pinnedMiniAppIds, isEmpty);
    });

    test('recordOpened updates lastOpenedAtMs, persists, and drives stable pin-first sorting', () async {
      final reg = GbMiniAppRegistry.instance;
      final a = _makeCustomApp(id: 'app-a', name: 'A 工具');
      final b = _makeCustomApp(id: 'app-b', name: 'B 工具');
      final c = _makeCustomApp(id: 'app-c', name: 'C 工具');
      final d = _makeCustomApp(id: 'app-d', name: 'D 工具');

      await reg.recordOpened('app-b', timestampMs: 1000);
      await reg.recordOpened('app-c', timestampMs: 2500);
      await reg.togglePin('app-d');

      expect(reg.lastOpenedAtMs['app-b'], 1000);
      expect(reg.lastOpenedAtMs['app-c'], 2500);

      // Pinned first (app-d), then recent desc (app-c, app-b), then untouched (app-a).
      final sorted = reg.sortByPinAndRecent(<GbMiniAppPackage>[a, b, c, d]);
      expect(sorted.map((e) => e.id).toList(), <String>['app-d', 'app-c', 'app-b', 'app-a']);

      // Pinning app-b as well: both pinned, app-b has lastOpenedAtMs 1000 > app-d (0).
      await reg.togglePin('app-b');
      final sorted2 = reg.sortByPinAndRecent(<GbMiniAppPackage>[a, b, c, d]);
      expect(sorted2.map((e) => e.id).toList(), <String>['app-b', 'app-d', 'app-c', 'app-a']);

      // Quick-launch excludes untouched app-a.
      final quick = reg.quickLaunchApps(<GbMiniAppPackage>[a, b, c, d]);
      expect(quick.map((e) => e.id).toList(), <String>['app-b', 'app-d', 'app-c']);

      // Cold reload preserves both pinnedMiniAppIds and lastOpenedAtMs.
      reg.resetForTest();
      await reg.ensureLoaded(force: true);
      expect(reg.isPinned('app-b'), isTrue);
      expect(reg.isPinned('app-d'), isTrue);
      expect(reg.lastOpenedAt('app-b'), 1000);
      expect(reg.lastOpenedAt('app-c'), 2500);
    });

    test('matchesSearchQuery filters by name, subtitle, id, author, tags & fuzzy subsequence', () {
      final pkg = _makeCustomApp(
        id: 'pomodoro-timer-pro',
        name: '番茄专注钟',
        subtitle: '极简倒计时与白噪音休息提醒',
        author: 'LinusChen',
        tags: const <String>['效率', 'focus', 'work'],
      );

      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, ''), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, '番茄'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, '白噪音'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, 'pomodoro'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, 'linuschen'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, 'focus'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, '效率 番茄'), isTrue);
      // Fuzzy subsequence on id ('pmtp' -> pomodoro-timer-pro).
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, 'pmtp'), isTrue);
      expect(GbMiniAppRegistry.matchesSearchQuery(pkg, '不存在的关键词'), isFalse);
    });
  });

  group('MiniAppsCenterPage quick-launch bar, menu pin & instant search', () {
    testWidgets('renders top quick-launch bar for pinned/recent apps and toggles pin from card menu',
        (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final reg = GbMiniAppRegistry.instance;
      final custom1 = _makeCustomApp(
        id: 'ux5-notes',
        name: '随手速记',
        subtitle: '秒开记录灵感与待办',
        author: 'Alice',
        icon: 'doc',
        accent: 'emerald',
        tags: const <String>['笔记', 'memo'],
      );
      final custom2 = _makeCustomApp(
        id: 'ux5-weather',
        name: '极简天气',
        subtitle: '空气质量与降雨雷达',
        author: 'Bob',
        icon: 'bolt',
        accent: 'amber',
        tags: const <String>['生活', 'weather'],
      );
      await reg.upsertCustomApp(custom1);
      await reg.upsertCustomApp(custom2);

      await tester.pumpWidget(
        _wrapMiniAppsPage(home: const MiniAppsCenterPage()),
      );
      await tester.pumpAndSettle();

      // Initially nothing pinned or opened -> quick-launch bar is hidden.
      expect(find.byKey(const ValueKey('miniapps-quick-launch-bar')), findsNothing);

      // Record an open on custom2 and pin custom1 via menu.
      await reg.recordOpened('ux5-weather', timestampMs: 5000);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('miniapps-quick-launch-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-quick-launch-ux5-weather')), findsOneWidget);

      // Open card quick action menu for ux5-notes and tap "置顶到常用".
      final moreBtn = find.descendant(
        of: find.byKey(const ValueKey('miniapp-card-ux5-notes')),
        matching: find.byType(IconButton),
      );
      await tester.ensureVisible(moreBtn);
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();

      final pinTile = find.byKey(const ValueKey('miniapp-toggle-pin-ux5-notes'));
      expect(pinTile, findsOneWidget);
      expect(find.text('置顶到常用'), findsOneWidget);
      await tester.tap(pinTile);
      await tester.pumpAndSettle();

      expect(reg.isPinned('ux5-notes'), isTrue);
      expect(find.byKey(const ValueKey('miniapp-quick-launch-ux5-notes')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-pinned-ux5-notes')), findsOneWidget);

      // Re-open menu and unpin.
      await tester.ensureVisible(moreBtn);
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
      expect(find.text('取消置顶'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('miniapp-toggle-pin-ux5-notes')));
      await tester.pumpAndSettle();

      expect(reg.isPinned('ux5-notes'), isFalse);
      expect(find.byKey(const ValueKey('miniapp-card-pinned-ux5-notes')), findsNothing);
    });

    testWidgets('instant search filters by name, author, tags and clears cleanly', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final reg = GbMiniAppRegistry.instance;
      await reg.upsertCustomApp(
        _makeCustomApp(
          id: 'ux5-ledger',
          name: '轻舟记账',
          subtitle: '离线收支与月度分类统计',
          author: 'StudioOne',
          icon: 'chart',
          accent: 'indigo',
          tags: const <String>['财务', 'budget'],
        ),
      );
      await reg.upsertCustomApp(
        _makeCustomApp(
          id: 'ux5-habit',
          name: '习惯星图',
          subtitle: '连续打卡与周报追踪',
          author: 'StudioTwo',
          icon: 'flame',
          accent: 'rose',
          tags: const <String>['健康', 'streak'],
        ),
      );

      await tester.pumpWidget(
        _wrapMiniAppsPage(home: const MiniAppsCenterPage()),
      );
      await tester.pumpAndSettle();

      final searchField = find.byKey(const ValueKey('miniapps-search-field'));
      expect(searchField, findsOneWidget);
      expect(find.byKey(const ValueKey('miniapps-search-clear')), findsNothing);

      // Search by tag 'budget' -> only ux5-ledger matches.
      await tester.enterText(searchField, 'budget');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('miniapps-search-clear')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-ux5-ledger')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-ux5-habit')), findsNothing);

      // Search by author 'StudioTwo' -> only ux5-habit matches.
      await tester.enterText(searchField, 'StudioTwo');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('miniapp-card-ux5-habit')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-ux5-ledger')), findsNothing);

      // Search with no results -> graceful empty search state.
      await tester.enterText(searchField, 'zzz-no-such-miniapp-999');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('miniapps-search-empty-state')), findsOneWidget);
      expect(find.text('未找到匹配的小程序'), findsOneWidget);

      // One-tap clear button restores all cards.
      await tester.tap(find.byKey(const ValueKey('miniapps-search-clear')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('miniapps-search-clear')), findsNothing);
      expect(find.byKey(const ValueKey('miniapps-search-empty-state')), findsNothing);
      expect(find.byKey(const ValueKey('miniapp-card-ux5-ledger')), findsOneWidget);
      expect(find.byKey(const ValueKey('miniapp-card-ux5-habit')), findsOneWidget);
    });

    testWidgets('UX-5 2x light & dark side-by-side demo capture', (tester) async {
      if (captureOut.isEmpty) return;
      await tester.runAsync(_loadRealFontsIfAvailable);
      tester.view.physicalSize = const Size(820, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final reg = GbMiniAppRegistry.instance;
      await reg.upsertCustomApp(
        _makeCustomApp(
          id: 'ux5-focus-timer',
          name: '番茄专注',
          subtitle: '25 分钟深度专注与温和休息提醒',
          author: '我',
          icon: 'clock',
          accent: 'rose',
          tags: const <String>['效率', 'focus'],
        ),
      );
      await reg.upsertCustomApp(
        _makeCustomApp(
          id: 'ux5-quick-ledger',
          name: '轻舟记账',
          subtitle: '离线收支与月度分类统计看板',
          author: '我',
          icon: 'chart',
          accent: 'emerald',
          tags: const <String>['财务', 'budget'],
        ),
      );
      await reg.togglePin('ux5-focus-timer');
      await reg.togglePin('calm-breath');
      await reg.recordOpened('ux5-focus-timer', timestampMs: 9000);
      await reg.recordOpened('ux5-quick-ledger', timestampMs: 8000);
      await reg.recordOpened('page-pick', timestampMs: 7000);

      final lightContainer = ProviderContainer();
      lightContainer.read(appProvider.notifier).state =
          lightContainer.read(appProvider).copyWith(glassTier: GrassBagGlassTier.liquid);
      final darkContainer = ProviderContainer();
      darkContainer.read(appProvider.notifier).state =
          darkContainer.read(appProvider).copyWith(glassTier: GrassBagGlassTier.liquid);
      addTearDown(() {
        lightContainer.dispose();
        darkContainer.dispose();
      });

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: RepaintBoundary(
            key: boundaryKey,
            child: ColoredBox(
              color: const Color(0xFF14161A),
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  children: [
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: _wrapMiniAppsPage(
                          brightness: Brightness.light,
                          tier: GrassBagGlassTier.liquid,
                          container: lightContainer,
                          useRealFonts: true,
                          home: const MiniAppsCenterPage(),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(28),
                        child: _wrapMiniAppsPage(
                          brightness: Brightness.dark,
                          tier: GrassBagGlassTier.liquid,
                          container: darkContainer,
                          useRealFonts: true,
                          home: const MiniAppsCenterPage(),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      await tester.runAsync(() async {
        final boundary =
            boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
        if (boundary == null) return;
        final img = await boundary.toImage(pixelRatio: 2.0);
        final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
        img.dispose();
        if (bytes == null) return;
        final out = File(captureOut);
        out.parent.createSync(recursive: true);
        await out.writeAsBytes(bytes.buffer.asUint8List());
      });
    });
  });
}
