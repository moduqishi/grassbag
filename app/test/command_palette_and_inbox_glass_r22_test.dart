import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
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
import 'package:grassbag/ui/command/command_palette_registry.dart';
import 'package:grassbag/ui/command/command_palette_sheet.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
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

CommandPaletteRegistry _sampleRegistry() {
  const caps = CommandPaletteCapabilities(isTemporaryChat: true);
  return CommandPaletteRegistry(
    items: CommandPaletteRegistry.buildDefaultItems(
      capabilities: caps,
      callbacks: const CommandPaletteCallbacks(),
      sessions: const [
        CommandPaletteSessionEntry(
          id: 'sess-r22-1',
          title: '液态玻璃模糊边缘裁剪与降级适配',
          workspaceName: 'grassbag / main',
          updatedAtMs: 1766060400000,
          isActive: true,
        ),
        CommandPaletteSessionEntry(
          id: 'sess-r22-2',
          title: '收件箱审批卡片微交互精修',
          workspaceName: 'grassbag / main',
          updatedAtMs: 1766056800000,
          isRunning: true,
        ),
      ],
      files: const [
        CommandPaletteFileEntry(
          path: 'app/lib/ui/command/command_palette_sheet.dart',
          name: 'command_palette_sheet.dart',
        ),
        CommandPaletteFileEntry(
          path: 'app/lib/ui/common/pending_inbox_sheet.dart',
          name: 'pending_inbox_sheet.dart',
        ),
      ],
      isApplePlatform: true,
    ),
  );
}

GrassBagController _seedInboxController(
  ProviderContainer container, {
  required GrassBagGlassTier tier,
}) {
  final ctrl = container.read(appProvider.notifier);
  final runtimeModuleWireKind = ctrl.state.kernel
      .wireKindForInteraction(InteractionKind.runtimeModuleApproval);
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
    hosts: [
      ctrl.state.localHost.copyWith(online: true, bridged: true),
    ],
    sessions: const [
      ChatSessionItem(id: 'sess-deploy', title: '发布流水线校验', group: '今天'),
      ChatSessionItem(id: 'sess-plugin', title: '日程同步插件', group: '今天'),
      ChatSessionItem(id: 'sess-ux', title: '视觉规范确认', group: '今天'),
    ],
    pendingInteractions: [
      const PendingInteraction(
        id: 'int-appr-bash',
        kind: 'approval',
        sessionId: 'sess-deploy',
        payload: {
          'toolName': 'bash',
          'command': 'flutter test test/command_palette_and_inbox_glass_r22_test.dart',
          'file_path': 'app/lib/ui/common/pending_inbox_sheet.dart',
        },
      ),
      PendingInteraction(
        id: 'int-appr-module',
        kind: runtimeModuleWireKind,
        sessionId: 'sess-plugin',
        payload: const {
          'pluginName': 'calendar-sync',
          'summary': '请求读取本地日历并同步今日提醒',
        },
      ),
      const PendingInteraction(
        id: 'int-q-theme',
        kind: 'user_questions',
        sessionId: 'sess-ux',
        payload: {
          'questions': [
            {'id': 'q1', 'question': '是否将默认收件箱切换为中性雾面液态玻璃？'},
          ],
        },
      ),
    ],
    jobs: const [
      BackgroundJobRecord(
        id: 'job-fail-1',
        command: 'flutter analyze --no-pub',
        cwd: '/workspace/grassbag',
        status: 'failed',
        startedAtLabel: '2 分钟前',
        outputLines: ['1 warning found'],
      ),
    ],
  );
  return ctrl;
}

/// Active colorful workspace backdrop so optical refraction, blur, and bleed-through
/// behind translucent glass sheets are genuinely visible during visual verification.
class _ActiveWorkspaceBackdrop extends StatelessWidget {
  const _ActiveWorkspaceBackdrop({required this.tokens});

  final GrassBagTokens tokens;

