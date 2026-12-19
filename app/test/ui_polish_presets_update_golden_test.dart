import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show Capabilities, PendingInteraction, SduiSurfaceMeta;
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_mascot.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/all_features_page.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';
import 'package:grassbag/ui/settings/app_update_sheet.dart';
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
  await tryLoad('SFMono', [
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
  await tryLoad('CupertinoSystemText', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('CupertinoSystemDisplay', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('.SF Pro Text', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('.SF UI Text', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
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

class _StaticController extends GrassBagController {
  _StaticController(
    GrassBagAppState Function(GrassBagAppState base) configure, {
    AgentKernelPort? kernel,
    GrassBagGlassTier glassTier = GrassBagGlassTier.frosted,
    this.presetDetails = const {},
  }) : super() {
    setGlassTier(glassTier);
    final base = kernel != null ? state.copyWith(kernel: kernel) : state;
    state = configure(base);
  }

  final Map<String, PresetDetail> presetDetails;

  @override
  Future<void> refreshPresets({bool silent = true}) async {}

  @override
  Future<PresetDetail?> readPresetDetail(String presetId) async =>
      presetDetails[presetId];

  @override
  Future<List<AppUpdateMirrorProbeResult>> probeAppUpdateMirrors({
    bool force = false,
  }) async =>
      state.appUpdateMirrorResults;
}

class _CustomDescriptorKernel implements AgentKernelPort {
  _CustomDescriptorKernel(this._delegate, this._descriptor);

  final AgentKernelPort _delegate;
  final KernelRuntimeDescriptor _descriptor;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _delegate.capabilities;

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

void _configureViewport(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = const FakeViewPadding(top: 44, bottom: 34),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = padding;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

Widget _wrapPage(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
}) {
  final captureRealFonts =
      (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          cupertinoOverrideTheme: const CupertinoThemeData(
            textTheme: CupertinoTextThemeData(
              textStyle: TextStyle(
                fontFamily: 'HiraginoSansGB',
                fontFamilyFallback: ['SFPro', 'ArialUnicode'],
              ),
            ),
          ),
        )
      : baseTheme;

  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (context, child) {
            Widget body = GrassBagGlassTierScope(
              tier: tier,
              child: GlassAccessibilityScope(
                child: GrassBagGlobalToastHost(
                  child: child ?? const SizedBox.shrink(),
                ),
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
          home: home,
        ),
      ),
    ),
  );
}

final _sampleUpdateRelease = AppReleaseInfo(
  tagName: 'v2.1.0',
  versionName: '2.1.0',
  buildNumber: 12,
  title: 'GrassBag v2.1.0',
  body: '## 重点升级\n'
      '- 预设管理、全部功能与更新面板升级为 Apple iOS 27 液态磨砂玻璃\n'
      '- 全面解耦核心运行时文案，优化镜像线路并行测速体验\n'
      '- 修复后台归档解析与跨平台存储并发边界',
  htmlUrl: 'https://github.com/moduqishi/grassbag/releases/tag/v2.1.0',
  publishedAt: DateTime(2026, 12, 18, 12, 0),
  apkName: 'grassbag-v2.1.0+12-arm64-v8a.apk',
  apkSizeBytes: 188 * 1024 * 1024,
  apkDownloadUrl:
      'https://github.com/moduqishi/grassbag/releases/download/v2.1.0/grassbag-v2.1.0+12-arm64-v8a.apk',
);

final _sampleMirrorResults = <AppUpdateMirrorProbeResult>[
  AppUpdateMirrorProbeResult(
    uri: Uri.parse('https://hk.gh-proxy.org/apk'),
    label: '线路四',
    ok: true,
    latencyMs: 62,
    bytesPerSecond: 11.4 * 1024 * 1024,
    bytesSampled: 256 * 1024,
  ),
  AppUpdateMirrorProbeResult(
    uri: Uri.parse('https://ghfast.top/apk'),
    label: '线路二',
    ok: true,
    latencyMs: 108,
    bytesPerSecond: 6.8 * 1024 * 1024,
    bytesSampled: 256 * 1024,
  ),
  AppUpdateMirrorProbeResult(
    uri: Uri.parse('https://github.com/apk'),
    label: 'GitHub 直连',
    ok: true,
    latencyMs: 185,
    bytesPerSecond: 2.1 * 1024 * 1024,
    bytesSampled: 256 * 1024,
  ),
];

const _samplePresetDetail = PresetDetail(
  id: 'xiaoma',
  name: '小码酱',
  desc: '专注架构设计、代码重构与回归验证的工程搭档',
  isDefault: true,
  source: 'local',
  managedByGrassbag: true,
  editable: true,
  removable: true,
  personaPrefix: '你是一名严谨务实的系统架构师与全栈工程搭档。\n'
      '在修改代码前先核查上下文、边界条件与现有约定；\n'
      '优先给出最小、无副作用、易维护的实现，并在完成后主动执行相关验证与回归测试。',
  rawPatchYaml: 'preset:\n'
      '  id: xiaoma\n'
      '  name: 小码酱\n'
      '  order: 10\n'
      'plugins:\n'
      '  - id: core-tools\n'
      '    enabled: true\n'
      '  - id: git-workflow\n'
      '    enabled: true\n'
      '  - id: legacy-search\n'
      '    enabled: false\n',
  plugins: [
    PresetPluginRef(id: 'core-tools', name: '核心工具'),
    PresetPluginRef(id: 'git-workflow', name: 'Git 工作流'),
    PresetPluginRef(id: 'code-review', name: '代码审查'),
    PresetPluginRef(id: 'legacy-search', name: '旧版检索', disabled: true),
  ],
);

const _samplePresets = <PresetOption>[
  PresetOption(
    id: 'xiaoma',
    name: '小码酱',
    desc: '专注架构设计、代码重构与回归验证的工程搭档',
    isDefault: true,
    source: 'local',
    managedByGrassbag: true,
    editable: true,
    removable: true,
    pendingRestart: true,
    pluginCount: 18,
    hasPersona: true,
  ),
  PresetOption(
    id: 'reviewer',
    name: '安全审查专家',
    desc: '聚焦并发竞态、权限边界与内存安全审计',
    source: 'local',
    managedByGrassbag: true,
    editable: true,
    removable: true,
    pluginCount: 12,
    hasPersona: true,
  ),
  PresetOption(
    id: 'standard',
    name: '标准模式',
    desc: '默认全能力均衡预设，适合日常开发与问答',
    source: 'builtin',
    bundled: true,
  ),
  PresetOption(
    id: 'plugin-ops',
    name: '运维巡检助手',
    desc: '日志分析、容器诊断与故障定位插件预设',
    source: 'plugin',
  ),
];

const _cleanConnectedPresets = <PresetOption>[
  PresetOption(
    id: 'xiaoma',
    name: '小码酱',
    desc: '专注架构设计、代码重构与回归验证的工程搭档',
    isDefault: true,
    source: 'local',
    managedByGrassbag: true,
    editable: true,
    removable: true,
    pluginCount: 18,
    hasPersona: true,
  ),
  PresetOption(
    id: 'reviewer',
    name: '安全审查专家',
    desc: '聚焦并发竞态、权限边界与内存安全审计',
    source: 'local',
    managedByGrassbag: true,
    editable: true,
    removable: true,
    pluginCount: 12,
    hasPersona: true,
  ),
  PresetOption(
    id: 'standard',
    name: '标准模式',
    desc: '默认全能力均衡预设，适合日常开发与问答',
    source: 'builtin',
    bundled: true,
  ),
  PresetOption(
    id: 'plugin-ops',
    name: '运维巡检助手',
    desc: '日志分析、容器诊断与故障定位插件预设',
    source: 'plugin',
  ),
];

const _customNovaDescriptor = KernelRuntimeDescriptor(
  kernelId: 'nova',
  displayName: 'Nova Agent Core',
  shortName: 'NovaCore',
  configPathHint: '~/.nova/settings.json',
  installGuide: 'npm install -g @nova/core',
  bridgePackageName: 'nova-bridge',
);

_StaticController _makeAllFeaturesController() {
  return _StaticController(
    (s) => s.copyWith(
      glassTier: GrassBagGlassTier.frosted,
      connectionPhase: ConnectionPhase.connected,
      presets: _cleanConnectedPresets,
      pendingInteractions: const [
        PendingInteraction(
          id: 'int-1',
          kind: 'tool_approval',
          payload: {'summary': '允许执行测试'},
        ),
        PendingInteraction(
          id: 'int-2',
          kind: 'user_questions',
          payload: {'summary': '确认发布渠道'},
        ),
      ],
      workspaceDiffs: const [
        WorkspaceDiffRecord(
          path: 'app/lib/a.dart',
          summary: '更新平透样式',
          added: 12,
          removed: 4,
          unifiedDiff: '',
        ),
        WorkspaceDiffRecord(
          path: 'app/lib/b.dart',
          summary: '移除拟物反光',
          added: 8,
          removed: 2,
          unifiedDiff: '',
        ),
        WorkspaceDiffRecord(
          path: 'app/lib/c.dart',
          summary: '清理硬编码文案',
          added: 5,
          removed: 1,
          unifiedDiff: '',
        ),
      ],
      subagents: const [
        SubagentItem(
          id: 'sub-1',
          name: '前端精修',
          role: 'UI 工程师',
          status: 'running',
          taskSummary: '升级页面平透质感',
          model: 'Pro',
          durationLabel: '1m 20s',
        ),
        SubagentItem(
          id: 'sub-2',
          name: '单测验证',
          role: '测试工程师',
          status: 'completed',
          taskSummary: '补齐回归测试',
          model: 'Flash',
          durationLabel: '42s',
        ),
      ],
      plugins: const [
        PluginItem(
          id: 'p1',
          name: 'P1',
          desc: 'd',
          version: '1.0',
          enabled: true,
          installed: true,
        ),
        PluginItem(
          id: 'p2',
          name: 'P2',
          desc: 'd',
          version: '1.0',
          enabled: true,
          installed: true,
        ),
        PluginItem(
          id: 'p3',
          name: 'P3',
          desc: 'd',
          version: '1.0',
          enabled: true,
          installed: true,
        ),
      ],
      schedules: const [
        ScheduleTaskRecord(
          id: 'sc-1',
          name: '每日构建',
          cronExpr: '0 9 * * *',
          humanSchedule: '每天 09:00',
          timezone: 'Asia/Shanghai',
          prompt: '检查每日构建状态',
          enabled: true,
        ),
        ScheduleTaskRecord(
          id: 'sc-2',
          name: '依赖巡检',
          cronExpr: '0 2 * * *',
          humanSchedule: '每天 02:00',
          timezone: 'Asia/Shanghai',
          prompt: '检查依赖安全告警',
          enabled: true,
        ),
      ],
      jobs: const [
        BackgroundJobRecord(
          id: 'j-1',
          command: 'flutter test',
          cwd: '/workspace/app',
          status: 'running',
          startedAtLabel: '22:00',
          outputLines: ['Running tests...'],
        ),
      ],
      sduiSurfaces: const [
        SduiSurfaceMeta(id: 's1', title: '系统诊断', subtitle: '概览'),
        SduiSurfaceMeta(id: 's2', title: '节点拓扑', subtitle: '监控'),
      ],
    ),
  );
}

void main() {
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  final tag = Platform.environment['GB_SCREENSHOT_TAG'] ?? 'after';
  final captureBefore = Platform.environment['GB_CAPTURE_BEFORE'] == '1';

  group('R5-U9 App Update Sheet & About View Liquid Glass Polish', () {
    testWidgets(
      'renders centered iOS Software Update hero with vector mascot, zero colored shadow/tinted rim, version transition pill, and edge-faded mirror strip',
      (tester) async {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = _StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            appVersion: '2.0.7',
            appBuildNumber: 8,
            appUpdateInfo: _sampleUpdateRelease,
            appUpdateDownloading: true,
            appUpdateDownloadProgress: 0.68,
            appUpdateDownloadBytes: (127.8 * 1024 * 1024).round(),
            appUpdateTotalBytes: 188 * 1024 * 1024,
            appUpdateDownloadSpeedBytesPerSec: (11.4 * 1024 * 1024).round(),
            appUpdateDownloadSource: '线路四',
            appUpdateMirrorResults: _sampleMirrorResults,
          ),
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            GrassBagGlassPage(
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: Stack(
                  children: [
                    const Positioned.fill(
                      child: SingleChildScrollView(
                        padding: EdgeInsets.fromLTRB(16, 114, 16, 40),
                        child: AppAboutAndUpdateView(),
                      ),
                    ),
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: GrassBagUnifiedHeader(
                        title: '关于与更新',
                        tier: GrassBagGlassTier.frosted,
                        onBack: () {},
                        trailing: Consumer(
                          builder: (ctx, ref, _) => GrassBagGlassCircleButton(
                            key: const ValueKey('open-update-sheet-btn'),
                            icon: CupertinoIcons.arrow_down_circle,
                            tier: GrassBagGlassTier.frosted,
                            useOwnLayer: false,
                            onTap: () => showAppUpdateSheet(ctx, ref),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            container: container,
            boundaryKey: key,
            brightness: Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.runAsync(() async {
          final ctx = key.currentContext;
          if (ctx != null) {
            await precacheImage(
              const AssetImage('assets/brand/grassbag_app_icon_1024.png'),
              ctx,
            );
          }
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);

        if (!captureBefore) {
          final brandIconFinder = find.byKey(const ValueKey('app-about-brand-icon'));
          expect(brandIconFinder, findsOneWidget);
          expect(
            find.descendant(
              of: brandIconFinder,
              matching: find.byType(GrassBagFrostedIconBadge),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(of: brandIconFinder, matching: find.byType(GrassBagMascot)),
            findsOneWidget,
          );
          final iconDecoratedBoxes = tester.widgetList<DecoratedBox>(
            find.descendant(of: brandIconFinder, matching: find.byType(DecoratedBox)),
          );
          for (final box in iconDecoratedBoxes) {
            final dec = box.decoration;
            if (dec is ShapeDecoration) {
              expect(dec.shadows, anyOf(isNull, isEmpty));
              expect(dec.gradient, isNull);
            } else if (dec is BoxDecoration) {
              expect(dec.boxShadow, anyOf(isNull, isEmpty));
              expect(dec.gradient, isNull);
            }
          }
          final iconPaints = tester.widgetList<CustomPaint>(
            find.descendant(of: brandIconFinder, matching: find.byType(CustomPaint)),
          );
          for (final cp in iconPaints) {
            expect(cp.foregroundPainter, isNot(isA<GrassBagFresnelRimPainter>()));
          }

          expect(find.byKey(const ValueKey('app-about-version-pill')), findsOneWidget);
          expect(find.text('v2.0.7 (8)'), findsOneWidget);
          expect(find.text('v2.1.0 (12)'), findsOneWidget);
          expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
        }

        await _maybeSaveScreenshot(tester, key, '${tag}_update_about_dark.png');

        await tester.tap(find.byKey(const ValueKey('open-update-sheet-btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 420));
        expect(tester.takeException(), isNull);

        if (!captureBefore) {
          expect(find.byKey(const ValueKey('update-sheet-version-pill')), findsOneWidget);
          expect(find.text('下载线路'), findsOneWidget);
          final mirrorSection = find
              .ancestor(
                of: find.text('下载线路'),
                matching: find.byType(GrassBagSheetSection),
              )
              .first;
          expect(
            find.descendant(of: mirrorSection, matching: find.byType(ShaderMask)),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: mirrorSection,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ),
            findsOneWidget,
          );
        }

        await _maybeSaveScreenshot(tester, key, '${tag}_update_sheet_dark.png');
      },
    );
  });

  group('R5-U9 Presets Manager Top Subtraction, Frameless Empty & Kernel Decoupling', () {
    testWidgets(
      'renders light preset list with compact 1-line notice strip and open-canvas 70dp floating empty hero',
      (tester) async {
        // 1. Connected remote host with list + compact 1-line pending restart strip
        {
          _configureViewport(tester, const Size(390, 844));
          final remoteHost = ManagedHost(
            id: 'desk',
            name: 'Mac Studio',
            isLocal: false,
            address: 'https://studio.local:3080',
            online: true,
            bridged: true,
            latency: '14ms',
          );
          final ctrl = _StaticController(
            (s) => s.copyWith(
              glassTier: GrassBagGlassTier.frosted,
              hosts: [s.localHost, remoteHost],
              activeHostId: remoteHost.id,
              connectionPhase: ConnectionPhase.connected,
              activePresetId: 'xiaoma',
              presets: _samplePresets,
            ),
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              const PresetsManagerPage(),
              container: container,
              boundaryKey: key,
              brightness: Brightness.light,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull);
          if (!captureBefore) {
            expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
            expect(find.byType(GrassBagStatusBanner), findsNothing);
            expect(find.byType(GrassBagCard), findsNothing);
            expect(find.textContaining('引擎服务'), findsOneWidget);
            expect(find.textContaining('DSH'), findsNothing);
          }

          await _maybeSaveScreenshot(tester, key, '${tag}_presets_list_light.png');
        }

        // 2. Clean connected unmatched search showing open-canvas 70dp frameless empty hero
        {
          _configureViewport(tester, const Size(390, 844));
          final remoteHost = ManagedHost(
            id: 'desk',
            name: 'Mac Studio',
            isLocal: false,
            address: 'https://studio.local:3080',
            online: true,
            bridged: true,
            latency: '14ms',
          );
          final ctrl = _StaticController(
            (s) => s.copyWith(
              glassTier: GrassBagGlassTier.frosted,
              hosts: [s.localHost, remoteHost],
              activeHostId: remoteHost.id,
              connectionPhase: ConnectionPhase.connected,
              activePresetId: 'xiaoma',
              presets: _cleanConnectedPresets,
            ),
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              const PresetsManagerPage(),
              container: container,
              boundaryKey: key,
              brightness: Brightness.light,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          await tester.enterText(find.byType(EditableText).first, '量子架构师');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull);

          if (!captureBefore) {
            expect(find.byType(GrassBagEmptyStateCard), findsNothing);
            final emptyHero = find.byKey(const ValueKey('presets-search-empty-hero'));
            expect(emptyHero, findsOneWidget);
            expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
            final badge = find.descendant(
              of: emptyHero,
              matching: find.byType(GrassBagFrostedIconBadge),
            );
            expect(badge, findsOneWidget);
            expect(tester.getSize(badge), const Size(70, 70));
            for (final containerWidget in tester.widgetList<Container>(
              find.descendant(of: badge, matching: find.byType(Container)),
            )) {
              final dec = containerWidget.decoration;
              if (dec is ShapeDecoration) {
                expect(dec.gradient, isNull);
                expect(dec.shadows, anyOf(isNull, isEmpty));
              }
            }
            expect(find.text('没有匹配的预设'), findsOneWidget);
            expect(find.text('清除搜索'), findsOneWidget);
            expect(find.textContaining('DSH'), findsNothing);
          }

          await _maybeSaveScreenshot(tester, key, '${tag}_presets_empty_light.png');
        }
      },
    );

    testWidgets(
      'binds kernel runtime identity dynamically from AgentKernelPort with zero DSH hardcoding',
      (tester) async {
        if (captureBefore) return;
        _configureViewport(tester, const Size(390, 844));
        final customKernel = _CustomDescriptorKernel(
          kDefaultAgentKernel,
          _customNovaDescriptor,
        );
        final remoteHost = ManagedHost(
          id: 'nova-host',
          name: 'Nova Box',
          isLocal: false,
          address: 'https://nova.local:3080',
          online: false,
          bridged: false,
          latency: '--',
        );
        final ctrl = _StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            hosts: [s.localHost, remoteHost],
            activeHostId: remoteHost.id,
            connectionPhase: ConnectionPhase.disconnected,
            presets: _samplePresets,
          ),
          kernel: customKernel,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            const PresetsManagerPage(),
            container: container,
            boundaryKey: key,
            brightness: Brightness.light,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('连接 NovaCore 后再保存'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);

        await tester.tap(find.text('导入本地预设'));
        await tester.pumpAndSettle();
        expect(find.textContaining('DSH'), findsNothing);
        expect(find.textContaining('cordis.patch.yml'), findsNothing);
        await tester.tap(find.text('粘贴人设 / YAML'));
        await tester.pumpAndSettle();
        expect(find.text('NovaCore YAML'), findsOneWidget);
        expect(find.text('DSH YAML'), findsNothing);

        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();

        final directHost = remoteHost.copyWith(directMode: true, online: true);
        ctrl.state = ctrl.state.copyWith(
          hosts: [ctrl.state.localHost, directHost],
          activeHostId: directHost.id,
          connectionPhase: ConnectionPhase.connected,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('原生直连'), findsOneWidget);
        expect(find.textContaining('启用 nova-bridge'), findsOneWidget);
        expect(find.textContaining('dsh-gbridge'), findsNothing);
      },
    );
  });

  group('R5-U9 All Features Page Balanced Control-Center Liquid Glass Grid', () {
    testWidgets(
      'renders Light & Dark AllFeaturesPage with balanced full-width trailing bar, zero nested glass pills, and neutral web copy',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          _configureViewport(tester, const Size(390, 844));
          final ctrl = _makeAllFeaturesController();
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              AllFeaturesPage(
                onOpenTerminal: () {},
                onOpenSessionDetail: () {},
                onOpenHosts: () {},
                onOpenPlugins: () {},
                onOpenPhoneControl: () {},
                onOpenWebUi: () {},
              ),
              container: container,
              boundaryKey: key,
              brightness: brightness,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.takeException(), isNull);

          if (!captureBefore) {
            expect(find.text('网页工作台'), findsOneWidget);
            expect(find.text('打开内核网页端'), findsOneWidget);
            expect(find.textContaining('DSH'), findsNothing);

            // Trailing odd item renders as balanced full-width tile (wider than 300px on 390px phone)
            final webTile = find.byKey(const ValueKey('feature-full-tile:globe'));
            expect(webTile, findsOneWidget);
            expect(tester.getSize(webTile).width, greaterThan(300));

            // Every grid tile has ONLY its outer GrassBagFresnelGlassSurface (zero nested badge glass)
            // and uniform calm GrassBagFrostedIconBadge (zero diagonal gradients).
            expect(find.byType(GrassBagFrostedIconBadge), findsWidgets);
            final tileFinder = find.descendant(
              of: find.byType(SliverGrid),
              matching: find.byType(GrassBagSpringTap),
            );
            final tileCount = tileFinder.evaluate().length;
            expect(tileCount, greaterThan(0));
            for (var i = 0; i < tileCount; i++) {
              final nestedGlass = find.descendant(
                of: tileFinder.at(i),
                matching: find.byType(GrassBagFresnelGlassSurface),
              );
              expect(nestedGlass, findsOneWidget);
            }
          }

          final mode = brightness == Brightness.light ? 'light' : 'dark';
          await _maybeSaveScreenshot(tester, key, '${tag}_all_features_$mode.png');
        }
      },
    );

    testWidgets(
      'direct-mode unsupported toast uses kernel bridgePackageName dynamically',
      (tester) async {
        if (captureBefore) return;
        _configureViewport(tester, const Size(390, 844));
        final customKernel = _CustomDescriptorKernel(
          kDefaultAgentKernel,
          _customNovaDescriptor,
        );
        final directHost = ManagedHost(
          id: 'nova-direct',
          name: 'Nova Direct',
          isLocal: false,
          address: 'https://nova.local:3080',
          online: true,
          bridged: false,
          directMode: true,
          latency: '12ms',
        );
        final ctrl = _StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            hosts: [s.localHost, directHost],
            activeHostId: directHost.id,
            connectionPhase: ConnectionPhase.connected,
            liveCapabilities: Capabilities.fromJson(const {
              'bridgeVersion': 'direct',
              'domains': {
                'subagents': {'ok': false, 'reason': 'direct_mode'},
              },
            }),
          ),
          kernel: customKernel,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            AllFeaturesPage(
              onOpenTerminal: () {},
              onOpenSessionDetail: () {},
              onOpenHosts: () {},
              onOpenPlugins: () {},
              onOpenPhoneControl: () {},
              onOpenWebUi: () {},
            ),
            container: container,
            boundaryKey: key,
            brightness: Brightness.dark,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('协作子代理'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.textContaining('nova-bridge'), findsOneWidget);
        expect(find.textContaining('dsh-gbridge'), findsNothing);
        await tester.pump(const Duration(seconds: 4));
      },
    );
  });

  group('R23-B2 Presets Manager Detail & Import/Edit Liquid Glass Upgrade', () {
    void expectNoRawBorderBoxDecoration(
      WidgetTester tester,
      Finder scope,
    ) {
      final containers = tester.widgetList<Container>(
        find.descendant(of: scope, matching: find.byType(Container)),
      );
      for (final c in containers) {
        final dec = c.decoration;
        if (dec is BoxDecoration) {
          expect(
            dec.border,
            isNull,
            reason: 'Expected zero raw BoxDecoration borders inside $scope',
          );
        }
      }
      final decoratedBoxes = tester.widgetList<DecoratedBox>(
        find.descendant(of: scope, matching: find.byType(DecoratedBox)),
      );
      for (final b in decoratedBoxes) {
        final dec = b.decoration;
        if (dec is BoxDecoration) {
          expect(
            dec.border,
            isNull,
            reason: 'Expected zero raw BoxDecoration borders inside $scope',
          );
        }
      }
    }

    Future<void> pumpPresetsPage(
      WidgetTester tester, {
      required Brightness brightness,
      required GrassBagGlassTier tier,
      required GlobalKey key,
    }) async {
      _configureViewport(tester, const Size(390, 844));
      final remoteHost = ManagedHost(
        id: 'desk',
        name: 'Mac Studio',
        isLocal: false,
        address: 'https://studio.local:3080',
        online: true,
        bridged: true,
        latency: '14ms',
      );
      final ctrl = _StaticController(
        (s) => s.copyWith(
          glassTier: tier,
          hosts: [s.localHost, remoteHost],
          activeHostId: remoteHost.id,
          connectionPhase: ConnectionPhase.connected,
          activePresetId: 'xiaoma',
          presets: _cleanConnectedPresets,
        ),
        glassTier: tier,
        presetDetails: const {'xiaoma': _samplePresetDetail},
      );
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapPage(
          const PresetsManagerPage(),
          container: container,
          boundaryKey: key,
          brightness: brightness,
          tier: tier,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
    }

    testWidgets(
      'detail & import sheets render cleanly in Light & Dark modes with recessed Fresnel wells and StadiumBorder module pills',
      (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          final mode = brightness == Brightness.light ? 'light' : 'dark';
          final key = GlobalKey();
          await pumpPresetsPage(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.frosted,
            key: key,
          );

          // Open preset detail sheet
          await tester.tap(find.text('小码酱'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 420));
          expect(tester.takeException(), isNull);

          // Expand YAML preview
          final yamlToggle = find.textContaining('原始 YAML 配置');
          await tester.ensureVisible(yamlToggle);
          await tester.pump(const Duration(milliseconds: 120));
          await tester.tap(yamlToggle);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 360));
          expect(tester.takeException(), isNull);

          if (!captureBefore) {
            // Unified floating liquid glass header remains intact on the page behind the sheet.
            expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);

            // Persona & YAML wells use GrassBagFresnelGlassSurface(innerWell: true) with zero raw BoxDecoration borders.
            final personaWell = find.byKey(const ValueKey('preset-detail-persona-well'));
            final yamlWell = find.byKey(const ValueKey('preset-detail-yaml-well'));
            expect(personaWell, findsOneWidget);
            expect(yamlWell, findsOneWidget);

            final personaSurface = tester.widget<GrassBagFresnelGlassSurface>(personaWell);
            final yamlSurface = tester.widget<GrassBagFresnelGlassSurface>(yamlWell);
            expect(personaSurface.innerWell, isTrue);
            expect(personaSurface.elevated, isFalse);
            expect(personaSurface.paintTopSheen, isFalse);
            expect(yamlSurface.innerWell, isTrue);
            expect(yamlSurface.elevated, isFalse);
            expect(yamlSurface.paintTopSheen, isFalse);

            expectNoRawBorderBoxDecoration(tester, personaWell);
            expectNoRawBorderBoxDecoration(tester, yamlWell);
            // Both recessed wells stretch cleanly across the sheet instead of shrink-wrapping.
            expect(tester.getSize(personaWell).width, greaterThan(300));
            expect(tester.getSize(yamlWell).width, greaterThan(300));

            // Built-in module chips use StadiumBorder capsule instead of rigid BorderRadius.circular(8).
            for (final id in ['core-tools', 'git-workflow', 'legacy-search']) {
              final chipFinder = find.byKey(ValueKey('preset-detail-plugin-chip-$id'));
              expect(chipFinder, findsOneWidget);
              final container = tester.widget<Container>(chipFinder);
              expect(container.decoration, isA<ShapeDecoration>());
              final shapeDec = container.decoration! as ShapeDecoration;
              expect(shapeDec.shape, isA<StadiumBorder>());
            }
          }

          await _maybeSaveScreenshot(tester, key, '${tag}_presets_detail_$mode.png');

          // Re-mount a fresh connected page before opening the import sheet so the
          // background async bootstrap doesn't flip the test controller offline.
          final importKey = GlobalKey();
          await pumpPresetsPage(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.frosted,
            key: importKey,
          );

          await tester.tap(find.text('导入本地预设'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 420));
          expect(tester.takeException(), isNull);

          if (!captureBefore) {
            final pickerWell = find.byKey(const ValueKey('preset-import-picker-well'));
            expect(pickerWell, findsOneWidget);
            final pickerSurface = tester.widget<GrassBagFresnelGlassSurface>(pickerWell);
            expect(pickerSurface.innerWell, isTrue);
            expect(pickerSurface.elevated, isFalse);
            expect(pickerSurface.paintTopSheen, isFalse);
            expectNoRawBorderBoxDecoration(tester, pickerWell);
            expect(find.textContaining('DSH'), findsNothing);
          }

          await _maybeSaveScreenshot(tester, importKey, '${tag}_presets_import_$mode.png');

          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
      },
    );

    testWidgets(
      'Liquid, Frosted, and Solid glass tiers keep recessed wells borderless in glass modes and single-hairline in Solid without double-border leaks',
      (tester) async {
        if (captureBefore) return;
        for (final tier in GrassBagGlassTier.values) {
          final key = GlobalKey();
          await pumpPresetsPage(
            tester,
            brightness: Brightness.dark,
            tier: tier,
            key: key,
          );

          await tester.tap(find.text('小码酱'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 420));
          final yamlToggle = find.textContaining('原始 YAML 配置');
          await tester.ensureVisible(yamlToggle);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tap(yamlToggle);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 360));
          expect(tester.takeException(), isNull);

          for (final wellKey in const [
            ValueKey('preset-detail-persona-well'),
            ValueKey('preset-detail-yaml-well'),
          ]) {
            final wellFinder = find.byKey(wellKey);
            expect(wellFinder, findsOneWidget);
            final box = tester.widget<DecoratedBox>(
              find.descendant(of: wellFinder, matching: find.byType(DecoratedBox)).first,
            );
            final shapeDec = box.decoration as ShapeDecoration;
            expect(shapeDec.shape, isA<RoundedSuperellipseBorder>());
            final superShape = shapeDec.shape as RoundedSuperellipseBorder;
            final rimPaint = tester.widget<CustomPaint>(
              find.descendant(of: wellFinder, matching: find.byType(CustomPaint)).first,
            );

            if (tier == GrassBagGlassTier.solid) {
              // Solid mode: single crisp hairline border, zero Fresnel rim painter (no double border).
              expect(superShape.side, isNot(BorderSide.none));
              expect(superShape.side.width, lessThanOrEqualTo(0.6));
              expect(rimPaint.foregroundPainter, isNull);
            } else {
              // Liquid & Frosted: borderless inner well with unified Fresnel rim painter.
              expect(superShape.side, BorderSide.none);
              expect(rimPaint.foregroundPainter, isA<GrassBagFresnelRimPainter>());
            }
          }

          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 380));

          // Also verify the import file picker recessed well across all 3 tiers.
          await tester.tap(find.text('导入本地预设'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 420));
          expect(tester.takeException(), isNull);

          final pickerFinder = find.byKey(const ValueKey('preset-import-picker-well'));
          expect(pickerFinder, findsOneWidget);
          final pickerBox = tester.widget<DecoratedBox>(
            find.descendant(of: pickerFinder, matching: find.byType(DecoratedBox)).first,
          );
          final pickerShape = (pickerBox.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder;
          final pickerRim = tester.widget<CustomPaint>(
            find.descendant(of: pickerFinder, matching: find.byType(CustomPaint)).first,
          );

          if (tier == GrassBagGlassTier.solid) {
            expect(pickerShape.side, isNot(BorderSide.none));
            expect(pickerShape.side.width, lessThanOrEqualTo(0.6));
            expect(pickerRim.foregroundPainter, isNull);
          } else {
            expect(pickerShape.side, BorderSide.none);
            expect(pickerRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
          }

          await tester.binding.handlePopRoute();
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
        }
      },
    );
  });
}
