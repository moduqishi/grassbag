import 'dart:async';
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
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/pending_inbox_sheet.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealMacOsFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) {
      await loader.load();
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
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);

  // Resolve cupertino_icons font from .dart_tool/package_config.json or pub cache.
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
                  : Directory(
                      pkgConfig.parent.uri.resolve(rootUri).toFilePath(),
                    );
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
  if (cupertinoTtf == null) {
    final home = Platform.environment['HOME'] ?? '';
    final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
    if (pubCacheDir.existsSync()) {
      for (final entry in pubCacheDir.listSync()) {
        if (entry is Directory && entry.path.contains('cupertino_icons-')) {
          final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
          if (File(candidate).existsSync()) {
            cupertinoTtf = candidate;
            break;
          }
        }
      }
    }
  }
  if (cupertinoTtf != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
  }
}

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

Future<void> _maybeCaptureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_U8_CAPTURE_DIR']?.trim() ?? '';
  if (dir.isEmpty) return;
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
    await File('${outDir.path}/$filename').writeAsBytes(data.buffer.asUint8List());
  });
}

Widget _wrapTestApp(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  bool useRealFonts = false,
}) {
  final baseTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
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
      ),
    ),
  );
}

class _InboxSheetHost extends ConsumerStatefulWidget {
  const _InboxSheetHost();

  @override
  ConsumerState<_InboxSheetHost> createState() => _InboxSheetHostState();
}