  @override
  Widget build(BuildContext context) {
    final isDark = tokens.isDark;
    final bgTop = isDark ? const Color(0xFF101319) : const Color(0xFFEEF3FA);
    final bgMid = isDark ? const Color(0xFF151A22) : const Color(0xFFF6F8FC);
    final bgBot = isDark ? const Color(0xFF11151D) : const Color(0xFFE4ECF6);
    final cardBg = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.white.withValues(alpha: 0.88);
    final userBg = isDark
        ? const Color(0xFF0D9488).withValues(alpha: 0.36)
        : const Color(0xFF0D9488).withValues(alpha: 0.18);
    final codeBg = isDark ? const Color(0xFF181E29) : const Color(0xFF1E293B);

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
          top: -30,
          right: -20,
          child: Container(
            width: 260,
            height: 260,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFF0EA5E9).withValues(alpha: isDark ? 0.42 : 0.36),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          top: 210,
          left: -50,
          child: Container(
            width: 290,
            height: 290,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFF10B981).withValues(alpha: isDark ? 0.34 : 0.30),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 80,
          right: -30,
          child: Container(
            width: 260,
            height: 260,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFFF59E0B).withValues(alpha: isDark ? 0.32 : 0.28),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Positioned(
          bottom: 260,
          left: 120,
          child: Container(
            width: 220,
            height: 220,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: [
                  const Color(0xFFEC4899).withValues(alpha: isDark ? 0.26 : 0.22),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 30,
                    height: 30,
                    decoration: BoxDecoration(
                      color: const Color(0xFF0D9488).withValues(alpha: isDark ? 0.42 : 0.22),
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
                      'GrassBag Patrol R22 · 液态玻璃工作台',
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
                      color: const Color(0xFF10B981).withValues(alpha: isDark ? 0.28 : 0.18),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: const Text(
                      '在线 · Liquid',
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF10B981),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Align(
                alignment: Alignment.centerRight,
                child: Container(
                  constraints: const BoxConstraints(maxWidth: 320),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: userBg,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Text(
                    '请精修命令面板与待处理收件箱：移除厚重暗影与蓝黑混底，收口嵌套顶光条。',
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.4,
                      color: tokens.text,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        _TagChip(label: 'iOS 27 Glass', color: Color(0xFF0EA5E9)),
                        _TagChip(label: 'Neutral Midnight', color: Color(0xFF10B981)),
                        _TagChip(label: 'Zero Heavy Shadow', color: Color(0xFFF59E0B)),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: codeBg,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Text(
                        'surfaceTint = Color.lerp(t.cardSolid, Colors.black, 0.22)\n'
                        'BackdropFilter(filter: ImageFilter.blur(tileMode: TileMode.clamp))\n'
                        'GrassBagFresnelGlassSurface(elevated: false, paintTopSheen: false)\n'
                        'solidShadow: BoxShadow(blurRadius: 18, offset: Offset(0, 6))',
                        style: TextStyle(
                          fontFamily: 'SF Mono',
                          fontSize: 10.5,
                          height: 1.5,
                          color: Color(0xFF93C5FD),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: _MetricCard(
                      label: '渲染档位',
                      value: 'Liquid',
                      color: const Color(0xFF0EA5E9),
                      isDark: isDark,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _MetricCard(
                      label: '背景模糊',
                      value: '26px',
                      color: const Color(0xFFEC4899),
                      isDark: isDark,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: _MetricCard(
                      label: '待处理项',
                      value: '4 项',
                      color: const Color(0xFFF59E0B),
                      isDark: isDark,
                    ),
                  ),
                ],
              ),
              const Spacer(),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 44,
                      decoration: BoxDecoration(
                        color: const Color(0xFF6366F1).withValues(alpha: isDark ? 0.34 : 0.22),
                        borderRadius: BorderRadius.circular(14),
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    width: 96,
                    height: 44,
                    decoration: BoxDecoration(
                      color: const Color(0xFF14B8A6).withValues(alpha: isDark ? 0.42 : 0.28),
                      borderRadius: BorderRadius.circular(14),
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
        color: color.withValues(alpha: 0.22),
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
        color: color.withValues(alpha: isDark ? 0.30 : 0.18),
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

Widget _wrapHarness({
  required Brightness brightness,
  required Widget child,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  ProviderContainer? container,
  GlobalKey? boundaryKey,
  bool useRealFonts = false,
  bool withBackdrop = true,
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

  Widget home = withBackdrop
      ? Stack(
          fit: StackFit.expand,
          children: [
            _ActiveWorkspaceBackdrop(tokens: tokens),
            child,
          ],
        )
      : child;

  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      key: ValueKey('r22-app-${brightness.name}-${tier.name}'),
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, inner) {
        Widget body = GrassBagGlassTierScope(
          tier: tier,
          child: GlassAccessibilityScope(
            reduceTransparency: false,
            child: inner ?? const SizedBox.shrink(),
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
            ? const Color(0xFF101319)
            : const Color(0xFFEEF3FA),
        body: home,
      ),
    ),
  );

  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  }
  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

class _InboxLauncher extends ConsumerStatefulWidget {
  const _InboxLauncher({super.key});

  @override
  ConsumerState<_InboxLauncher> createState() => _InboxLauncherState();
}

class _InboxLauncherState extends ConsumerState<_InboxLauncher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        showPendingInboxSheet(context, ref);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return _ActiveWorkspaceBackdrop(tokens: t);
  }
}

void _expectNoHeavyShadows(WidgetTester tester, Finder scope) {
  final decoratedBoxes = find.descendant(
    of: scope,
    matching: find.byType(DecoratedBox),
  );
  final candidates = <DecoratedBox>[
    for (final el in scope.evaluate())
      if (el.widget is DecoratedBox) el.widget as DecoratedBox,
    for (final el in decoratedBoxes.evaluate()) el.widget as DecoratedBox,
  ];
  for (final box in candidates) {
    final dec = box.decoration;
    final List<BoxShadow>? shadows;
    if (dec is BoxDecoration) {
      shadows = dec.boxShadow;
    } else if (dec is ShapeDecoration) {
      shadows = dec.shadows;
    } else {
      shadows = null;
    }
    if (shadows == null) continue;
    for (final s in shadows) {
      expect(
        s.blurRadius,
        lessThan(24.0),
        reason: '实时玻璃态禁止出现 blurRadius >= 24 的厚重暗影: $s',
      );
    }
  }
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

  final captureDir = Platform.environment['GB_R22_B1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_R22_B1_STAGE']?.trim() ?? '';
  final isBeforeCapture = captureStage == 'before';
  final useRealFonts = captureDir.isNotEmpty;

  setUp(() {
    SharedPreferences.setMockInitialValues(const {});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  test('源码不包含硬编码脏蓝黑 0xFF0C1524', () {
    if (isBeforeCapture) return;
    final cmdFile = File('lib/ui/command/command_palette_sheet.dart');
    final inboxFile = File('lib/ui/common/pending_inbox_sheet.dart');
    expect(cmdFile.existsSync(), isTrue);
    expect(inboxFile.existsSync(), isTrue);
    expect(
      cmdFile.readAsStringSync().toUpperCase().contains('0XFF0C1524'),
      isFalse,
      reason: 'command_palette_sheet.dart 不得包含硬编码 0xFF0C1524',
    );
    expect(
      inboxFile.readAsStringSync().toUpperCase().contains('0XFF0C1524'),
      isFalse,
      reason: 'pending_inbox_sheet.dart 不得包含硬编码 0xFF0C1524',
    );
  });

  testWidgets('命令面板：无厚重暗影、中性午夜雾面、6 处嵌套玻璃收口且三档正常渲染', (tester) async {
    if (useRealFonts) {
      await tester.runAsync(_loadRealFontsIfAvailable);
    }
    tester.view.physicalSize = const Size(720, 620);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final registry = _sampleRegistry();

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final captureKey =
            (captureDir.isNotEmpty && tier == GrassBagGlassTier.liquid)
                ? GlobalKey()
                : null;
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            boundaryKey: captureKey,
            useRealFonts: useRealFonts,
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(40, 44, 40, 32),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 640,
                    maxHeight: 500,
                  ),
                  child: CommandPalettePanel(
                    registry: registry,
                    capabilities: const CommandPaletteCapabilities(
                      isTemporaryChat: true,
                    ),
                    autofocus: false,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 320));
        expect(tester.takeException(), isNull);

        if (captureKey != null && captureDir.isNotEmpty) {
          final stage = captureStage.isEmpty ? 'after' : captureStage;
          await _savePng(
            tester,
            captureKey,
            '$captureDir/command_palette_${stage}_${brightness.name}.png',
          );
        }

        if (isBeforeCapture) continue;

        final panelFinder = find.byType(CommandPalettePanel);
        _expectNoHeavyShadows(tester, panelFinder);

        // Verify ALL GrassBagFresnelGlassSurface widgets (outer + nested) have
        // elevated == false and paintTopSheen == false.
        final glassSurfaces = find.descendant(
          of: panelFinder,
          matching: find.byType(GrassBagFresnelGlassSurface),
        );
        for (final el in glassSurfaces.evaluate()) {
          final surface = el.widget as GrassBagFresnelGlassSurface;
          expect(
            surface.paintTopSheen,
            isFalse,
            reason: 'CommandPalettePanel ($tier/$brightness) 所有玻璃面必须 paintTopSheen: false',
          );
          expect(
            surface.elevated,
            isFalse,
            reason: 'CommandPalettePanel ($tier/$brightness) 所有玻璃面必须 elevated: false',
          );
        }

        if (tier == GrassBagGlassTier.solid) {
          expect(find.byType(BackdropFilter), findsNothing);
          final solidBox = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('command-palette-solid-surface')),
          );
          final dec = solidBox.decoration as ShapeDecoration;
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          expect(dec.color, equals(tokens.cardSolid));
          expect(dec.shadows, isNotNull);
          expect(dec.shadows!.length, equals(1));
          expect(dec.shadows!.first.blurRadius, inInclusiveRange(16.0, 18.0));
          expect(dec.shadows!.first.spreadRadius, equals(0.0));
        } else {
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
          final glassSurface = tester.widget<GrassBagFresnelGlassSurface>(
            find.byKey(const ValueKey('command-palette-glass-surface')),
          );
          if (brightness == Brightness.dark) {
            expect(
              glassSurface.tintColor?.toARGB32(),
              isNot(equals(const Color(0xFF0C1524).toARGB32())),
            );
            final expectedBase = Color.lerp(
              GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).cardSolid,
              Colors.black,
              0.22,
            )!;
            expect(glassSurface.tintColor!.r, closeTo(expectedBase.r, 0.02));
            expect(glassSurface.tintColor!.g, closeTo(expectedBase.g, 0.02));
            expect(glassSurface.tintColor!.b, closeTo(expectedBase.b, 0.02));
          }
        }
      }
    }

    if (isBeforeCapture) return;

    // Also exercise compact close circle + empty state circle + clear filter pill
    tester.view.physicalSize = const Size(390, 620);
    await tester.pumpWidget(
      _wrapHarness(
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        child: CommandPalettePanel(
          registry: registry,
          capabilities: const CommandPaletteCapabilities(isTemporaryChat: true),
          initialQuery: 'zzz_no_match_zzz',
          autofocus: false,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('清空筛选'), findsOneWidget);
    final nestedSurfaces = find.descendant(
      of: find.byType(CommandPalettePanel),
      matching: find.byType(GrassBagFresnelGlassSurface),
    );
    expect(nestedSurfaces.evaluate().length, greaterThanOrEqualTo(4));
    for (final el in nestedSurfaces.evaluate()) {
      final surface = el.widget as GrassBagFresnelGlassSurface;
      expect(surface.paintTopSheen, isFalse);
      expect(surface.elevated, isFalse);
    }
  });

  testWidgets('待处理收件箱：无厚重暗影、中性午夜雾面且 solid 补齐轻接触影', (tester) async {
    if (useRealFonts) {
      await tester.runAsync(_loadRealFontsIfAvailable);
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        _seedInboxController(container, tier: tier);

        final launcherKey =
            ValueKey('inbox-launcher-${tier.name}-${brightness.name}');
        final captureKey =
            (captureDir.isNotEmpty && tier == GrassBagGlassTier.liquid)
                ? GlobalKey()
                : null;
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            container: container,
            boundaryKey: captureKey,
            useRealFonts: useRealFonts,
            withBackdrop: false,
            child: _InboxLauncher(key: launcherKey),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);
        expect(find.text('待处理收件箱'), findsOneWidget);

        if (captureKey != null && captureDir.isNotEmpty) {
          final stage = captureStage.isEmpty ? 'after' : captureStage;
          await _savePng(
            tester,
            captureKey,
            '$captureDir/pending_inbox_${stage}_${brightness.name}.png',
          );
        }

        if (isBeforeCapture) {
          Navigator.of(tester.element(find.byKey(launcherKey))).pop();
          await tester.pumpAndSettle();
          continue;
        }

        _expectNoHeavyShadows(
          tester,
          find.byType(Navigator),
        );

        if (tier == GrassBagGlassTier.solid) {
          expect(find.byType(BackdropFilter), findsNothing);
          final solidBox = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('inbox-sheet-solid-surface')),
          );
          final dec = solidBox.decoration as ShapeDecoration;
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          expect(dec.color, equals(tokens.cardSolid));
          expect(dec.shadows, isNotNull);
          expect(dec.shadows!.length, equals(1));
          expect(dec.shadows!.first.blurRadius, inInclusiveRange(16.0, 18.0));
          expect(dec.shadows!.first.spreadRadius, equals(0.0));
        } else {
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
          final glassSurface = tester.widget<GrassBagFresnelGlassSurface>(
            find.byKey(const ValueKey('inbox-sheet-glass-surface')),
          );
          expect(glassSurface.elevated, isFalse);
          expect(glassSurface.paintTopSheen, isFalse);
          expect(glassSurface.innerWell, isFalse);
          if (brightness == Brightness.dark) {
            final expectedBase = Color.lerp(
              GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).cardSolid,
              Colors.black,
              0.22,
            )!;
            expect(glassSurface.tintColor!.r, closeTo(expectedBase.r, 0.02));
            expect(glassSurface.tintColor!.g, closeTo(expectedBase.g, 0.02));
            expect(glassSurface.tintColor!.b, closeTo(expectedBase.b, 0.02));
          }
        }

        Navigator.of(tester.element(find.byKey(launcherKey))).pop();
        await tester.pumpAndSettle();
      }
    }
  });
}
