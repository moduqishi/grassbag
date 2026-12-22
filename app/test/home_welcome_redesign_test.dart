import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_mascot.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _realFontsLoaded = false;

/// Extracts a single standalone TTF/OTF face from a TrueType Collection (`.ttc`),
/// matching [preferredNames] against Windows-Unicode name records (family/full/PostScript).
/// Falls back to [fallbackIndex] when no preferred name matches.
Uint8List? _extractTtcFace(
  Uint8List data, {
  List<String> preferredNames = const [],
  int fallbackIndex = 0,
}) {
  if (data.length < 16) return null;
  final bd = ByteData.sublistView(data);
  final tag = String.fromCharCodes(data.sublist(0, 4));
  if (tag != 'ttcf') return data;
  final numFonts = bd.getUint32(8, Endian.big);
  if (numFonts == 0 || data.length < 12 + numFonts * 4) return null;

  final offsets = <int>[
    for (var i = 0; i < numFonts; i++) bd.getUint32(12 + i * 4, Endian.big),
  ];

  int chosenIndex = fallbackIndex.clamp(0, numFonts - 1);
  if (preferredNames.isNotEmpty) {
    var foundPreferred = false;
    for (var idx = 0; idx < offsets.length && !foundPreferred; idx++) {
      final off = offsets[idx];
      if (off + 12 > data.length) continue;
      final numTables = bd.getUint16(off + 4, Endian.big);
      for (var t = 0; t < numTables && !foundPreferred; t++) {
        final rec = off + 12 + t * 16;
        if (rec + 16 > data.length) break;
        final tTag = String.fromCharCodes(data.sublist(rec, rec + 4));
        if (tTag != 'name') continue;
        final nOff = bd.getUint32(rec + 8, Endian.big);
        if (nOff + 6 > data.length) break;
        final count = bd.getUint16(nOff + 2, Endian.big);
        final strOff = bd.getUint16(nOff + 4, Endian.big);
        for (var r = 0; r < count; r++) {
          final nr = nOff + 6 + r * 12;
          if (nr + 12 > data.length) break;
          final pid = bd.getUint16(nr, Endian.big);
          final eid = bd.getUint16(nr + 2, Endian.big);
          final nid = bd.getUint16(nr + 6, Endian.big);
          if (pid == 3 && eid == 1 && (nid == 4 || nid == 6)) {
            final len = bd.getUint16(nr + 8, Endian.big);
            final sRel = bd.getUint16(nr + 10, Endian.big);
            final sStart = nOff + strOff + sRel;
            if (sStart + len <= data.length && len % 2 == 0) {
              final units = <int>[
                for (var k = 0; k < len; k += 2)
                  bd.getUint16(sStart + k, Endian.big),
              ];
              final decoded = String.fromCharCodes(units);
              if (preferredNames.contains(decoded)) {
                chosenIndex = idx;
                foundPreferred = true;
                break;
              }
            }
          }
        }
      }
    }
  }

  final off = offsets[chosenIndex];
  if (off + 12 > data.length) return null;
  final numTables = bd.getUint16(off + 4, Endian.big);
  final headerLen = 12 + numTables * 16;
  var totalLen = headerLen;
  final tables = <({int recOff, int tOff, int tLen, int paddedLen})>[];
  for (var i = 0; i < numTables; i++) {
    final rec = off + 12 + i * 16;
    if (rec + 16 > data.length) return null;
    final tOff = bd.getUint32(rec + 8, Endian.big);
    final tLen = bd.getUint32(rec + 12, Endian.big);
    if (tOff + tLen > data.length) return null;
    final paddedLen = (tLen + 3) & ~3;
    tables.add((recOff: rec, tOff: tOff, tLen: tLen, paddedLen: paddedLen));
    totalLen += paddedLen;
  }

  final out = Uint8List(totalLen);
  final outBd = ByteData.sublistView(out);
  out.setRange(0, 12, data, off);
  var writeOff = headerLen;
  for (var i = 0; i < tables.length; i++) {
    final entry = tables[i];
    final dirPos = 12 + i * 16;
    out.setRange(dirPos, dirPos + 8, data, entry.recOff); // tag + checksum
    outBd.setUint32(dirPos + 8, writeOff, Endian.big);
    outBd.setUint32(dirPos + 12, entry.tLen, Endian.big);
    out.setRange(writeOff, writeOff + entry.tLen, data, entry.tOff);
    writeOff += entry.paddedLen;
  }
  return out;
}

