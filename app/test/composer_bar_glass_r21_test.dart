import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show Capabilities;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/composer_queue.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;
const List<String> _kFallbackFamilies = ['HiraginoSansGB', 'ArialUnicode'];

Future<void> _loadRealFontsIfPresent() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final file = File(path);
    if (!file.existsSync()) return;
    try {
      final bytes = await file.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {
      // Gracefully fall back on non-macOS CI hosts.
    }
  }

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle('ArialUnicode', '/System/Library/Fonts/Supplemental/Arial Unicode.ttf');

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
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle('packages/cupertino_icons/CupertinoIcons', ttf.path);
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

class _R21ComposerController extends GrassBagController {
  _R21ComposerController({
    required GrassBagGlassTier tier,
    required bool withQueue,
    bool isStreaming = false,
  }) {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      onboardingCompleted: true,
      activeSessionId: 'sess-r21-b1',
      activeWorkspace: '/workspace/grassbag',
      connectionPhase: ConnectionPhase.connected,
      glassTier: tier,
      isStreaming: isStreaming,
      hosts: [host],
      activeModelId: 'aurora-pro',
      modelShort: 'Aurora Pro',
      liveCapabilities: Capabilities.fromJson({
        'v': 1,
        'bootId': 'boot-r21-b1',
        'domains': {
          'chat': {
            'ok': true,
            'features': ['queue', 'steer', 'queue-next-v1'],
          },
        },
      }),
      slashCommands: const [
        SlashCommandItem(
          command: '/plan',
          title: '规划模式',
          desc: '先对齐步骤再执行代码修改',
        ),
        SlashCommandItem(
          command: '/compact',
          title: '压缩上下文',
          desc: '总结历史对话释放窗口',
        ),
        SlashCommandItem(
          command: '/review',
          title: '代码审查',
          desc: '检查当前分支 diff 与潜在风险',
        ),
        SlashCommandItem(
          command: '/skill:glass',
          title: '玻璃精修',
          desc: '应用 iOS 27 清透材质规范',
        ),
      ],
      workspaceFiles: const [
        WorkspaceFileNode(
          name: 'composer_bar.dart',
          path: 'app/lib/ui/chat/composer_bar.dart',
          isDir: false,
          subtitle: '14,112 lines',
        ),
        WorkspaceFileNode(
          name: 'composer_queue.dart',
          path: 'app/lib/ui/chat/composer_queue.dart',
          isDir: false,
          subtitle: '3,280 lines',
        ),
        WorkspaceFileNode(
          name: 'grassbag_glass.dart',
          path: 'app/lib/theme/grassbag_glass.dart',
          isDir: false,
          subtitle: '12,949 lines',
        ),
        WorkspaceFileNode(
          name: 'chat',
          path: 'app/lib/ui/chat/',
          isDir: true,
        ),
      ],
      queuedMessages: withQueue
          ? const [
              QueuedMessageItem(
                id: 'q-1',
                text: '帮我补齐亮暗双模式的 composer_bar_glass_r21_test 回归断言',
                mode: 'steer',
                serverAcked: true,
              ),
              QueuedMessageItem(
                id: 'q-2',
                text: '验证 Solid / Frosted / Liquid 三档无双描边与无重叠阴影',
                mode: 'queue',
                serverAcked: true,
              ),
            ]
          : const [],
    );
  }
}

/// Rich active chat backdrop rendered behind the translucent glass panels so
/// refraction, blur, and border/shadow cleanliness are genuinely visible.
class _ActiveChatBackdrop extends StatelessWidget {
  const _ActiveChatBackdrop({
    required this.tokens,
    required this.variant,
  });

  final GrassBagTokens tokens;
  final int variant;

