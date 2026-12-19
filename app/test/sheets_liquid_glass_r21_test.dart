import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/detail/checkpoint_diff_sheet.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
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

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('.AppleSystemUIFont', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('CupertinoSystemText', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('CupertinoSystemDisplay', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);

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
              if (File(candidate).existsSync()) {
                cupertinoTtf = candidate;
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
  }
}

const _sampleCheckpoint = CheckpointSummary(
  id: 'ckpt-r21-b2-001',
  label: '液态玻璃精修前快照',
  branch: 'style/r21-b2-sheets-liquid-glass',
  createdAtMs: 1734598800000,
  treeSha: '9f4a21c8b3e0',
);

const _sampleDiffMain = '''diff --git a/app/lib/ui/common/grassbag_sheets.dart b/app/lib/ui/common/grassbag_sheets.dart
index 1a2b3c4..5d6e7f8 100644
--- a/app/lib/ui/common/grassbag_sheets.dart
+++ b/app/lib/ui/common/grassbag_sheets.dart
@@ -408,14 +408,8 @@
-  gradient: LinearGradient(
-    begin: Alignment.topLeft,
-    end: Alignment.bottomRight,
-    colors: [toneColor.withValues(alpha: 0.34), toneColor.withValues(alpha: 0.16)],
-  ),
+  color: toneColor.withValues(alpha: t.isDark ? 0.18 : 0.12),
   shape: BoxShape.circle,
''';

const _sampleDiffSecondary = '''diff --git a/app/lib/ui/detail/checkpoint_diff_sheet.dart b/app/lib/ui/detail/checkpoint_diff_sheet.dart
index 7a8b9c0..2d3e4f5 100644
--- a/app/lib/ui/detail/checkpoint_diff_sheet.dart
+++ b/app/lib/ui/detail/checkpoint_diff_sheet.dart
@@ -953,7 +953,7 @@
-  color: t.isDark ? const Color(0xFF13161C) : t.cardSolid,
+  color: t.cardSolid,
@@ -972,18 +972,6 @@
-  BoxShadow(color: Color(0x4A030508), blurRadius: 32, offset: Offset(0, 12)),
+  // Reuse GrassBagGlass externalized neutral floating shadow directly
''';

WorkspaceCheckpointDiffResult _sampleDiffResult() {
  final files = <WorkspaceCheckpointDiffFile>[
    const WorkspaceCheckpointDiffFile(
      path: 'app/lib/ui/common/grassbag_sheets.dart',
      status: 'modified',
      additions: 1,
      deletions: 5,
      diff: _sampleDiffMain,
    ),
    const WorkspaceCheckpointDiffFile(
      path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
      status: 'modified',
      additions: 2,
      deletions: 2,
      diff: _sampleDiffSecondary,
    ),
  ];
  return WorkspaceCheckpointDiffResult(
    checkpointId: _sampleCheckpoint.id,
    files: files,
    diff: '$_sampleDiffMain\n$_sampleDiffSecondary',
    totalAdditions: 3,
    totalDeletions: 7,
    checkpoint: const {
      'id': 'ckpt-r21-b2-001',
      'label': '液态玻璃精修前快照',
      'branch': 'style/r21-b2-sheets-liquid-glass',
    },
  );
}

Capabilities _buildCapabilities() {
  return Capabilities.fromJson({
    'v': 1,
    'bootId': 'boot-r21-b2',
    'capabilities': {
      'checkpointDiff': true,
      'checkpointPartialRestore': true,
    },
    'domains': {
      'files': {
        'ok': true,
        'features': [
          'browse',
          'changes',
          'gitOps',
          'checkpoints',
          'checkpointDiff',
          'checkpointPartialRestore',
        ],
      },
    },
  });
}

GrassBagController _seedController(
  ProviderContainer container, {
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
}) {
  final ctrl = container.read(appProvider.notifier);
  const session = ChatSessionItem(
    id: 'sess-r21-b2',
    title: 'iOS 27 液态玻璃精修',
    group: '今天',
    cwd: '/Users/dev/projects/grassbag',
  );
  final host = ctrl.state.localHost.copyWith(
    online: true,
    bridged: true,
    directMode: false,
  );
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    connectionPhase: ConnectionPhase.connected,
    glassTier: tier,
    hosts: [host],
    sessions: const [session],
    activeSessionId: session.id,
    activeWorkspace: '/Users/dev/projects/grassbag',
    liveCapabilities: _buildCapabilities(),
    contextPct: 68,
    contextUsedK: 136,
    contextMaxK: 200,
    sessionTelemetry: const SessionTelemetry(
      uncachedInputTokens: 48200,
      outputTokens: 6400,
      cacheReadTokens: 81400,
      contextWindow: 200000,
      systemTokens: 18000,
      toolsTokens: 32000,
      messageTokens: 86000,
      turnsCount: 9,
      stepsCount: 24,
    ),
  );
  return ctrl;
}