Future<void> _loadRealChineseFonts() async {
  if (_realFontsLoaded) return;
  _realFontsLoaded = true;

  Future<void> tryLoadBytes(String family, List<Uint8List> blobs) async {
    if (blobs.isEmpty) return;
    final loader = FontLoader(family);
    for (final b in blobs) {
      loader.addFont(Future<ByteData>.value(ByteData.sublistView(b)));
    }
    try {
      await loader.load();
    } catch (_) {}
  }

  Future<void> tryLoad(String family, List<String> paths) async {
    final blobs = <Uint8List>[];
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          blobs.add(await f.readAsBytes());
        } catch (_) {}
      }
    }
    await tryLoadBytes(family, blobs);
  }

  // Load ONLY verified full Simplified Chinese Songti Regular (w400) — NEVER Traditional
  // LiSongPro.ttf (missing 语/阅/开) or Japanese Hiragino Mincho ProN!
  // Songti.ttc face[0] is Black (w900), while face[6] is STSongti-SC-Regular (w400),
  // so extract STSongti-SC-Regular directly as a standalone TTF for Flutter's FontLoader.
  final songtiBlobs = <Uint8List>[];
  final songtiTtc = File('/System/Library/Fonts/Supplemental/Songti.ttc');
  if (songtiTtc.existsSync()) {
    try {
      final raw = await songtiTtc.readAsBytes();
      final regularSc = _extractTtcFace(
        raw,
        preferredNames: const ['STSongti-SC-Regular', 'Songti SC Regular'],
        fallbackIndex: 6,
      );
      if (regularSc != null) {
        songtiBlobs.add(regularSc);
      }
    } catch (_) {}
  }
  if (songtiBlobs.isEmpty) {
    final simSong = File(
      '/System/Library/AssetsV2/com_apple_MobileAsset_Font8/259e8f5a322e8dae602d51ac00aefb3d6b05c224.asset/AssetData/SimSong.ttc',
    );
    if (simSong.existsSync()) {
      try {
        final raw = await simSong.readAsBytes();
        final regular = _extractTtcFace(
          raw,
          preferredNames: const ['SimSong-Regular', 'SimSong Regular'],
          fallbackIndex: 0,
        );
        if (regular != null) {
          songtiBlobs.add(regular);
        }
      } catch (_) {}
    }
  }
  final cjk = <String>[
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/STHeiti Light.ttc',
  ];
  await tryLoadBytes('Songti SC', songtiBlobs);
  await tryLoadBytes('STSong', songtiBlobs);
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('Hiragino Sans GB', cjk);
  await tryLoad('HiraginoSansGB', cjk);
  await tryLoad('PingFang SC', cjk);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);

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
              final ttf = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(ttf).existsSync()) {
                await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
                await tryLoad('CupertinoIcons', [ttf]);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }

  final materialCandidates = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  for (final p in materialCandidates) {
    if (File(p).existsSync()) {
      await tryLoad('MaterialIcons', [p]);
      break;
    }
  }
}

GrassBagAppState _seedHomeState(
  GrassBagAppState base, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool isTemporaryChat = false,
}) {
  return base.copyWith(
    onboardingCompleted: true,
    glassTier: tier,
    accent: accent,
    isTemporaryChat: isTemporaryChat,
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    initialDomainsHydrated: true,
    activeWorkspace: 'grassbag',
    workspaces: const [
      WorkspaceItem(id: 'grassbag', name: 'grassbag', path: '/workspace/grassbag'),
    ],
    turns: const [],
    clearActiveSession: true,
    hosts: [
      base.localHost.copyWith(online: true, bridged: true),
    ],
    nativeRuntimeStatus: const NativeRuntimeStatus(
      initialized: true,
      engineRunning: true,
      engineState: 'running',
    ),
    activeModelProvider: 'deepseek-official',
    activeModelId: 'deepseek-chat',
    modelName: 'DeepSeek Chat',
    modelShort: 'DeepSeek Chat',
    routableProviders: const ['deepseek-official'],
    modelGroups: const [
      ModelCatalogGroup(
        id: 'deepseek-official',
        name: 'DeepSeek',
        routable: true,
        models: [
          ModelCatalogEntry(
            id: 'deepseek-chat',
            name: 'DeepSeek Chat',
            providerId: 'deepseek-official',
            providerName: 'DeepSeek',
          ),
        ],
      ),
    ],
  );
}