  @override
  Widget build(BuildContext context) {
    final t = tokens;
    final isDark = t.isDark;
    final bgBase = isDark ? const Color(0xFF0B0E14) : const Color(0xFFF3F6FA);
    final codeBg = isDark ? const Color(0xFF141923) : const Color(0xFFE7EEF6);
    final bubbleUserBg = isDark ? const Color(0xFF16324A) : const Color(0xFFD6E9FF);
    final cardBg = isDark ? const Color(0xFF131822) : Colors.white;
    final accentA = isDark ? const Color(0xFF0A84FF) : const Color(0xFF007AFF);
    final accentB = isDark ? const Color(0xFF30D158) : const Color(0xFF28CD41);
    final accentC = isDark ? const Color(0xFFFF9F0A) : const Color(0xFFFF9500);

    return ColoredBox(
      color: bgBase,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Soft luminous ambient orbs behind message cards for realistic refraction
          Positioned(
            top: variant == 1 ? -30 : 12,
            left: variant == 2 ? 190 : -24,
            child: Container(
              width: 190,
              height: 190,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: accentA.withValues(alpha: isDark ? 0.22 : 0.16),
              ),
            ),
          ),
          Positioned(
            bottom: 36,
            right: variant == 0 ? 10 : 120,
            child: Container(
              width: 170,
              height: 170,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: accentB.withValues(alpha: isDark ? 0.16 : 0.14),
              ),
            ),
          ),
          Positioned(
            top: 90,
            right: variant == 2 ? -10 : 40,
            child: Container(
              width: 130,
              height: 130,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: accentC.withValues(alpha: isDark ? 0.14 : 0.12),
              ),
            ),
          ),
          // Authentic chat bubbles + code diff card passing under the floating glass
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Align(
                  alignment: Alignment.centerRight,
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 270),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: bubbleUserBg,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Text(
                      variant == 0
                          ? '输入 / 查看可用快捷指令，重点关注选中行的高光与边缘。'
                          : variant == 1
                              ? '用 @ 引用 composer_bar.dart，检查玻璃透光折射。'
                              : '运行队列时观察输入框发送钮和排队栏交界处的阴影。',
                      style: TextStyle(
                        fontSize: 12.2,
                        height: 1.35,
                        color: isDark ? const Color(0xFFEAF2FC) : const Color(0xFF0E2034),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: cardBg.withValues(alpha: isDark ? 0.90 : 0.92),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(CupertinoIcons.sparkles, size: 12, color: accentA),
                          const SizedBox(width: 5),
                          Text(
                            variant == 0
                                ? '斜杠指令补全 · Refraction Check'
                                : variant == 1
                                    ? '@文件引用列表 · Optical Backdrop'
                                    : 'ComposerQueue + Action Orb',
                            style: TextStyle(
                              fontSize: 11.2,
                              fontWeight: FontWeight.w600,
                              color: isDark ? const Color(0xFFD5E1EE) : const Color(0xFF1A2B3E),
                            ),
                          ),
                          const Spacer(),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                            decoration: BoxDecoration(
                              color: accentB.withValues(alpha: isDark ? 0.22 : 0.16),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'iOS 27 Glass',
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w600,
                                color: accentB,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                        decoration: BoxDecoration(
                          color: codeBg,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          variant == 0
                              ? 'shape: RoundedSuperellipseBorder(\n  borderRadius: BorderRadius.circular(13),\n);\n// pure color fill, zero diagonal sheen'
                              : variant == 1
                                  ? 'ref: app/lib/ui/chat/composer_bar.dart\nfilter: ImageFilter.blur(sigmaX: 14, clamp)\n// crisp content bleed through frost'
                                  : 'queued: 2 turns · mode: steer + queue\nactionOrb: primaryActive (zero colored halo)\nshadow: airy neutral contact lift',
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 9.8,
                            height: 1.4,
                            color: isDark ? const Color(0xFFB5C7DD) : const Color(0xFF28415C),
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '真实对话文字、代码块与环境光斑会持续穿底折射，用来直观检视清透玻璃雾化、边缘描边与投影叠加。',
                        style: TextStyle(
                          fontSize: 11.2,
                          height: 1.35,
                          color: isDark ? const Color(0xFF9EB0C5) : const Color(0xFF42566D),
                        ),
                      ),
                    ],
                  ),
                ),
                const Spacer(),
                Container(
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: cardBg.withValues(alpha: isDark ? 0.85 : 0.9),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(color: accentC, shape: BoxShape.circle),
                      ),
                      const SizedBox(width: 7),
                      Text(
                        'diff: composer_bar.dart (+24 / -48) · composer_queue.dart',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 9.5,
                          color: isDark ? const Color(0xFFC2D0E0) : const Color(0xFF33485E),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SnapshotBand extends StatelessWidget {
  const _SnapshotBand({
    required this.title,
    required this.tokens,
    required this.container,
    required this.controller,
    required this.focusNode,
    required this.height,
    required this.variant,
  });

  final String title;
  final GrassBagTokens tokens;
  final ProviderContainer container;
  final TextEditingController controller;
  final FocusNode focusNode;
  final double height;
  final int variant;

  @override
  Widget build(BuildContext context) {
    final t = tokens;
    return SizedBox(
      height: height,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            height: 28,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            alignment: Alignment.centerLeft,
            color: t.isDark ? const Color(0xFF141821) : const Color(0xFFE7EDF5),
            child: Text(
              title,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: t.isDark ? const Color(0xFFC7D3E3) : const Color(0xFF283B50),
              ),
            ),
          ),
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                _ActiveChatBackdrop(tokens: t, variant: variant),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                    child: UncontrolledProviderScope(
                      container: container,
                      child: ChatComposerDock(
                        controller: controller,
                        focusNode: focusNode,
                        immersiveBackdrop: true,
                        onOpenTerminal: () {},
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _exportPanelSnapshot({
  required WidgetTester tester,
  required Brightness brightness,
  required String outPath,
}) async {
  await tester.runAsync(_loadRealFontsIfPresent);
  final prevPlatform = debugDefaultTargetPlatformOverride;
  debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
  try {
    final boundaryKey = GlobalKey();
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final theme = tokens.toMaterialTheme().copyWith(
        textTheme: tokens.toMaterialTheme().textTheme.apply(
              fontFamilyFallback: _kFallbackFamilies,
            ),
      );

  final slashCtrl = _R21ComposerController(
    tier: GrassBagGlassTier.frosted,
    withQueue: false,
  );
  final slashContainer = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => slashCtrl)],
  );
  final slashText = TextEditingController(text: '/');
  final slashFocus = FocusNode();

  final atCtrl = _R21ComposerController(
    tier: GrassBagGlassTier.frosted,
    withQueue: false,
  );
  final atContainer = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => atCtrl)],
  );
  final atText = TextEditingController(text: '@');
  final atFocus = FocusNode();

  final queueCtrl = _R21ComposerController(
    tier: GrassBagGlassTier.frosted,
    withQueue: true,
    isStreaming: true,
  );
  final queueContainer = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => queueCtrl)],
  );
  final queueText = TextEditingController(text: '继续精修 Liquid Glass 细节');
  final queueFocus = FocusNode();

  addTearDown(() {
    slashText.dispose();
    slashFocus.dispose();
    slashContainer.dispose();
    atText.dispose();
    atFocus.dispose();
    atContainer.dispose();
    queueText.dispose();
    queueFocus.dispose();
    queueContainer.dispose();
  });

  tester.view.physicalSize = const Size(412, 1080);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = FakeViewPadding.zero;
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.view.resetViewPadding();
    tester.view.resetViewInsets();
  });

  await tester.pumpWidget(
    GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (_, child) => GlassAccessibilityScope(
          child: child ?? const SizedBox.shrink(),
        ),
        home: Scaffold(
          backgroundColor: tokens.isDark ? const Color(0xFF0A0D12) : const Color(0xFFEEF2F7),
          body: RepaintBoundary(
            key: boundaryKey,
            child: SizedBox(
              width: 412,
              height: 1080,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _SnapshotBand(
                    title: '1. 斜杠命令补全（Slash Popup · 选中行高光）',
                    tokens: tokens,
                    container: slashContainer,
                    controller: slashText,
                    focusNode: slashFocus,
                    height: 380,
                    variant: 0,
                  ),
                  _SnapshotBand(
                    title: '2. @文件引用补全（Mention Popup · 选中行高光）',
                    tokens: tokens,
                    container: atContainer,
                    controller: atText,
                    focusNode: atFocus,
                    height: 410,
                    variant: 1,
                  ),
                  _SnapshotBand(
                    title: '3. 排队停靠栏 + 主输入框 + 发送圆钮（Action Orb & 阴影）',
                    tokens: tokens,
                    container: queueContainer,
                    controller: queueText,
                    focusNode: queueFocus,
                    height: 290,
                    variant: 2,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );

  // Move caret to end so suggestion trigger detection runs reliably.
  slashText.selection = const TextSelection.collapsed(offset: 1);
  atText.selection = const TextSelection.collapsed(offset: 1);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.pump(const Duration(milliseconds: 250));

  await tester.runAsync(() async {
    final boundary = boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    expect(boundary, isNotNull);
    final image = await boundary!.toImage(pixelRatio: 2.0);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    expect(bytes, isNotNull);
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
  });
  await tester.pump(const Duration(seconds: 2));
  } finally {
    debugDefaultTargetPlatformOverride = prevPlatform;
  }
}

Widget _wrapSingleDock({
  required ProviderContainer container,
  required TextEditingController controller,
  required FocusNode focusNode,
  required Brightness brightness,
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
          backgroundColor: tokens.isDark ? const Color(0xFF0A0D12) : const Color(0xFFEEF2F7),
          body: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(12),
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
  );
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  final exportPrefix = Platform.environment['GB_R21_EXPORT_PREFIX'] ?? '';

  group('R21-B1 source-level Liquid Glass invariants', () {
    test('composer_bar removes 45° diagonal gradients, colored borders, and heavy/colored shadows', () {
      final src = File('lib/ui/chat/composer_bar.dart').readAsStringSync();

      // 1) Slash suggestion active row: borderless pure color fill, no LinearGradient
      final slashAnchor = src.indexOf('final isSkill = cmd.command.startsWith');
      expect(slashAnchor, greaterThan(0));
      final slashRow = src.substring(slashAnchor, slashAnchor + 3600);
      final slashAnimStart = slashRow.indexOf('child: AnimatedContainer(');
      expect(slashAnimStart, greaterThan(0));
      final slashPadStart = slashRow.indexOf('padding: const EdgeInsets.symmetric(', slashAnimStart);
      expect(slashPadStart, greaterThan(slashAnimStart));
      final slashDeco = slashRow.substring(slashAnimStart, slashPadStart);
      expect(slashDeco, isNot(contains('LinearGradient')));
      expect(slashDeco, isNot(contains('Alignment.topLeft')));
      expect(slashDeco, isNot(contains('BorderSide')));
      expect(slashDeco, contains('color: t.primary.withValues('));
      expect(slashDeco, contains('RoundedSuperellipseBorder'));

      // 2) @file mention active row: borderless pure color fill, no LinearGradient
      final mentionAnchor = src.indexOf('final rowWidget = MouseRegion(');
      expect(mentionAnchor, greaterThan(0));
      final mentionRow = src.substring(mentionAnchor, mentionAnchor + 2600);
      final mentionAnimStart = mentionRow.indexOf('child: AnimatedContainer(');
      expect(mentionAnimStart, greaterThan(0));
      final mentionPadStart = mentionRow.indexOf('padding: const EdgeInsets.only(', mentionAnimStart);
      expect(mentionPadStart, greaterThan(mentionAnimStart));
      final mentionDeco = mentionRow.substring(mentionAnimStart, mentionPadStart);
      expect(mentionDeco, isNot(contains('LinearGradient')));
      expect(mentionDeco, isNot(contains('Alignment.topLeft')));
      expect(mentionDeco, isNot(contains('BorderSide')));
      expect(mentionDeco, contains('color: t.primary.withValues('));
      expect(mentionDeco, contains('RoundedSuperellipseBorder'));

      // 3) Action Orb: zero colored t.primary glow shadow
      final orbAnchor = src.indexOf('Widget buildActionOrbVisual()');
      expect(orbAnchor, greaterThan(0));
      final orbEnd = src.indexOf('final canLongPress =', orbAnchor);
      expect(orbEnd, greaterThan(orbAnchor));
      final orbSrc = src.substring(orbAnchor, orbEnd);
      expect(orbSrc, isNot(contains('color: t.primary.withValues(\n')));
      expect(
        RegExp(r'BoxShadow\s*\([^)]*t\.primary', dotAll: true).hasMatch(orbSrc),
        isFalse,
      );
      expect(orbSrc, contains('t.isDark'));
      expect(orbSrc, contains('const <BoxShadow>[]'));
      expect(orbSrc, contains('Colors.black.withValues('));

      // 4) Live-frost composer pill outer shadow is lightened and neutral in dark mode
      final frostAnchor = src.indexOf('if (!useLiveFrost) return glassPill;');
      expect(frostAnchor, greaterThan(0));
      final frostSrc = src.substring(frostAnchor, frostAnchor + 1100);
      expect(frostSrc, isNot(contains('0x2C060B15')));
      expect(frostSrc, isNot(contains('0x140E2238')));
      expect(frostSrc, isNot(contains('blurRadius: 22')));
      expect(frostSrc, contains('0x18000000'));
      expect(frostSrc, contains('0x0D0E2238'));
      expect(frostSrc, contains('blurRadius: 14'));
    });

    test('composer_queue lightens outer shadow and stays shadow-free in dark mode', () {
      final src = File('lib/ui/chat/composer_queue.dart').readAsStringSync();
      final frameStart = src.indexOf('class _FloatingLiquidGlassFrame');
      expect(frameStart, greaterThan(0));
      final frameEnd = src.indexOf('class _InlineModeTrigger', frameStart);
      expect(frameEnd, greaterThan(frameStart));
      final frameSrc = src.substring(frameStart, frameEnd);

      expect(frameSrc, isNot(contains('0x0A0E1E32')));
      expect(frameSrc, isNot(contains('0x0B0E2238')));
      expect(frameSrc, isNot(contains('blurRadius: isPill ? 12 : 16')));
      expect(frameSrc, contains('0x070E1E32'));
      expect(frameSrc, contains('0x070E2238'));
      expect(frameSrc, contains('blurRadius: isPill ? 9 : 11'));
      expect(frameSrc, contains('if (!t.isDark)'));
    });
  });

  group('R21-B1 widget regression checks', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final modeName = brightness == Brightness.dark ? 'dark' : 'light';

      testWidgets('slash & @file active rows are borderless pure color fills ($modeName)', (tester) async {
        final prevPlatform = debugDefaultTargetPlatformOverride;
        debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
        try {
          tester.view.physicalSize = const Size(412, 844);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final ctrl = _R21ComposerController(
            tier: GrassBagGlassTier.frosted,
            withQueue: false,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final textCtrl = TextEditingController(text: '/');
          final focus = FocusNode();
          addTearDown(() {
            textCtrl.dispose();
            focus.dispose();
            container.dispose();
          });

          await tester.pumpWidget(
            _wrapSingleDock(
              container: container,
              controller: textCtrl,
              focusNode: focus,
              brightness: brightness,
            ),
          );
          textCtrl.selection = const TextSelection.collapsed(offset: 1);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final slashDecorations = tester
              .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
              .map((w) => w.decoration)
              .whereType<ShapeDecoration>()
              .where((d) => d.shape is RoundedSuperellipseBorder);
          for (final d in slashDecorations) {
            expect(d.gradient, isNull);
            expect((d.shape as RoundedSuperellipseBorder).side, BorderSide.none);
          }

          // Switch to @file mention popup and verify zero LinearGradient / BorderSide
          textCtrl.value = const TextEditingValue(
            text: '@',
            selection: TextSelection.collapsed(offset: 1),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final mentionDecorations = tester
              .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
              .map((w) => w.decoration)
              .whereType<ShapeDecoration>()
              .where((d) => d.shape is RoundedSuperellipseBorder);
          for (final d in mentionDecorations) {
            expect(d.gradient, isNull);
            expect((d.shape as RoundedSuperellipseBorder).side, BorderSide.none);
          }
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = prevPlatform;
        }
      });

      testWidgets('active Send Orb emits zero primary-colored glow shadow ($modeName)', (tester) async {
        tester.view.physicalSize = const Size(412, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final ctrl = _R21ComposerController(
          tier: GrassBagGlassTier.frosted,
          withQueue: false,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final textCtrl = TextEditingController(text: '发送测试消息');
        final focus = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focus.dispose();
          container.dispose();
        });

        await tester.pumpWidget(
          _wrapSingleDock(
            container: container,
            controller: textCtrl,
            focusNode: focus,
            brightness: brightness,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 260));

        final orb = find.byKey(const ValueKey('composer-action-btn'));
        expect(orb, findsOneWidget);
        final circles = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: orb, matching: find.byType(DecoratedBox)),
            )
            .map((d) => d.decoration)
            .whereType<ShapeDecoration>()
            .where((d) => d.shape is CircleBorder && d.color != null);

        expect(circles, isNotEmpty);
        for (final deco in circles) {
          final shadows = deco.shadows ?? const <BoxShadow>[];
          if (brightness == Brightness.dark) {
            expect(shadows, isEmpty);
          } else {
            for (final s in shadows) {
              expect(s.color.r, isNot(closeTo(tokens.primary.r, 0.05)));
              expect(s.color.a, lessThanOrEqualTo(0.10));
            }
          }
        }
      });

      for (final tier in GrassBagGlassTier.values) {
        testWidgets('composer + queue render cleanly on ${tier.name} ($modeName)', (tester) async {
          tester.view.physicalSize = const Size(412, 844);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final ctrl = _R21ComposerController(
            tier: tier,
            withQueue: true,
            isStreaming: true,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final textCtrl = TextEditingController(text: '队列态检查');
          final focus = FocusNode();
          addTearDown(() {
            textCtrl.dispose();
            focus.dispose();
            container.dispose();
          });

          await tester.pumpWidget(
            _wrapSingleDock(
              container: container,
              controller: textCtrl,
              focusNode: focus,
              brightness: brightness,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 260));

          expect(find.byKey(const ValueKey('composer-pill')), findsOneWidget);
          expect(find.byType(ComposerQueueDeck), findsOneWidget);
          if (tier == GrassBagGlassTier.solid) {
            expect(find.byType(BackdropFilter), findsNothing);
          }
          expect(tester.takeException(), isNull);
        });
      }
    }
  });

  testWidgets('Export R21-B1 light snapshot when GB_R21_EXPORT_PREFIX is set', (tester) async {
    if (exportPrefix.isEmpty) return;
    await _exportPanelSnapshot(
      tester: tester,
      brightness: Brightness.light,
      outPath: '$exportPrefix-light.png',
    );
  });

  testWidgets('Export R21-B1 dark snapshot when GB_R21_EXPORT_PREFIX is set', (tester) async {
    if (exportPrefix.isEmpty) return;
    await _exportPanelSnapshot(
      tester: tester,
      brightness: Brightness.dark,
      outPath: '$exportPrefix-dark.png',
    );
  });
}