class _InboxSheetHostState extends ConsumerState<_InboxSheetHost> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(showPendingInboxSheet(context, ref));
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final codeBg = t.isDark
        ? const Color(0xFF0E1726)
        : const Color(0xFFF1F6FC);
    final userBubbleBg = t.isDark
        ? const Color(0xFF1A4B76)
        : const Color(0xFFD9EEFF);
    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: Stack(
          fit: StackFit.expand,
          children: [
            // Soft colorful atmospheric orbs so live BackdropFilter refraction is unmistakable
            Positioned(
              top: 120,
              left: -30,
              child: Container(
                width: 240,
                height: 240,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      t.primary.withValues(alpha: t.isDark ? 0.34 : 0.24),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: 180,
              right: -24,
              child: Container(
                width: 260,
                height: 260,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      t.dusk.withValues(alpha: t.isDark ? 0.32 : 0.22),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            Positioned(
              bottom: 40,
              left: 40,
              child: Container(
                width: 220,
                height: 220,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      t.ok.withValues(alpha: t.isDark ? 0.24 : 0.18),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
            // Realistic active colorful chat scene behind the open Liquid Glass Inbox sheet
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: t.isDark
                                ? Colors.white.withValues(alpha: 0.10)
                                : Colors.white.withValues(alpha: 0.78),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            CupertinoIcons.line_horizontal_3,
                            size: 16,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            decoration: ShapeDecoration(
                              color: t.isDark
                                  ? Colors.white.withValues(alpha: 0.10)
                                  : Colors.white.withValues(alpha: 0.78),
                              shape: const StadiumBorder(),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    color: t.ok,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Flexible(
                                  child: Text(
                                    '发布流水线校验 · Mac Studio',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                      color: t.text,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Container(
                          width: 36,
                          height: 36,
                          decoration: BoxDecoration(
                            color: t.primary.withValues(alpha: 0.22),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            CupertinoIcons.tray_fill,
                            size: 16,
                            color: t.primary,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 18),
                    Align(
                      alignment: Alignment.centerRight,
                      child: Container(
                        constraints: const BoxConstraints(maxWidth: 270),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: userBubbleBg,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Text(
                          '请运行收件箱与权限中心的 Golden 回归，并检查液态玻璃透底层次。',
                          style: TextStyle(
                            fontSize: 13.2,
                            height: 1.42,
                            color: t.text,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    // Colorful syntax-highlighted code block shining through the sheet below
                    Container(
                      padding: const EdgeInsets.all(13),
                      decoration: BoxDecoration(
                        color: codeBg,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: t.primary.withValues(alpha: 0.22),
                          width: 0.8,
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: t.warn.withValues(alpha: 0.22),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                                child: Text(
                                  'dart · liquid_glass',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.warn,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: t.ok.withValues(alpha: 0.20),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                                child: Text(
                                  '24pt blur',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.ok,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 9),
                          Text.rich(
                            TextSpan(
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.8,
                                height: 1.48,
                              ),
                              children: [
                                TextSpan(
                                  text: 'BackdropFilter',
                                  style: TextStyle(color: t.primaryHi),
                                ),
                                TextSpan(
                                  text: '(filter: ImageFilter.',
                                  style: TextStyle(color: t.text2),
                                ),
                                TextSpan(
                                  text: 'blur',
                                  style: TextStyle(color: t.warn),
                                ),
                                TextSpan(
                                  text: '(sigmaX: 24, sigmaY: 24),\n  child: ',
                                  style: TextStyle(color: t.text2),
                                ),
                                TextSpan(
                                  text: 'GrassBagFresnelGlassSurface',
                                  style: TextStyle(color: t.ok),
                                ),
                                TextSpan(
                                  text: '(paintTopSheen: false))',
                                  style: TextStyle(color: t.dusk),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    // Colorful live AI tool-call result cards lower down so both populated & empty sheets refract rich real UI
                    Row(
                      children: [
                        Expanded(
                          child: Container(
                            height: 104,
                            padding: const EdgeInsets.all(13),
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  t.primary.withValues(
                                    alpha: t.isDark ? 0.34 : 0.24,
                                  ),
                                  t.dusk.withValues(
                                    alpha: t.isDark ? 0.30 : 0.20,
                                  ),
                                ],
                              ),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Icon(
                                  CupertinoIcons.sparkles,
                                  size: 18,
                                  color: t.primaryHi,
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '静态分析',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: t.text2,
                                      ),
                                    ),
                                    Text(
                                      '0 Issues',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w700,
                                        color: t.text,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Container(
                            height: 104,
                            padding: const EdgeInsets.all(13),
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  t.ok.withValues(
                                    alpha: t.isDark ? 0.30 : 0.22,
                                  ),
                                  t.warn.withValues(
                                    alpha: t.isDark ? 0.28 : 0.20,
                                  ),
                                ],
                              ),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Icon(
                                  CupertinoIcons.checkmark_shield_fill,
                                  size: 18,
                                  color: t.ok,
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '回归测试',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: t.text2,
                                      ),
                                    ),
                                    Text(
                                      '131 Passed',
                                      style: TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.w700,
                                        color: t.text,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const Spacer(),
                    // Bottom rich color stripe so compact empty sheet also clearly refracts backdrop
                    Container(
                      height: 140,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                          colors: [
                            t.primary.withValues(alpha: t.isDark ? 0.36 : 0.26),
                            t.dusk.withValues(alpha: t.isDark ? 0.34 : 0.24),
                            t.ok.withValues(alpha: t.isDark ? 0.28 : 0.20),
                          ],
                        ),
                        borderRadius: BorderRadius.circular(24),
                      ),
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['GB_U8_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_U8_CAPTURE_STAGE']?.trim() ?? '';
  final isBeforeCapture = captureStage == 'before';
  final useRealFonts = captureDir.isNotEmpty;

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R5-U8 Pending Inbox iOS 27 Liquid Glass Polish', () {
    testWidgets(
      'Pending Inbox sheet light & dark: populated approvals/questions/jobs + frameless emerald empty state',
      (tester) async {
        if (useRealFonts) {
          await tester.runAsync(_loadRealMacOsFontsForScreenshots);
        }
        _configurePhoneViewport(tester);

        Future<void> pumpInboxPair({
          required Brightness brightness,
          required String suffix,
        }) async {
          // 1. Populated Pending Inbox (390x844 @2x)
          {
            final container = ProviderContainer();
            addTearDown(container.dispose);
            final ctrl = container.read(appProvider.notifier);
            final runtimeModuleWireKind = ctrl.state.kernel
                .wireKindForInteraction(InteractionKind.runtimeModuleApproval);

            ctrl.state = ctrl.state.copyWith(
              glassTier: GrassBagGlassTier.frosted,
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
                    'command': 'flutter test test/ui_polish_inbox_permissions_golden_test.dart',
                    'file_path': 'app/test/ui_polish_inbox_permissions_golden_test.dart',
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
                      {'id': 'q1', 'question': '是否将默认收件箱分组切换为紧凑平透视图？'},
                    ],
                  },
                ),
              ],
              jobs: const [
                BackgroundJobRecord(
                  id: 'job-fail-1',
                  command: 'node scripts/verify_repo_invariants.mjs',
                  cwd: '/workspace/grassbag',
                  status: 'failed',
                  startedAtLabel: '2 分钟前',
                  outputLines: ['Rule check failed'],
                ),
              ],
            );

            final key = GlobalKey();
            await tester.pumpWidget(
              _wrapTestApp(
                const _InboxSheetHost(),
                container: container,
                boundaryKey: key,
                brightness: brightness,
                useRealFonts: useRealFonts,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 360));

            expect(tester.takeException(), isNull);
            expect(find.text('待处理收件箱'), findsOneWidget);
            expect(find.text('待审批操作'), findsOneWidget);
            expect(find.text('待回答提问'), findsOneWidget);
            expect(find.text('失败的后台任务'), findsOneWidget);
            expect(find.text('仅本次允许'), findsNWidgets(2));
            expect(find.text('拒绝'), findsNWidgets(2));
            expect(find.text('前往回答'), findsOneWidget);

            if (!isBeforeCapture) {
              expect(
                find.byKey(const ValueKey('inbox-live-backdrop-filter')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-approvals-group')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-approval-card-int-appr-bash')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-approval-card-int-appr-module')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-code-snippet-int-appr-bash')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-question-card-int-q-theme')),
                findsOneWidget,
              );
              expect(
                find.byKey(const ValueKey('inbox-job-card-job-fail-1')),
                findsOneWidget,
              );
              expect(find.text('查看对话'), findsNWidgets(2));
              expect(find.text('本会话允许'), findsOneWidget);
              // Ensure the 3rd card ("前往回答") is completely visible inside the 390x844 viewport with zero bottom clipping.
              final answerRect = tester.getRect(find.text('前往回答'));
              expect(answerRect.bottom, lessThan(800.0));

              // Native luminous GrassBagFresnelGlassSurface on the sheet shell (zero innerWell, zero dirty shadow, zero top glare).
              final sheetSurface = find.byKey(
                const ValueKey('inbox-sheet-glass-surface'),
              );
              expect(sheetSurface, findsOneWidget);
              final surfaceWidget =
                  tester.widget<GrassBagFresnelGlassSurface>(sheetSurface);
              expect(surfaceWidget.innerWell, isFalse);
              expect(surfaceWidget.elevated, isFalse);
              expect(surfaceWidget.paintTopSheen, isFalse);
            }

            await _maybeCaptureBoundaryPng(tester, key, 'inbox_list_$suffix.png');
          }

          // 2. Empty Pending Inbox "全部已处理" (390x844 @2x)
          {
            final container = ProviderContainer();
            addTearDown(container.dispose);
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = ctrl.state.copyWith(
              glassTier: GrassBagGlassTier.frosted,
              connectionPhase: ConnectionPhase.connected,
              pendingInteractions: const [],
              jobs: const [],
              pendingOutbox: const [],
            );

            final key = GlobalKey();
            await tester.pumpWidget(
              _wrapTestApp(
                const _InboxSheetHost(),
                container: container,
                boundaryKey: key,
                brightness: brightness,
                useRealFonts: useRealFonts,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 360));

            expect(tester.takeException(), isNull);
            expect(find.text('全部已处理'), findsOneWidget);
            expect(find.text('暂无待处理项。'), findsOneWidget);

            if (!isBeforeCapture) {
              final emptyState = find.byType(GrassBagFramelessEmptyState);
              expect(emptyState, findsOneWidget);
              final badgeFinder = find.descendant(
                of: emptyState,
                matching: find.byType(GrassBagFrostedIconBadge),
              );
              expect(badgeFinder, findsOneWidget);
              expect(tester.getSize(badgeFinder), const Size(70, 70));
            }

            await _maybeCaptureBoundaryPng(tester, key, 'inbox_empty_$suffix.png');
          }
        }

        await pumpInboxPair(brightness: Brightness.dark, suffix: 'dark');
        await pumpInboxPair(brightness: Brightness.light, suffix: 'light');
      },
    );
  });
}
