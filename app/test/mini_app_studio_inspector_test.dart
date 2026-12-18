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
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_app_inspector_pane.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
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
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('Menlo', [
    '/System/Library/Fonts/Menlo.ttc',
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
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

/// Delegating kernel wrapper overriding capabilities & descriptor for testing
/// `miniAppHotPreview` gating without touching concrete kernel adapters.
class _CustomCapabilityKernel implements AgentKernelPort {
  _CustomCapabilityKernel(
    this._delegate, {
    KernelCapabilities? capabilities,
    KernelRuntimeDescriptor? descriptor,
  })  : _capabilities = capabilities ?? _delegate.capabilities,
        _descriptor = descriptor ?? _delegate.descriptor;

  final AgentKernelPort _delegate;
  final KernelCapabilities _capabilities;
  final KernelRuntimeDescriptor _descriptor;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _capabilities;

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      _delegate.decodeRuntimeModuleApproval(
        interactionId: interactionId,
        wireKind: wireKind,
        payload: payload,
        sessionId: sessionId,
        subagentLabel: subagentLabel,
        defaultModuleName: defaultModuleName,
        defaultSummary: defaultSummary,
      );

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

ThemeData _buildTestTheme(Brightness brightness, {bool captureRealFonts = false}) {
  final base = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  if (!captureRealFonts) return base;
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
    ),
    primaryTextTheme: base.primaryTextTheme.apply(
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
    ),
  );
}

Widget _wrapTestApp(
  Widget child, {
  required ProviderContainer container,
  required Brightness brightness,
  GlobalKey? boundaryKey,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
}) {
  final captureRealFonts = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  Widget app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _buildTestTheme(brightness, captureRealFonts: captureRealFonts),
    builder: (ctx, inner) {
      Widget body = GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          child: GrassBagGlobalToastHost(child: inner ?? const SizedBox.shrink()),
        ),
      );
      if (captureRealFonts) {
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
    home: child,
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

void _configureViewport(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = const FakeViewPadding(top: 16, bottom: 16),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = padding;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

List<MiniAppInspectorNode> _sampleVNodeTree() {
  return const <MiniAppInspectorNode>[
    MiniAppInspectorNode(
      id: '0',
      tag: 'NavigationStack',
      summary: '专注仪表盘',
      props: <String, Object?>{
        'navigationTitle': '专注仪表盘',
        'toolbarDisplayMode': 'inline',
      },
      depth: 0,
      children: <MiniAppInspectorNode>[
        MiniAppInspectorNode(
          id: '0/0',
          tag: 'List',
          summary: '概览分区',
          props: <String, Object?>{'insetGrouped': true, 'spacing': 12},
          depth: 1,
          children: <MiniAppInspectorNode>[
            MiniAppInspectorNode(
              id: '0/0/0',
              tag: 'HeroCard',
              summary: '今日深度专注',
              props: <String, Object?>{
                'title': '今日深度专注',
                'subtitle': '已连续打卡 7 天',
                'badge': 'LIVE',
                'accent': 'teal',
              },
              depth: 2,
            ),
            MiniAppInspectorNode(
              id: '0/0/1',
              tag: 'MetricGrid',
              summary: '2 列指标网格',
              props: <String, Object?>{'columns': 2, 'spacing': 10},
              depth: 2,
              children: <MiniAppInspectorNode>[
                MiniAppInspectorNode(
                  id: '0/0/1/0',
                  tag: 'MetricCard',
                  summary: '完成任务 · 12',
                  props: <String, Object?>{
                    'label': '完成任务',
                    'value': '12',
                    'delta': '+25%',
                    'tone': 'ok',
                  },
                  depth: 3,
                ),
                MiniAppInspectorNode(
                  id: '0/0/1/1',
                  tag: 'MetricCard',
                  summary: '专注时长 · 3.5h',
                  props: <String, Object?>{
                    'label': '专注时长',
                    'value': '3.5h',
                    'tone': 'accent',
                  },
                  depth: 3,
                ),
              ],
            ),
            MiniAppInspectorNode(
              id: '0/0/2',
              tag: 'Button',
              summary: '记录一次完成',
              props: <String, Object?>{
                'title': '记录一次完成',
                'systemImage': 'sparkles',
                'action': '<Function>',
              },
              isInteractive: true,
              depth: 2,
            ),
          ],
        ),
      ],
    ),
  ];
}

const String _samplePreviewScript = '''
import { NavigationStack, VStack, HeroCard, MetricGrid, MetricCard, Text, Button, Storage } from "scripting";
export default function App() {
  const hits = (Storage.get("demo_count") ?? 12);
  Storage.set("demo_count", hits);
  console.warn("预览提示：检测到未缓存的远程图标");
  return (
    <NavigationStack navigationTitle="专注仪表盘">
      <VStack spacing={12}>
        <HeroCard title="今日深度专注" subtitle="已连续打卡 7 天" badge="LIVE" accent="teal" />
        <MetricGrid columns={2}>
          <MetricCard label="完成任务" value={"" + hits} delta="+25%" tone="ok" />
          <MetricCard label="专注时长" value="3.5h" tone="accent" />
        </MetricGrid>
        <Text>{"当前计数：" + hits}</Text>
        <Button title="记录一次完成" systemImage="sparkles" action={() => {}} />
      </VStack>
    </NavigationStack>
  );
}
''';

GbMiniAppPackage _createSampleStudioPackage() {
  final base = createBlankScriptingTemplate();
  return base.copyWith(
    id: 'm3b-focus-dashboard',
    name: '专注仪表盘',
    subtitle: '实时热预览与状态检查示例',
    files: <String, String>{
      'index.tsx': _samplePreviewScript,
      'script.json': '{"name":"专注仪表盘","icon":"sparkles","color":"teal"}',
    },
  );
}

Widget _buildComparisonCanvas({
  required GlobalKey boundaryKey,
  required Brightness brightness,
  required String title,
  required String subtitle,
  required Size paneSize,
  required String leftLabel,
  required String rightLabel,
  required Widget leftPane,
  required Widget rightPane,
  bool leftIsPositive = false,
  bool rightIsPositive = true,
  Brightness? leftBrightness,
  Brightness? rightBrightness,
}) {
  final isDark = brightness == Brightness.dark;
  final canvasBg = isDark ? const Color(0xFF0A0E14) : const Color(0xFFF2F5FA);
  final titleColor = isDark ? const Color(0xFFF2F6FC) : const Color(0xFF0E1B2B);
  final subtitleColor = isDark ? const Color(0xFF8E9BB0) : const Color(0xFF5A6B82);
  final frameBorder = isDark
      ? Colors.white.withValues(alpha: 0.12)
      : const Color(0x220E1E32);

  Widget buildHeaderPill(String text, {required bool positive}) {
    final accent = positive
        ? (isDark ? const Color(0xFF38D49D) : const Color(0xFF0E8F64))
        : (isDark ? const Color(0xFFE58A6E) : const Color(0xFFB85432));
    return Container(
      width: paneSize.width,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: isDark ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: accent.withValues(alpha: isDark ? 0.42 : 0.28),
          width: 0.75,
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.1,
          color: accent,
        ),
      ),
    );
  }

  Widget wrapPane(Widget pane, Brightness paneBrightness) {
    return Container(
      width: paneSize.width,
      height: paneSize.height,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: frameBorder, width: 1.0),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(21),
        child: Theme(
          data: _buildTestTheme(paneBrightness, captureRealFonts: true),
          child: MediaQuery(
            data: MediaQueryData(
              size: paneSize,
              devicePixelRatio: 2.0,
              padding: const EdgeInsets.only(top: 14, bottom: 14),
              viewPadding: const EdgeInsets.only(top: 14, bottom: 14),
            ),
            child: pane,
          ),
        ),
      ),
    );
  }

  return RepaintBoundary(
    key: boundaryKey,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: _buildTestTheme(brightness, captureRealFonts: true),
      builder: (ctx, child) => GrassBagGlassTierScope(
        tier: GrassBagGlassTier.frosted,
        child: GlassAccessibilityScope(
          child: DefaultTextStyle.merge(
            style: const TextStyle(
              fontFamily: 'HiraginoSansGB',
              fontFamilyFallback: ['SFPro', 'ArialUnicode'],
            ),
            child: child ?? const SizedBox.shrink(),
          ),
        ),
      ),
      home: Scaffold(
        backgroundColor: canvasBg,
        body: Padding(
          padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: titleColor,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: TextStyle(fontSize: 12.5, color: subtitleColor),
              ),
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Column(
                    children: [
                      buildHeaderPill(leftLabel, positive: leftIsPositive),
                      const SizedBox(height: 10),
                      wrapPane(leftPane, leftBrightness ?? brightness),
                    ],
                  ),
                  const SizedBox(width: 20),
                  Column(
                    children: [
                      buildHeaderPill(rightLabel, positive: rightIsPositive),
                      const SizedBox(height: 10),
                      wrapPane(rightPane, rightBrightness ?? brightness),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

/// Legacy BEFORE Studio IDE preview mockup (monotone Console-only drawer, no
/// hot-preview HUD, no VNode tree, no Storage state editor) for side-by-side comparison.
Widget _buildLegacyStudioBeforePane({
  required Brightness brightness,
  required bool showEmptyConsoleOnly,
}) {
  final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final fill = t.isDark
      ? Color.lerp(t.cardSolid, Colors.white, 0.035)!.withValues(alpha: 0.72)
      : Colors.white.withValues(alpha: 0.80);

  Widget panel(Widget child, {double? width, double? height}) =>
      GrassBagFresnelGlassSurface(
        width: width,
        height: height,
        borderRadius: 18,
        elevated: false,
        paintTopSheen: false,
        tintColor: fill,
        clipBehavior: Clip.antiAlias,
        child: child,
      );

  return GrassBagGlassPage(
    child: Scaffold(
      backgroundColor: Colors.transparent,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
            child: Row(
              children: [
                GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.sparkles,
                  accent: t.primary,
                  size: 32,
                  borderRadius: 10,
                  iconSize: 16,
                ),
                const SizedBox(width: 8),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '专注仪表盘',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                    Text(
                      'Scripting TSX · 2 个文件',
                      style: TextStyle(fontSize: 11, color: t.text3),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Expanded(
                          child: panel(
                            Container(
                              padding: const EdgeInsets.all(14),
                              color: t.isDark
                                  ? const Color(0xFF0C1119).withValues(alpha: 0.72)
                                  : const Color(0xFFF7F9FC).withValues(alpha: 0.80),
                              child: Text(
                                _samplePreviewScript.trim(),
                                style: TextStyle(
                                  fontFamily: 'SF Mono',
                                  fontFamilyFallback: const ['Menlo', 'monospace'],
                                  fontSize: 12,
                                  height: 1.5,
                                  color: t.text2,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        panel(
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                                child: Row(
                                  children: [
                                    GrassBagFilterChip(
                                      label: '自动测试',
                                      icon: CupertinoIcons.checkmark_shield_fill,
                                      selected: false,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                      fontSize: 11.5,
                                      onTap: () {},
                                    ),
                                    const SizedBox(width: 6),
                                    GrassBagFilterChip(
                                      label: '诊断(0)',
                                      icon: CupertinoIcons.exclamationmark_triangle,
                                      selected: false,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                      fontSize: 11.5,
                                      onTap: () {},
                                    ),
                                    const SizedBox(width: 6),
                                    GrassBagFilterChip(
                                      label: showEmptyConsoleOnly ? '日志(0)' : '日志(1)',
                                      icon: CupertinoIcons.chevron_left_slash_chevron_right,
                                      selected: true,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                        vertical: 5,
                                      ),
                                      fontSize: 11.5,
                                      onTap: () {},
                                    ),
                                  ],
                                ),
                              ),
                              Divider(height: 1, thickness: 0.5, color: t.sep),
                              Expanded(
                                child: showEmptyConsoleOnly
                                    ? Center(
                                        child: Text(
                                          '暂无控制台输出（旧版无 Storage 键值面板与实时编辑能力）',
                                          style: TextStyle(fontSize: 12.5, color: t.text3),
                                        ),
                                      )
                                    : Padding(
                                        padding: const EdgeInsets.all(12),
                                        child: Text(
                                          '[WARN] 预览提示：检测到未缓存的远程图标\n'
                                          '// 旧版底部栏仅有纯文本日志，无法检查组件树 VNode、Props 或渲染耗时',
                                          style: TextStyle(
                                            fontFamily: 'SF Mono',
                                            fontFamilyFallback: const ['Menlo', 'monospace'],
                                            fontSize: 11.5,
                                            height: 1.5,
                                            color: t.warn,
                                          ),
                                        ),
                                      ),
                              ),
                            ],
                          ),
                          height: 248,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  panel(
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Container(
                          height: 40,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          alignment: Alignment.centerLeft,
                          child: Row(
                            children: [
                              Icon(
                                CupertinoIcons.play_circle_fill,
                                size: 15,
                                color: t.primary,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '实时预览',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: t.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Divider(height: 1, thickness: 0.5, color: t.sep),
                        Expanded(
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.all(20),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    CupertinoIcons.device_phone_portrait,
                                    size: 40,
                                    color: t.text3,
                                  ),
                                  const SizedBox(height: 10),
                                  Text(
                                    '静态本地预览窗',
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.text2,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    '无热预览状态微标、无遥测耗时、无一键重置瞬态状态',
                                    textAlign: TextAlign.center,
                                    style: TextStyle(fontSize: 11.5, color: t.text3),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    width: 310,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    GbMiniAppPermissionManager.instance.resetForTest();
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
    MiniAppHotPreviewBus.instance.clear();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  tearDown(() {
    GbMiniAppTestRunner.clearAllTransientPreviewSessions();
    MiniAppHotPreviewBus.instance.clear();
  });

  group('MiniAppInspectorNode Parsers', () {
    test('parses indented uiOutline into hierarchical VNode tree', () {
      const outline = '''
<NavigationStack "热预览演示">
  <VStack>
    <MetricGrid>
      <MetricCard "今日完成">
    <Button "点击执行">
''';
      final roots = MiniAppInspectorNode.parseUiOutline(outline);
      expect(roots.length, 1);
      expect(roots.first.tag, 'NavigationStack');
      expect(roots.first.summary, '热预览演示');
      expect(roots.first.children.single.tag, 'VStack');
      final vstackChildren = roots.first.children.single.children;
      expect(vstackChildren.length, 2);
      expect(vstackChildren.first.tag, 'MetricGrid');
      expect(vstackChildren.first.children.single.tag, 'MetricCard');
      expect(vstackChildren.last.tag, 'Button');
      expect(vstackChildren.last.isInteractive, isTrue);
      expect(roots.first.totalNodeCount, 5);
    });
  });

  group('MiniAppInspectorPane VNode & Storage Interactions', () {
    testWidgets('expands/collapses VNode tree and inspects selected node Props', (tester) async {
      _configureViewport(tester, const Size(1024, 768));
      final ctrl = GrassBagController();
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          Scaffold(
            body: MiniAppInspectorPane(
              telemetry: const MiniAppInspectorTelemetry(
                hotPreviewSupported: true,
                hotPreviewActive: true,
                renderMs: 14,
                consoleWarnCount: 1,
                layoutWarnings: <String>[],
                nodeCount: 7,
              ),
              vnodeRoots: _sampleVNodeTree(),
              storageEntries: const <String, Object?>{'demo_count': 12},
            ),
          ),
          container: container,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump();

      // Root node selected by default -> shows NavigationStack Props
      expect(find.text('<NavigationStack>'), findsWidgets);
      expect(find.text('navigationTitle'), findsOneWidget);
      expect(find.text('"专注仪表盘"'), findsOneWidget);

      // Tap Button node -> Props panel updates accurately
      await tester.tap(find.byKey(const ValueKey('vnode-row-0/0/2')));
      await tester.pump();
      expect(find.text('systemImage'), findsOneWidget);
      expect(find.text('"sparkles"'), findsOneWidget);

      // Collapse MetricGrid -> hides MetricCard children and shows +2 pill
      expect(find.byKey(const ValueKey('vnode-row-0/0/1/0')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('vnode-toggle-0/0/1')));
      await tester.pump();
      expect(find.byKey(const ValueKey('vnode-row-0/0/1/0')), findsNothing);
      expect(find.text('+2'), findsOneWidget);

      // Expand MetricGrid again -> children reappear
      await tester.tap(find.byKey(const ValueKey('vnode-toggle-0/0/1')));
      await tester.pump();
      expect(find.byKey(const ValueKey('vnode-row-0/0/1/0')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Storage editor supports add, edit, delete, clear, and triggers preview refresh without polluting persisted Storage', (tester) async {
      _configureViewport(tester, const Size(1024, 768));
      final ctrl = GrassBagController();
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      var store = <String, Object?>{
        'demo_count': 12,
        'theme_mode': 'liquidGlass',
      };
      var refreshCallbacks = 0;

      await tester.pumpWidget(
        _wrapTestApp(
          StatefulBuilder(
            builder: (ctx, setLocalState) {
              return Scaffold(
                body: MiniAppInspectorPane(
                  telemetry: const MiniAppInspectorTelemetry(
                    hotPreviewSupported: true,
                    hotPreviewActive: true,
                    renderMs: 11,
                    transientStorageIsolated: true,
                  ),
                  vnodeRoots: _sampleVNodeTree(),
                  storageEntries: store,
                  initialSection: MiniAppInspectorSection.storage,
                  onStorageSet: (k, v) {
                    refreshCallbacks++;
                    setLocalState(() {
                      store = <String, Object?>{...store, k: v};
                    });
                  },
                  onStorageDelete: (k) {
                    refreshCallbacks++;
                    setLocalState(() {
                      final next = Map<String, Object?>.of(store)..remove(k);
                      store = next;
                    });
                  },
                  onStorageClear: () {
                    refreshCallbacks++;
                    setLocalState(() {
                      store = <String, Object?>{};
                    });
                  },
                ),
              );
            },
          ),
          container: container,
          brightness: Brightness.light,
        ),
      );
      await tester.pump();

      expect(find.text('demo_count'), findsOneWidget);
      expect(find.text('theme_mode'), findsOneWidget);
      expect(find.text('瞬态隔离'), findsOneWidget);

      // 1. Add a new typed JSON key
      await tester.tap(find.byKey(const ValueKey('storage-add-btn')));
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('storage-key-input')),
          matching: find.byType(EditableText),
        ),
        'daily_goal',
      );
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('storage-value-input')),
          matching: find.byType(EditableText),
        ),
        '42',
      );
      await tester.tap(find.byKey(const ValueKey('storage-save-btn')));
      await tester.pump();
      expect(store['daily_goal'], 42);
      expect(refreshCallbacks, 1);
      expect(find.text('daily_goal'), findsOneWidget);

      // 2. Edit existing key
      await tester.tap(find.byKey(const ValueKey('storage-edit-demo_count')));
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(const ValueKey('storage-value-input')),
          matching: find.byType(EditableText),
        ),
        '99',
      );
      await tester.tap(find.byKey(const ValueKey('storage-save-btn')));
      await tester.pump();
      expect(store['demo_count'], 99);
      expect(refreshCallbacks, 2);

      // 3. Delete a single key
      await tester.tap(find.byKey(const ValueKey('storage-delete-theme_mode')));
      await tester.pump();
      expect(store.containsKey('theme_mode'), isFalse);
      expect(refreshCallbacks, 3);

      // 4. Clear all keys -> renders frameless empty state
      await tester.tap(find.byKey(const ValueKey('storage-clear-btn')));
      await tester.pump();
      expect(store, isEmpty);
      expect(refreshCallbacks, 4);
      expect(find.byKey(const ValueKey('inspector-storage-empty')), findsOneWidget);

      // Official SharedPreferences must remain completely untouched
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys(), isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Telemetry HUD shows renderMs, warning capsules, capability gating, and one-click reset clears transient storage', (tester) async {
      _configureViewport(tester, const Size(1024, 768));

      // Push a real M1-E transient preview session first (real async outside fakeAsync zone)
      final rpc = await tester.runAsync(
        () => GbMiniAppTestRunner.runTransientPreviewPush(<String, dynamic>{
          'previewSessionId': 'm3b-live-sess',
          'files': <String, String>{'index.tsx': _samplePreviewScript},
          'captureTelemetry': true,
        }),
      );
      expect(rpc, isNotNull);
      expect(rpc!['ok'], isTrue);
      expect(GbMiniAppTestRunner.debugTransientPreviewStorage('m3b-live-sess')?['demo_count'], 12);

      // Case A: kernel supports miniAppHotPreview = true
      {
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final hotKernel = _CustomCapabilityKernel(
          ctrl.state.kernel,
          capabilities: ctrl.state.kernel.capabilities.copyWith(
            miniAppRpcTools: true,
            miniAppHotPreview: true,
          ),
          descriptor: const KernelRuntimeDescriptor(
            kernelId: 'mock-hot-kernel',
            displayName: 'Mock Studio Kernel',
            shortName: 'StudioCore',
            configPathHint: '~/.mock/settings.json',
            installGuide: 'mock init',
          ),
        );
        ctrl.state = ctrl.state.copyWith(kernel: hotKernel);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final snapshot = MiniAppHotPreviewSnapshot.fromRpcResponse(
          <String, dynamic>{
            ...rpc,
            'renderMs': 14,
            'layoutWarnings': const <String>['检测到嵌套容器：<Card> 嵌套在 <Section> 内'],
          },
        );
        var resetCalled = 0;

        await tester.pumpWidget(
          _wrapTestApp(
            MiniAppStudioIdePage(
              initialPackage: _createSampleStudioPackage(),
              initialHotPreview: snapshot,
              initialShowInspector: true,
              onResetHotPreview: () => resetCalled++,
            ),
            container: container,
            brightness: Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // Hot preview badges & telemetry metrics visible
        expect(find.byKey(const ValueKey('preview-hot-preview-badge')), findsOneWidget);
        expect(find.byKey(const ValueKey('inspector-hot-preview-badge')), findsOneWidget);
        expect(find.text('实时热预览中'), findsWidgets);
        expect(find.text('14ms'), findsWidgets);
        expect(find.text('1 告警'), findsOneWidget);
        expect(find.text('1 布局告警'), findsOneWidget);

        // Tap layout warning pill -> expands inline warning strip
        final layoutWarnPill = find.byKey(const ValueKey('inspector-layout-warn-pill'));
        await tester.ensureVisible(layoutWarnPill);
        await tester.pump();
        await tester.tap(layoutWarnPill);
        await tester.pump();
        expect(find.textContaining('检测到嵌套容器'), findsOneWidget);

        // One-click reset clears transient preview storage & calls callback
        await tester.tap(find.byKey(const ValueKey('inspector-reset-preview-btn')));
        await tester.pump();
        await tester.pump(const Duration(seconds: 3));
        expect(resetCalled, 1);
        expect(GbMiniAppTestRunner.debugTransientPreviewStorage('m3b-live-sess'), isNull);
        expect(tester.takeException(), isNull);
      }

      // Case B: kernel disables miniAppHotPreview = false -> hot preview badge gated off
      {
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final gatedKernel = _CustomCapabilityKernel(
          ctrl.state.kernel,
          capabilities: ctrl.state.kernel.capabilities.copyWith(
            miniAppHotPreview: false,
          ),
        );
        ctrl.state = ctrl.state.copyWith(kernel: gatedKernel);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapTestApp(
            MiniAppStudioIdePage(
              initialPackage: _createSampleStudioPackage(),
              initialShowInspector: true,
            ),
            container: container,
            brightness: Brightness.light,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(find.byKey(const ValueKey('preview-hot-preview-badge')), findsNothing);
        expect(find.byKey(const ValueKey('preview-local-sandbox-badge')), findsOneWidget);
        expect(find.text('本地运行'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets('renders cleanly with zero overflow on narrow (390x844) and wide (1024x768) viewports and zero DSH hardcoding in inspector source', (tester) async {
      // Static source check: zero "DSH" hardcoded string in mini_app_inspector_pane.dart
      final inspectorSource =
          File('lib/ui/features/mini_app_inspector_pane.dart').readAsStringSync();
      expect(inspectorSource.contains('DSH'), isFalse);

      for (final size in const [Size(390, 844), Size(1024, 768)]) {
        _configureViewport(tester, size);
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapTestApp(
            MiniAppStudioIdePage(
              initialPackage: _createSampleStudioPackage(),
              initialShowInspector: true,
            ),
            container: container,
            brightness: size.width < 500 ? Brightness.light : Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(find.textContaining('DSH'), findsNothing);
        expect(find.byType(MiniAppInspectorPane), findsOneWidget);
      }
    });
  });

  group('M3-B 2x True-Font Comparison Visual Verification', () {
    testWidgets('1. m3b-compare-ide-inspector-dark.png (BEFORE | AFTER 1024x768 Dark)', (tester) async {
      const paneSize = Size(1024, 768);
      const canvasSize = Size(2112, 924);
      _configureViewport(
        tester,
        canvasSize,
        padding: FakeViewPadding.zero,
      );

      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      const snapshot = MiniAppHotPreviewSnapshot(
        previewSessionId: 'studio-focus-live',
        previewActive: true,
        transient: true,
        renderMs: 14,
        uiOutline: '''
<NavigationStack "专注仪表盘">
  <VStack>
    <HeroCard "今日深度专注">
    <MetricGrid>
      <MetricCard "完成任务">
      <MetricCard "专注时长">
    <Text "当前计数：12">
    <Button "记录一次完成">
''',
        consoleLogs: <ScriptingConsoleEntry>[
          ScriptingConsoleEntry(
            level: 'warn',
            message: '预览提示：检测到未缓存的远程图标',
            timestampMs: 1700000000000,
          ),
        ],
        layoutWarnings: <String>[],
        renderedNodeCount: 8,
        interactiveCount: 1,
        files: <String, String>{
          'index.tsx': _samplePreviewScript,
        },
        storage: <String, Object?>{
          'demo_count': 12,
          'focus_mode': true,
        },
      );

      final key = GlobalKey();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: _buildComparisonCanvas(
              boundaryKey: key,
              brightness: Brightness.dark,
              title: 'M3-B Studio IDE · 实时热预览与 VNode 检查器对比 (Dark 1024×768)',
              subtitle:
                  '清透液态玻璃底部抽屉 · 实时遥测 HUD（renderMs / 告警 / 重置）· 缩进引导线组件树与等宽 Props 表',
              paneSize: paneSize,
              leftLabel: 'BEFORE · 旧版仅纯文本 Console 底部栏与静态预览',
              rightLabel: 'AFTER · 实时热预览徽标 + 遥测 HUD + VNode 组件树 & Props 详情',
              leftPane: _buildLegacyStudioBeforePane(
                brightness: Brightness.dark,
                showEmptyConsoleOnly: false,
              ),
              rightPane: MiniAppStudioIdePage(
                initialPackage: _createSampleStudioPackage(),
                initialHotPreview: snapshot,
                initialShowInspector: true,
                initialInspectorSection: MiniAppInspectorSection.vnode,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      // Collapse Explorer sidebar at 1024px so side-by-side VNode Tree + Props shine cleanly
      final hideSidebarBtn = find.byTooltip('隐藏侧边栏');
      if (hideSidebarBtn.evaluate().isNotEmpty) {
        await tester.tap(hideSidebarBtn);
        await tester.pump(const Duration(milliseconds: 220));
      }
      // Select HeroCard node to showcase rich multi-type Props table
      final heroNode = find.byKey(const ValueKey('vnode-row-0/0/0'));
      if (heroNode.evaluate().isNotEmpty) {
        await tester.tap(heroNode);
        await tester.pump(const Duration(milliseconds: 120));
      }
      expect(tester.takeException(), isNull);

      await _maybeSaveScreenshot(tester, key, 'm3b-compare-ide-inspector-dark.png');
    });

    testWidgets('2. m3b-compare-storage-editor-light.png (BEFORE | AFTER 1024x768 Light)', (tester) async {
      const paneSize = Size(1024, 768);
      const canvasSize = Size(2112, 924);
      _configureViewport(
        tester,
        canvasSize,
        padding: FakeViewPadding.zero,
      );

      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      const snapshot = MiniAppHotPreviewSnapshot(
        previewSessionId: 'studio-storage-live',
        previewActive: true,
        transient: true,
        renderMs: 12,
        uiOutline: '''
<NavigationStack "专注仪表盘">
  <VStack>
    <HeroCard "今日深度专注">
    <Button "记录一次完成">
''',
        renderedNodeCount: 4,
        interactiveCount: 1,
        storage: <String, Object?>{
          'demo_count': 12,
          'focus_mode': true,
          'last_sync': '2026-12-18T23:20:00Z',
          'user_prefs': <String, Object?>{
            'preset': 'liquidGlass',
            'compact': false,
          },
        },
      );

      final key = GlobalKey();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: _buildComparisonCanvas(
              boundaryKey: key,
              brightness: Brightness.light,
              title: 'M3-B Studio IDE · Storage 状态实时键值编辑器对比 (Light 1024×768)',
              subtitle:
                  '瞬态内存隔离 Storage · 支持搜索过滤、JSON 格式化预览、在线新增/编辑/删除与一键清空即时刷新',
              paneSize: paneSize,
              leftLabel: 'BEFORE · 旧版无 Storage 状态查看与实时编辑面板',
              rightLabel: 'AFTER · 清透玻璃 Storage 键值实时编辑 / 新增 / 清空面板',
              leftPane: _buildLegacyStudioBeforePane(
                brightness: Brightness.light,
                showEmptyConsoleOnly: true,
              ),
              rightPane: MiniAppStudioIdePage(
                initialPackage: _createSampleStudioPackage(),
                initialHotPreview: snapshot,
                initialShowInspector: true,
                initialInspectorSection: MiniAppInspectorSection.storage,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));

      // Collapse Explorer sidebar at 1024px so inline editor & all Storage KV rows display cleanly
      final hideSidebarBtn = find.byTooltip('隐藏侧边栏');
      if (hideSidebarBtn.evaluate().isNotEmpty) {
        await tester.tap(hideSidebarBtn);
        await tester.pump(const Duration(milliseconds: 220));
      }

      // Open inline edit state on demo_count so the comparison clearly showcases live editing
      final editBtn = find.byKey(const ValueKey('storage-edit-demo_count'));
      if (editBtn.evaluate().isNotEmpty) {
        await tester.tap(editBtn);
        await tester.pump(const Duration(milliseconds: 180));
      }
      expect(tester.takeException(), isNull);

      await _maybeSaveScreenshot(tester, key, 'm3b-compare-storage-editor-light.png');
    });

    testWidgets('3. m3b-inspector-mobile-compact.png (Light & Dark 390x844 Compact)', (tester) async {
      const paneSize = Size(390, 844);
      const canvasSize = Size(844, 1004);
      _configureViewport(
        tester,
        canvasSize,
        padding: FakeViewPadding.zero,
      );

      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      Widget mobileFrame(Brightness b, Widget child) {
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, b);
        final fill = t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.035)!.withValues(alpha: 0.72)
            : Colors.white.withValues(alpha: 0.80);
        return GrassBagGlassPage(
          child: Scaffold(
            backgroundColor: Colors.transparent,
            body: Padding(
              padding: const EdgeInsets.fromLTRB(10, 18, 10, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Row(
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: CupertinoIcons.square_stack_3d_up,
                          accent: t.primary,
                          size: 30,
                          borderRadius: 9,
                          iconSize: 15,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Studio 检查器',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  color: t.text,
                                ),
                              ),
                              Text(
                                b == Brightness.light
                                    ? '窄屏紧凑 VNode & Props 布局'
                                    : '无框 70dp 悬浮空态 · 零盒子套盒子',
                                style: TextStyle(fontSize: 11, color: t.text3),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: GrassBagFresnelGlassSurface(
                      borderRadius: 18,
                      elevated: false,
                      paintTopSheen: false,
                      tintColor: fill,
                      clipBehavior: Clip.antiAlias,
                      child: child,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }

      final key = GlobalKey();
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: GrassBagUiAdapterScope(
            backend: FlutterImpellerUiBackend.instance,
            child: _buildComparisonCanvas(
              boundaryKey: key,
              brightness: Brightness.dark,
              title: 'M3-B 移动端紧凑检查器 · 浅/深双色零溢出展示 (390×844 @2x)',
              subtitle:
                  '左：浅色 VNode 树与等宽 Props 详情 · 右：深色 Storage 无框 70dp 悬浮空态与实时遥测 HUD',
              paneSize: paneSize,
              leftLabel: 'LIGHT 390×844 · 实时热预览 HUD + VNode/Props',
              rightLabel: 'DARK 390×844 · 无框 70dp Storage 空态与遥测 HUD',
              leftIsPositive: true,
              rightIsPositive: true,
              leftBrightness: Brightness.light,
              rightBrightness: Brightness.dark,
              leftPane: mobileFrame(
                Brightness.light,
                MiniAppInspectorPane(
                  telemetry: const MiniAppInspectorTelemetry(
                    hotPreviewSupported: true,
                    hotPreviewActive: true,
                    renderMs: 14,
                    consoleWarnCount: 1,
                    layoutWarnings: <String>[],
                    nodeCount: 7,
                    interactiveCount: 1,
                  ),
                  vnodeRoots: _sampleVNodeTree(),
                  storageEntries: const <String, Object?>{'demo_count': 12},
                  initialSection: MiniAppInspectorSection.vnode,
                  onResetPreviewState: () {},
                ),
              ),
              rightPane: mobileFrame(
                Brightness.dark,
                MiniAppInspectorPane(
                  telemetry: const MiniAppInspectorTelemetry(
                    hotPreviewSupported: true,
                    hotPreviewActive: false,
                    renderMs: 9,
                    consoleWarnCount: 0,
                    consoleErrorCount: 0,
                    layoutWarnings: <String>[],
                    nodeCount: 0,
                  ),
                  vnodeRoots: const <MiniAppInspectorNode>[],
                  storageEntries: const <String, Object?>{},
                  initialSection: MiniAppInspectorSection.storage,
                  onStorageSet: (_, __) {},
                  onStorageClear: () {},
                  onResetPreviewState: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);

      await _maybeSaveScreenshot(tester, key, 'm3b-inspector-mobile-compact.png');
    });
  });
}