/// Rich active chat/workspace content rendered behind translucent glass sheets and toasts
/// so optical refraction, blur, and bleed-through are genuinely visible (never a blank wall).
class _ActiveWorkspaceBackdrop extends StatelessWidget {
  const _ActiveWorkspaceBackdrop({required this.tokens});

  final GrassBagTokens tokens;

  @override
  Widget build(BuildContext context) {
    final isDark = tokens.isDark;
    final bgTop = isDark ? const Color(0xFF0C1018) : const Color(0xFFEEF3FA);
    final bgMid = isDark ? const Color(0xFF121826) : const Color(0xFFF6F8FC);
    final bgBot = isDark ? const Color(0xFF0E131D) : const Color(0xFFE5EEF8);
    final cardBg = isDark
        ? Colors.white.withValues(alpha: 0.07)
        : Colors.white.withValues(alpha: 0.86);
    final userBg = isDark
        ? const Color(0xFF0D9488).withValues(alpha: 0.34)
        : const Color(0xFF0D9488).withValues(alpha: 0.16);
    final codeBg = isDark ? const Color(0xFF151C2B) : const Color(0xFF1E293B);

    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [bgTop, bgMid, bgBot],
            ),
          ),
        ),
        Positioned(
          top: -36,
          right: -28,
          child: Container(
            width: 240,
            height: 240,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFF0EA5E9).withValues(alpha: isDark ? 0.30 : 0.28),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          top: 240,
          left: -60,
          child: Container(
            width: 260,
            height: 260,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFF10B981).withValues(alpha: isDark ? 0.24 : 0.24),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 40,
          right: -40,
          child: Container(
            width: 250,
            height: 250,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFFF59E0B).withValues(alpha: isDark ? 0.20 : 0.20),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 18, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Simulated active conversation header strip
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: const Color(0xFF0D9488).withValues(alpha: isDark ? 0.38 : 0.20),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      CupertinoIcons.sparkles,
                      size: 16,
                      color: tokens.primary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'GrassBag Patrol · 液态玻璃精修工作台',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                        color: tokens.text,
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xFF10B981).withValues(alpha: isDark ? 0.24 : 0.16),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      '在线 · R21',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF10B981),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              // Active user bubble
              Align(
                alignment: Alignment.centerRight,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 280),
                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
                  decoration: BoxDecoration(
                    color: userBg,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    '请清除 GrassBagSheets 与 CheckpointDiffSheet 中的 45° 斜向渐变、冗余黑影和硬边框。',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: tokens.text,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              // Active assistant reply card + colorful status chips
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _TagChip(label: 'iOS 27 Glass', color: const Color(0xFF0EA5E9)),
                        _TagChip(label: 'Zero 45° Sheen', color: const Color(0xFF10B981)),
                        _TagChip(label: 'Diff +3 / -7', color: const Color(0xFFF59E0B)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '已定位 3 处对角 LinearGradient、3 处槽位描边以及 CheckpointDiffSheet 外层脏阴影：',
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.42,
                        color: tokens.text2,
                      ),
                    ),
                    const SizedBox(height: 9),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(11),
                      decoration: BoxDecoration(
                        color: codeBg,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Text(
                        'const Color(0xFF10B981) // pure soft fill\n'
                        'shape: RoundedSuperellipseBorder(r: 12)\n'
                        'color: t.cardSolid // semantic fallback\n'
                        '// externalized neutral drop shadow',
                        style: TextStyle(
                          fontFamily: 'SF Mono',
                          fontSize: 10.5,
                          height: 1.48,
                          color: Color(0xFF93C5FD),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              // Rich colored metric tiles near bottom for glass sheet bleed-through
              Row(
                children: [
                  Expanded(
                    child: _MetricCard(
                      label: '上下文占用',
                      value: '68%',
                      color: const Color(0xFF6366F1),
                      isDark: isDark,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _MetricCard(
                      label: '变更文件',
                      value: '2 个',
                      color: const Color(0xFFEC4899),
                      isDark: isDark,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _MetricCard(
                      label: '渲染档位',
                      value: 'Liquid',
                      color: const Color(0xFF14B8A6),
                      isDark: isDark,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  const _MetricCard({
    required this.label,
    required this.value,
    required this.color,
    required this.isDark,
  });

  final String label;
  final String value;
  final Color color;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.24 : 0.15),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              color: isDark ? Colors.white70 : Colors.black54,
            ),
          ),
          const SizedBox(height: 3),
          Text(
            value,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

Widget _buildHarness({
  required ProviderContainer container,
  required Brightness brightness,
  required Widget child,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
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

  Widget home = GrassBagGlassPage(
    child: Stack(
      fit: StackFit.expand,
      children: [
        _ActiveWorkspaceBackdrop(tokens: tokens),
        SafeArea(child: child),
      ],
    ),
  );

  Widget app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (context, inner) {
      final mq = MediaQuery.of(context);
      Widget body = MediaQuery(
        data: mq.copyWith(highContrast: highContrast),
        child: GrassBagGlassTierScope(
          tier: tier,
          child: GlassAccessibilityScope(
            reduceTransparency: reduceTransparency,
            child: GrassBagGlobalToastHost(
              child: inner ?? const SizedBox.shrink(),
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
    home: Scaffold(
      backgroundColor: brightness == Brightness.dark
          ? const Color(0xFF0C1018)
          : const Color(0xFFEEF3FA),
      body: home,
    ),
  );

  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }

  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: app,
    ),
  );
}

bool _isDiagonalGradient(Decoration? decoration) {
  Gradient? g;
  if (decoration is BoxDecoration) g = decoration.gradient;
  if (decoration is ShapeDecoration) g = decoration.gradient;
  if (g is! LinearGradient) return false;
  final b = g.begin;
  final e = g.end;
  final isTopLeftToBottomRight =
      b == Alignment.topLeft && e == Alignment.bottomRight;
  final isTopRightToBottomLeft =
      b == Alignment.topRight && e == Alignment.bottomLeft;
  final isBottomLeftToTopRight =
      b == Alignment.bottomLeft && e == Alignment.topRight;
  final isBottomRightToTopLeft =
      b == Alignment.bottomRight && e == Alignment.topLeft;
  return isTopLeftToBottomRight ||
      isTopRightToBottomLeft ||
      isBottomLeftToTopRight ||
      isBottomRightToTopLeft;
}

Future<void> _savePng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String path,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final file = File(path);
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    GrassBagStorage.instance.resetCacheForTest();
  });

  testWidgets('Toast 图标徽章无 45° 对角渐变并保持干净纯色柔和底', (tester) async {
    tester.view.physicalSize = const Size(420, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = _seedController(container);

      await tester.pumpWidget(
        _buildHarness(
          container: container,
          brightness: brightness,
          child: const SizedBox.shrink(),
        ),
      );
      await tester.pump();
      ctrl.showToast('已切换到液态玻璃模式', tone: ToastTone.ok);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      final toastSemantics = find.byKey(const ValueKey('toast-host-semantics'));
      expect(toastSemantics, findsOneWidget);

      final containers = find.descendant(
        of: toastSemantics,
        matching: find.byType(Container),
      );
      for (final el in containers.evaluate()) {
        final w = el.widget as Container;
        expect(
          _isDiagonalGradient(w.decoration),
          isFalse,
          reason: 'Toast 图标徽章在 $brightness 下不得使用 45° 对角渐变',
        );
      }

      ctrl.dismissToast();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('权限弹窗选项行无 45° 对角渐变 (iOS/macOS & Android)', (tester) async {
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final platform in [TargetPlatform.iOS, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      try {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          _seedController(container);

          final openKey = ValueKey('open-perm-${platform.name}-${brightness.name}');
          await tester.pumpWidget(
            _buildHarness(
              container: container,
              brightness: brightness,
              child: Consumer(
                builder: (ctx, ref, _) => Center(
                  child: CupertinoButton(
                    key: openKey,
                    onPressed: () => showPermissionSheet(ctx, ref),
                    child: const Text('打开权限'),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(openKey));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 450));

          final animatedBoxes = find.byType(AnimatedContainer);
          expect(animatedBoxes, findsWidgets);
          for (final el in animatedBoxes.evaluate()) {
            final w = el.widget as AnimatedContainer;
            expect(
              _isDiagonalGradient(w.decoration),
              isFalse,
              reason: '$platform / $brightness 权限选项行不得使用 45° 对角渐变',
            );
          }
          expect(tester.takeException(), isNull);
          Navigator.of(tester.element(find.byKey(openKey))).pop();
          await tester.pumpAndSettle();
        }
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('上下文分布槽无冗余硬边框', (tester) async {
    tester.view.physicalSize = const Size(420, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      _seedController(container);

      final openKey = ValueKey('open-ctx-${brightness.name}');
      await tester.pumpWidget(
        _buildHarness(
          container: container,
          brightness: brightness,
          child: Consumer(
            builder: (ctx, ref, _) => Center(
              child: CupertinoButton(
                key: openKey,
                onPressed: () => showContextSheet(ctx, ref),
                child: const Text('打开上下文'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(openKey));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      final breakdownContainers = find.byWidgetPredicate((w) {
        if (w is! Container) return false;
        final c = w.constraints;
        if (c == null || c.minHeight != 10.0 || c.maxHeight != 10.0) return false;
        final d = w.decoration;
        return d is BoxDecoration && d.borderRadius == BorderRadius.circular(999);
      });
      expect(breakdownContainers, findsOneWidget);
      final trough = tester.widget<Container>(breakdownContainers);
      final dec = trough.decoration as BoxDecoration;
      expect(dec.border, isNull, reason: '上下文分布槽应采用无框柔色语言');
      expect(tester.takeException(), isNull);
      Navigator.of(tester.element(find.byKey(openKey))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('CheckpointDiffSheet 三档降级态无厚重黑影与硬编码暗底色', (tester) async {
    final cases = <({
      String name,
      GrassBagGlassTier tier,
      Brightness brightness,
      bool highContrast,
      bool reduceTransparency,
      Size size,
    })>[
      (
        name: 'liquid-dark-phone',
        tier: GrassBagGlassTier.liquid,
        brightness: Brightness.dark,
        highContrast: false,
        reduceTransparency: false,
        size: const Size(390, 844),
      ),
      (
        name: 'frosted-light-phone',
        tier: GrassBagGlassTier.frosted,
        brightness: Brightness.light,
        highContrast: false,
        reduceTransparency: false,
        size: const Size(390, 844),
      ),
      (
        name: 'solid-dark-phone',
        tier: GrassBagGlassTier.solid,
        brightness: Brightness.dark,
        highContrast: false,
        reduceTransparency: false,
        size: const Size(390, 844),
      ),
      (
        name: 'solid-light-ipad',
        tier: GrassBagGlassTier.solid,
        brightness: Brightness.light,
        highContrast: true,
        reduceTransparency: true,
        size: const Size(1024, 768),
      ),
      (
        name: 'liquid-dark-ipad',
        tier: GrassBagGlassTier.liquid,
        brightness: Brightness.dark,
        highContrast: false,
        reduceTransparency: false,
        size: const Size(1024, 768),
      ),
    ];

    for (final tc in cases) {
      tester.view.physicalSize = tc.size;
      tester.view.devicePixelRatio = 1.0;
      final container = ProviderContainer();
      addTearDown(container.dispose);
      _seedController(container, tier: tc.tier);
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, tc.brightness);

      await tester.pumpWidget(
        _buildHarness(
          container: container,
          brightness: tc.brightness,
          tier: tc.tier,
          highContrast: tc.highContrast,
          reduceTransparency: tc.reduceTransparency,
          child: Align(
            alignment: Alignment.center,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: tc.size.width > 700 ? 780 : 362,
                  maxHeight: 560,
                ),
                child: CheckpointDiffSheet(
                  checkpoint: _sampleCheckpoint,
                  initialDiff: _sampleDiffResult(),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final surfaceFinder =
          find.byKey(const ValueKey('checkpoint-diff-sheet-surface'));
      expect(surfaceFinder, findsOneWidget, reason: '${tc.name} 应渲染主弹窗表面');
      final surfaceWidget = tester.widget(surfaceFinder);

      if (tc.tier == GrassBagGlassTier.solid ||
          tc.highContrast ||
          tc.reduceTransparency) {
        expect(surfaceWidget, isA<DecoratedBox>());
        final dec = (surfaceWidget as DecoratedBox).decoration as ShapeDecoration;
        expect(
          dec.color,
          equals(tokens.cardSolid),
          reason: '${tc.name} Solid 降级态应复用 t.cardSolid 主题令牌',
        );
        expect(
          dec.color,
          isNot(equals(const Color(0xFF13161C))),
          reason: '${tc.name} 不得硬编码 Color(0xFF13161C)',
        );
      } else {
        expect(surfaceWidget, isA<GrassBagGlass>());
        final outerBoxes = find.ancestor(
          of: surfaceFinder,
          matching: find.byType(DecoratedBox),
        );
        for (final el in outerBoxes.evaluate()) {
          final box = el.widget as DecoratedBox;
          final d = box.decoration;
          if (d is ShapeDecoration && d.shadows != null) {
            for (final s in d.shadows!) {
              expect(
                s.color,
                isNot(equals(const Color(0x4A030508))),
                reason: '${tc.name} 不得保留冗余厚重 Color(0x4A030508) 外层阴影',
              );
            }
          }
        }
      }
      expect(tester.takeException(), isNull);
    }
    tester.view.reset();
  });

  testWidgets('capture real liquid glass panels for before/after comparison',
      (tester) async {
    final captureDir = Platform.environment['GB_R21_B2_CAPTURE_DIR']?.trim() ?? '';
    final phase = Platform.environment['GB_R21_B2_PHASE']?.trim() ?? 'after';
    if (captureDir.isEmpty) return;

    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(420, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      debugPrint('[r21-cap] start $mode toast');

      // 1) Floating Toast over active chat workspace
      {
        final key = GlobalKey();
        final container = ProviderContainer();
        final ctrl = _seedController(container);
        await tester.pumpWidget(
          _buildHarness(
            container: container,
            brightness: brightness,
            boundaryKey: key,
            useRealFonts: true,
            child: const SizedBox.shrink(),
          ),
        );
        await tester.pump();
        ctrl.showToast('已应用 iOS 27 清透液态玻璃精修', tone: ToastTone.ok);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await _savePng(tester, key, '$captureDir/$phase-toast-$mode.png');
        debugPrint('[r21-cap] saved $mode toast');
        container.dispose();
      }

      // 2) Permission sheet (_SheetOptionRow) over active chat workspace
      {
        final key = GlobalKey();
        final container = ProviderContainer();
        _seedController(container);
        await tester.pumpWidget(
          _buildHarness(
            container: container,
            brightness: brightness,
            boundaryKey: key,
            useRealFonts: true,
            child: Consumer(
              builder: (ctx, ref, _) => Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: CupertinoButton(
                    key: ValueKey('open-perm-cap-$mode'),
                    onPressed: () => showPermissionSheet(ctx, ref),
                    child: const Text(''),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(ValueKey('open-perm-cap-$mode')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 460));
        await _savePng(tester, key, '$captureDir/$phase-perm-$mode.png');
        debugPrint('[r21-cap] saved $mode perm');
        container.dispose();
      }

      // 3) Context breakdown sheet over active chat workspace
      {
        final key = GlobalKey();
        final container = ProviderContainer();
        _seedController(container);
        await tester.pumpWidget(
          _buildHarness(
            container: container,
            brightness: brightness,
            boundaryKey: key,
            useRealFonts: true,
            child: Consumer(
              builder: (ctx, ref, _) => Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.only(top: 16),
                  child: CupertinoButton(
                    key: ValueKey('open-ctx-cap-$mode'),
                    onPressed: () => showContextSheet(ctx, ref),
                    child: const Text(''),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.tap(find.byKey(ValueKey('open-ctx-cap-$mode')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 460));
        await _savePng(tester, key, '$captureDir/$phase-ctx-$mode.png');
        debugPrint('[r21-cap] saved $mode ctx');
        container.dispose();
      }

      // 4) CheckpointDiffSheet (Liquid) over active chat workspace
      {
        final key = GlobalKey();
        final container = ProviderContainer();
        _seedController(container);
        await tester.pumpWidget(
          _buildHarness(
            container: container,
            brightness: brightness,
            boundaryKey: key,
            useRealFonts: true,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 18, 12, 18),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 540),
                  child: CheckpointDiffSheet(
                    checkpoint: _sampleCheckpoint,
                    initialDiff: _sampleDiffResult(),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        await _savePng(tester, key, '$captureDir/$phase-diff-liquid-$mode.png');
        debugPrint('[r21-cap] saved $mode diff-liquid');
        container.dispose();
      }

      // 5) CheckpointDiffSheet (Solid fallback) over active chat workspace
      {
        final key = GlobalKey();
        final container = ProviderContainer();
        _seedController(container, tier: GrassBagGlassTier.solid);
        await tester.pumpWidget(
          _buildHarness(
            container: container,
            brightness: brightness,
            tier: GrassBagGlassTier.solid,
            boundaryKey: key,
            useRealFonts: true,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 18, 12, 18),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 540),
                  child: CheckpointDiffSheet(
                    checkpoint: _sampleCheckpoint,
                    initialDiff: _sampleDiffResult(),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        await _savePng(tester, key, '$captureDir/$phase-diff-solid-$mode.png');
        debugPrint('[r21-cap] saved $mode diff-solid');
        container.dispose();
      }
    }
  });
}