Future<void> _saveRepaintPng(
  WidgetTester tester,
  GlobalKey key,
  String outPath, {
  double pixelRatio = 2.0,
}) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final img = await boundary.toImage(pixelRatio: pixelRatio);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(outPath);
    f.parent.createSync(recursive: true);
    await f.writeAsBytes(bytes!.buffer.asUint8List());
  });
}

Widget _wrapEmptyState({
  required ProviderContainer container,
  required Widget child,
  Brightness brightness = Brightness.light,
  GrassBagAccent accent = GrassBagAccent.teal,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool disableAnimations = false,
}) {
  final tokens = GrassBagTokens.resolve(
    accent,
    brightness,
    highContrast: highContrast,
  );
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      home: Builder(
        builder: (context) {
          final mq = MediaQuery.of(context);
          return GrassBagGlassTierScope(
            tier: tier,
            child: MediaQuery(
              data: mq.copyWith(
                highContrast: highContrast,
                disableAnimations: disableAnimations,
              ),
              child: Scaffold(
                body: Stack(
                  fit: StackFit.expand,
                  children: [
                    const GrassBagCanvasBackground(),
                    child,
                  ],
                ),
              ),
            ),
          );
        },
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    const events = MethodChannel('dev.grassbag/native_events');
    const native = MethodChannel('dev.grassbag/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(native, (_) async => null);
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  group('Quiet Zen Gallery Home Welcome Redesign (Concept E Native Palette)', () {
    testWidgets(
      'renders frameless floating mascot, Songti poetic headline, single workspace glass capsule, borderless mist micro-row, and zero suggestion cards',
      (tester) async {
        tester.view.physicalSize = const Size(393, 852);
        tester.view.devicePixelRatio = 1.0;
        tester.view.viewPadding = const FakeViewPadding(top: 59, bottom: 34);
        tester.view.padding = const FakeViewPadding(top: 59, bottom: 34);
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              debugShowCheckedModeBanner: false,
              theme: GrassBagTokens.resolve(
                GrassBagAccent.teal,
                Brightness.light,
              ).toMaterialTheme(),
              home: const GrassBagShell(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 120));
        ctrl.state = _seedHomeState(container.read(appProvider));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        expect(tester.takeException(), isNull);

        // 1. Zero AI suggestion cards, suggestion chips, or rotating tip bar
        for (final removedCopy in const [
          '看看工作区',
          '跑一遍测试',
          '梳理 Git 改动',
          '整理项目文档',
          '整理手机文件',
          '操控手机',
          '临时草拟文案',
          '快速验证代码',
        ]) {
          expect(find.text(removedCopy), findsNothing);
        }
        expect(find.byTooltip('轻点切换使用提示'), findsNothing);

        // 2. Frameless floating GrassBagMascot (NO glass box / squircle tray)
        final mascotFinder = find.descendant(
          of: find.byType(ChatEmptyState),
          matching: find.byType(GrassBagMascot),
        );
        expect(mascotFinder, findsOneWidget);
        expect(
          find.ancestor(
            of: mascotFinder,
            matching: find.byType(GrassBagFresnelGlassSurface),
          ),
          findsNothing,
        );

        // 3. Poetic Songti editorial headline typography (w400, Songti SC fallback)
        final headlineFinder = find.text('静候此刻，想从哪里开始？');
        expect(headlineFinder, findsOneWidget);
        final headlineWidget = tester.widget<Text>(headlineFinder);
        expect(headlineWidget.style?.fontWeight, FontWeight.w400);
        expect(headlineWidget.style?.fontFamily, 'Songti SC');
        expect(headlineWidget.style?.fontFamilyFallback, contains('Songti SC'));

        // 4. Poised golden-horizon composition: balanced sky & floor, generous Toast clearance
        final mascotRect = tester.getRect(mascotFinder);
        final headlineRect = tester.getRect(headlineFinder);
        final dockRect = tester.getRect(
          find.byKey(const ValueKey('empty-quiet-context-dock')),
        );
        final composerRect = tester.getRect(
          find.byKey(const ValueKey('composer-pill')),
        );
        expect(mascotRect.center.dy, inInclusiveRange(220.0, 360.0));
        expect(dockRect.top - headlineRect.bottom, inInclusiveRange(22.0, 56.0));
        expect(dockRect.bottom, lessThan(composerRect.top));
        expect(composerRect.top - dockRect.bottom, greaterThan(100.0));

        // 5. Single sleek workspace Liquid Glass capsule above borderless weightless mist micro-row
        final wsAnchor = find.byKey(const ValueKey('empty-workspace-anchor'));
        final presetFinder = find.byKey(const ValueKey('empty-chat-preset'));
        final permFinder = find.byKey(const ValueKey('empty-chat-permission'));
        final tempFinder = find.byKey(const ValueKey('empty-temp-chat-toggle'));

        expect(
          find.descendant(
            of: wsAnchor,
            matching: find.byType(GrassBagFresnelGlassSurface),
          ),
          findsOneWidget,
        );
        // Mist row has ZERO outer glass box at rest
        expect(
          find.ancestor(
            of: presetFinder,
            matching: find.byType(GrassBagFresnelGlassSurface),
          ),
          findsNothing,
        );

        final wsRect = tester.getRect(wsAnchor);
        final presetRect = tester.getRect(presetFinder);
        final permRect = tester.getRect(permFinder);
        final tempRect = tester.getRect(tempFinder);

        expect(wsRect.width, lessThan(200.0));
        expect(wsRect.center.dx, closeTo(393.0 / 2.0, 1.5));
        expect(presetRect.top, greaterThan(wsRect.bottom));
        expect((presetRect.center.dy - permRect.center.dy).abs(), lessThan(1.5));
        expect((permRect.center.dy - tempRect.center.dy).abs(), lessThan(1.5));
        expect(permRect.left, greaterThan(presetRect.right));
        expect(tempRect.left, greaterThan(permRect.right));

        // 6. Temporary chat welcome omits redundant middle '退出临时聊天' / workspace capsule,
        // keeps balanced vertical rhythm, and exits cleanly via either mist chip or top bar
        await tester.tap(tempFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(tester.takeException(), isNull);
        expect(container.read(appProvider).isTemporaryChat, isTrue);
        expect(find.text('片刻私语，阅后无痕'), findsOneWidget);
        expect(find.text('退出临时聊天'), findsNothing);
        expect(wsAnchor, findsNothing);
        final tempMascotRect = tester.getRect(mascotFinder);
        expect((tempMascotRect.center.dy - mascotRect.center.dy).abs(), lessThan(14.0));

        // Exit via highlighted '临时聊天' mist chip
        await tester.tap(tempFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(container.read(appProvider).isTemporaryChat, isFalse);
        expect(wsAnchor, findsOneWidget);

        // Re-enter temporary chat and exit via top-bar new-chat button
        await tester.tap(tempFinder);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(container.read(appProvider).isTemporaryChat, isTrue);
        await tester.tap(find.byIcon(CupertinoIcons.square_pencil).first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(container.read(appProvider).isTemporaryChat, isFalse);
        expect(find.text('静候此刻，想从哪里开始？'), findsOneWidget);
        expect(wsAnchor, findsOneWidget);

        await tester.pump(const Duration(seconds: 6));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 200));
      },
    );

    testWidgets(
      'workspace, preset, permission sheets and temporary chat toggle all work cleanly',
      (tester) async {
        tester.view.physicalSize = const Size(393, 852);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedHomeState(container.read(appProvider));

        var suggestionCalls = 0;
        await tester.pumpWidget(
          _wrapEmptyState(
            container: container,
            child: ChatEmptyState(
              availableHeight: 580,
              onSuggestionTap: (_) => suggestionCalls++,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tap workspace capsule -> opens workspace sheet
        await tester.tap(find.byKey(const ValueKey('empty-workspace-anchor')));
        await tester.pumpAndSettle();
        expect(find.text('选择工作区'), findsWidgets);
        Navigator.of(tester.element(find.byType(ChatEmptyState))).pop();
        await tester.pumpAndSettle();

        // Tap preset segment -> opens preset sheet
        await tester.tap(find.byKey(const ValueKey('empty-chat-preset')));
        await tester.pumpAndSettle();
        expect(find.text('标准模式'), findsWidgets);
        Navigator.of(tester.element(find.byType(ChatEmptyState))).pop();
        await tester.pumpAndSettle();

        // Tap permission segment -> opens permission sheet
        await tester.tap(find.byKey(const ValueKey('empty-chat-permission')));
        await tester.pumpAndSettle();
        expect(find.text('只读模式'), findsWidgets);
        Navigator.of(tester.element(find.byType(ChatEmptyState))).pop();
        await tester.pumpAndSettle();

        // Tap temporary chat item -> activates incognito state + tinted micro-pill,
        // omitting the middle workspace capsule (no redundant '退出临时聊天' button).
        final mascotBeforeTemp = tester.getRect(find.byType(GrassBagMascot));
        await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).isTemporaryChat, isTrue);
        expect(find.text('片刻私语，阅后无痕'), findsOneWidget);
        expect(find.text('临时聊天'), findsWidgets);
        expect(find.text('退出临时聊天'), findsNothing);
        expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsNothing);
        expect(find.textContaining('原件不删，工作区外的修改不撤回'), findsOneWidget);
        // Vertical rhythm stays optically balanced with normal mode (minimal mascot shift)
        final mascotInTemp = tester.getRect(find.byType(GrassBagMascot));
        expect((mascotInTemp.center.dy - mascotBeforeTemp.center.dy).abs(), lessThan(14.0));

        // Tap highlighted '临时聊天' mist chip again -> exits temporary chat cleanly
        await tester.tap(find.byKey(const ValueKey('empty-temp-chat-toggle')));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).isTemporaryChat, isFalse);
        expect(find.text('静候此刻，想从哪里开始？'), findsOneWidget);
        expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsOneWidget);
        expect(suggestionCalls, 0);
        expect(tester.takeException(), isNull);
        // Drain auto-dismiss toast timers cleanly
        await tester.pump(const Duration(seconds: 6));
      },
    );

    testWidgets(
      'editorial headline enforces Simplified Chinese locale and blocks Japanese/Traditional/generic serif fallback mixing',
      (tester) async {
        // 1. Guard static fallback chain against JP / Traditional / generic Latin serif hijack
        final fallback = ChatEmptyState.editorialSerifFallback;
        expect(fallback, isNotEmpty);
        expect(fallback.first, 'Songti SC');
        for (final entry in fallback) {
          final lower = entry.toLowerCase();
          expect(lower, isNot(contains('mincho')));
          expect(lower, isNot(contains('songti tc')));
          expect(lower, isNot(contains('lisong')));
          expect(lower, isNot(contains('pingfang tc')));
          expect(lower, isNot(contains('cjk tc')));
          expect(lower, isNot(contains('cjk jp')));
          expect(lower, isNot(contains('georgia')));
          expect(lower, isNot('serif'));
        }

        // 2. Verify both normal and temporary headlines bind zh-Hans locale on Text & TextStyle
        for (final isTemp in const [false, true]) {
          final container = ProviderContainer();
          container.read(appProvider.notifier).state = _seedHomeState(
            container.read(appProvider),
            isTemporaryChat: isTemp,
          );
          await tester.pumpWidget(
            _wrapEmptyState(
              container: container,
              child: ChatEmptyState(
                availableHeight: 580,
                onSuggestionTap: (_) {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          final headline = tester.widget<Text>(
            find.byKey(const ValueKey('empty-hero-headline')),
          );
          expect(
            headline.data,
            isTemp ? '片刻私语，阅后无痕' : '静候此刻，想从哪里开始？',
          );
          expect(headline.locale, const Locale('zh', 'Hans'));
          expect(headline.style?.locale, const Locale('zh', 'Hans'));
          expect(headline.style?.fontFamily, 'Songti SC');
          expect(
            headline.style?.fontFamilyFallback,
            orderedEquals(ChatEmptyState.editorialSerifFallback),
          );

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
        }
      },
    );

    testWidgets(
      'adapts cleanly across 3 glass tiers, highContrast, reduceMotion, 6 accents, 375x667, keyboard-open, and iPad wide screen with zero overflow',
      (tester) async {
        final viewports = <Size>[
          const Size(375, 667),
          const Size(393, 852),
          const Size(1024, 768),
        ];

        for (final size in viewports) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;

          for (final brightness in Brightness.values) {
            for (final tier in GrassBagGlassTier.values) {
              final container = ProviderContainer();
              container.read(appProvider.notifier).state = _seedHomeState(
                container.read(appProvider),
                tier: tier,
              );
              await tester.pumpWidget(
                _wrapEmptyState(
                  container: container,
                  brightness: brightness,
                  tier: tier,
                  disableAnimations: tier == GrassBagGlassTier.solid,
                  child: ChatEmptyState(
                    availableHeight: size.height - 220,
                    onSuggestionTap: (_) {},
                  ),
                ),
              );
              await tester.pumpAndSettle();
              expect(tester.takeException(), isNull);
              expect(find.byKey(const ValueKey('empty-quiet-context-dock')), findsOneWidget);
              await tester.pumpWidget(const SizedBox.shrink());
              container.dispose();
            }
          }
        }

        // High contrast + all 6 accents + keyboard-compressed height on compact 375x667
        tester.view.physicalSize = const Size(375, 667);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        for (final accent in GrassBagAccent.values) {
          final container = ProviderContainer();
          container.read(appProvider.notifier).state = _seedHomeState(
            container.read(appProvider),
            accent: accent,
          );
          await tester.pumpWidget(
            _wrapEmptyState(
              container: container,
              accent: accent,
              highContrast: accent == GrassBagAccent.graphite,
              disableAnimations: true,
              child: ChatEmptyState(
                keyboardOpen: true,
                keyboardProgress: 1.0,
                availableHeight: 260,
                onSuggestionTap: (_) {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text('静候此刻，想从哪里开始？'), findsOneWidget);
          expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
        }
      },
    );
  });

  testWidgets('capture 2x home shell screenshots when GB_HOME_SHOT_PHASE is set',
      (tester) async {
    final phase = Platform.environment['GB_HOME_SHOT_PHASE'] ?? '';
    if (phase.isEmpty) return;
    final outDir =
        Platform.environment['GB_HOME_SHOT_DIR'] ?? '/tmp/home_redesign_2x';
    final captureTemp = Platform.environment['GB_HOME_SHOT_TEMP'] == '1';

    await tester.runAsync(_loadRealChineseFonts);

    // Real iPhone 16 Pro / 15 Pro logical viewport (393x852) at 2x DPR
    tester.view.physicalSize = const Size(393 * 2, 852 * 2);
    tester.view.devicePixelRatio = 2.0;
    tester.view.viewPadding = const FakeViewPadding(top: 59 * 2, bottom: 34 * 2);
    tester.view.padding = const FakeViewPadding(top: 59 * 2, bottom: 34 * 2);
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedHomeState(
        container.read(appProvider),
        isTemporaryChat: captureTemp,
      );

      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
      final baseTheme = tokens.toMaterialTheme();
      final theme = baseTheme.copyWith(
        textTheme: baseTheme.textTheme.apply(fontFamily: 'Hiragino Sans GB'),
        primaryTextTheme:
            baseTheme.primaryTextTheme.apply(fontFamily: 'Hiragino Sans GB'),
      );

      final key = GlobalKey();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: theme,
            home: RepaintBoundary(
              key: key,
              child: const GrassBagShell(),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 120));
      ctrl.state = _seedHomeState(
        container.read(appProvider),
        isTemporaryChat: captureTemp,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 620));
      expect(tester.takeException(), isNull);

      await _saveRepaintPng(
        tester,
        key,
        '$outDir/${phase}_${mode}_2x.png',
        pixelRatio: 2.0,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(milliseconds: 200));
    }
  });
}
