import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/settings/phone_control_view.dart';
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

class _TestPhoneController extends GrassBagController {
  _TestPhoneController(GrassBagAppState Function(GrassBagAppState base) configure) : super() {
    setGlassTier(GrassBagGlassTier.frosted);
    state = configure(state);
  }

  final List<({String text, String mode})> sentPrompts = [];

  @override
  Future<bool> refreshPermissionsOnly({bool forceProbeAdb = false}) async => true;

  @override
  Future<bool> sendPrompt(
    String text, {
    String mode = 'auto',
    GrassBagAppState? miniAppSource,
    List<Map<String, dynamic>>? references,
    bool includePendingAttachments = true,
    List<ComposerAttachment>? explicitAttachments,
    String? rawSerializedText,
    String? quoteText,
    String? quoteSourceLabel,
    String? quoteTurnId,
    bool preserveClearedQueueToDraft = true,
    void Function(QueueReceipt)? onUnconfirmedQueue,
    bool allowEphemeralRecovery = true,
    String? recoveredBubbleKey,
  }) async {
    sentPrompts.add((text: text, mode: mode));
    return true;
  }
}

ThemeData _buildRealFontTheme(Brightness brightness) {
  final base = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  return base.copyWith(
    textTheme: base.textTheme.apply(
      fontFamily: 'HiraginoSansGB',
      fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
    ),
    primaryTextTheme: base.primaryTextTheme.apply(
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
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('Supplement instruction sanitization & live session steer dispatch', () {
    test('sanitizeSupplementInstruction trims, collapses control chars, and clamps length', () {
      expect(GrassBagController.sanitizeSupplementInstruction('   \n\t  '), isNull);
      expect(GrassBagController.sanitizeSupplementInstruction('\x00\x07\x1F'), isNull);
      expect(
        GrassBagController.sanitizeSupplementInstruction('  改选第二个\n顺丰包邮  '),
        '改选第二个 顺丰包邮',
      );
      final longInput = '补充要求' * 200; // 800 chars > 500
      final clamped = GrassBagController.sanitizeSupplementInstruction(longInput)!;
      expect(clamped.length, 500);
    });

    test('dispatches supplement instruction as steer when phone control session is active & connected',
        () async {
      final ctrl = _TestPhoneController(
        (base) => base.copyWith(
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-phone-1',
          phoneLiveActive: true,
          phoneSupplementInputActive: true,
        ),
      );
      addTearDown(ctrl.dispose);

      // Blank input safely rejected
      final blankOk = await ctrl.handlePhoneSupplementInstruction(
        text: '   ',
        timestampMs: 1000,
      );
      expect(blankOk, isFalse);
      expect(ctrl.sentPrompts, isEmpty);

      // Valid instruction steers the active session immediately
      final ok = await ctrl.handlePhoneSupplementInstruction(
        text: '帮我选顺丰包邮的那家，先别下单',
        timestampMs: 2000,
        sessionId: 'sess-phone-1',
      );
      expect(ok, isTrue);
      expect(ctrl.sentPrompts.length, 1);
      expect(ctrl.sentPrompts.first.text, '帮我选顺丰包邮的那家，先别下单');
      expect(ctrl.sentPrompts.first.mode, 'steer');
      expect(ctrl.state.phoneSupplementInputActive, isFalse);

      // Duplicate rapid submission within 300ms throttled
      final dupOk = await ctrl.handlePhoneSupplementInstruction(
        text: '帮我选顺丰包邮的那家，先别下单',
        timestampMs: 2150,
        sessionId: 'sess-phone-1',
      );
      expect(dupOk, isFalse);
      expect(ctrl.sentPrompts.length, 1);

      // After >= 300ms next instruction dispatches cleanly
      final nextOk = await ctrl.handlePhoneSupplementInstruction(
        text: '顺便帮我截个商品详情图',
        timestampMs: 2400,
        sessionId: 'sess-phone-1',
      );
      expect(nextOk, isTrue);
      expect(ctrl.sentPrompts.length, 2);
      expect(ctrl.sentPrompts.last.mode, 'steer');
    });

    test('gracefully degrades without throwing when disconnected or no active session exists',
        () async {
      final ctrl = _TestPhoneController(
        (base) => base.copyWith(
          connectionPhase: ConnectionPhase.disconnected,
          phoneLiveActive: false,
          isStreaming: false,
        ),
      );
      addTearDown(ctrl.dispose);

      final ok = await ctrl.handlePhoneSupplementInstruction(
        text: '帮我点确认',
        timestampMs: 5000,
      );
      expect(ok, isFalse);
      expect(ctrl.sentPrompts, isEmpty);
      expect(ctrl.state.toast, isNotNull);
      expect(ctrl.state.toast!.text, contains('暂无进行中的任务'));
      expect(ctrl.state.toast!.text.toUpperCase(), isNot(contains('DSH')));
    });
  });

  group('PhoneControlView iOS 27 UI widgets', () {
    testWidgets('renders iOS 27 primitives, live preview, inline supplement bar, and frameless empty audit',
        (tester) async {
      final ctrl = _TestPhoneController(
        (base) => base.copyWith(
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-live',
          phoneLiveActive: true,
          phoneLiveApp: '美团外卖',
          phoneLiveAction: '正在筛选「评分 4.8+」店铺',
          phoneLiveSteps: 4,
          phoneShowEdgeAurora: true,
          phoneShowGestureFx: true,
          nativePermissions: const NativePermissionsStatus(
            accessibilityEnabled: true,
            overlayGranted: true,
            batteryOptIgnored: true,
          ),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appProvider.overrideWith((_) => ctrl)],
          child: MaterialApp(
            theme: _buildRealFontTheme(Brightness.light),
            home: const Scaffold(
              body: SingleChildScrollView(
                padding: EdgeInsets.all(16),
                child: PhoneControlView(isAndroidOverride: true),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(GrassBagNeutralGlassCard), findsWidgets);
      expect(find.byType(GrassBagFrostedIconBadge), findsWidgets);
      expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
      expect(find.text('正在操控手机 · 第 4 步'), findsOneWidget);
      expect(find.text('贴圆角屏幕流光'), findsOneWidget);
      expect(find.text('暂无审计记录'), findsOneWidget);

      // Submit an inline supplemental requirement directly from PhoneControlView
      await tester.enterText(find.byType(CupertinoTextField), '不要辣，备注放门口');
      await tester.tap(find.text('发送'));
      await tester.pumpAndSettle();
      expect(ctrl.sentPrompts.length, 1);
      expect(ctrl.sentPrompts.first.text, '不要辣，备注放门口');
      expect(ctrl.sentPrompts.first.mode, 'steer');
    });

    testWidgets('renders AI takeover card and allows 1-tap hand-back to AI', (tester) async {
      final ctrl = _TestPhoneController(
        (base) => base.copyWith(
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-takeover',
          phoneLiveActive: true,
          phoneLivePaused: true,
          phoneHandoffReason: '遇到图形/滑块验证码，请手动完成后交还 AI',
          phoneLiveApp: '京东',
          phoneLiveSteps: 3,
          nativePermissions: const NativePermissionsStatus(
            accessibilityEnabled: true,
            overlayGranted: true,
            batteryOptIgnored: true,
          ),
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [appProvider.overrideWith((ref) => ctrl)],
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: const Scaffold(
              body: SingleChildScrollView(
                child: PhoneControlView(isAndroidOverride: true),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('需要你接管操作'), findsOneWidget);
      expect(find.text('AI 请求你接管操作'), findsOneWidget);
      expect(find.text('交还 AI 继续'), findsOneWidget);

      await tester.tap(find.text('交还 AI 继续'));
      await tester.pumpAndSettle();
      expect(ctrl.state.phoneLivePaused, isFalse);
      expect(ctrl.state.phoneHandoffReason, isEmpty);
    });
  });

  group('2x High-DPI Visual Comparison Renders (saved when GB_SCREENSHOT_DIR is set)', () {
    final shouldCapture = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').trim().isNotEmpty;

    testWidgets('1) BEFORE | AFTER: Organic Edge Aurora + Top Slim Liquid Glass Capsule',
        (tester) async {
      if (!shouldCapture) return;
      tester.view.physicalSize = const Size(1720, 1940);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _buildRealFontTheme(Brightness.dark),
          home: Scaffold(
            backgroundColor: const Color(0xFF0A0E14),
            body: Center(
              child: RepaintBoundary(
                key: key,
                child: Container(
                  width: 840,
                  height: 932,
                  color: const Color(0xFF0A0E14),
                  padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
                  child: Column(
                    children: [
                      const Row(
                        children: [
                          Expanded(
                            child: _CompareColumnHeader(
                              tag: 'BEFORE',
                              tagColor: Color(0xFFF26B7A),
                              title: '旧版：生硬矩形边光 + 厚重底部黑块胶囊',
                            ),
                          ),
                          SizedBox(width: 16),
                          Expanded(
                            child: _CompareColumnHeader(
                              tag: 'AFTER',
                              tagColor: Color(0xFF5EEAD4),
                              title: '新版：贴圆角有机极光 + 顶部纤薄液态玻璃胶囊',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _PhoneMockFrame(
                              isDark: false,
                              overlay: const _OldGlowAndCapsuleOverlay(),
                              child: const _RealisticTargetAppMock(isDark: false),
                            ),
                            const SizedBox(width: 16),
                            _PhoneMockFrame(
                              isDark: false,
                              overlay: const _NewOrganicGlowAndTopCapsuleOverlay(
                                isDark: false,
                                statusText: '正在操作 · 点击「加入购物车」',
                              ),
                              child: const _RealisticTargetAppMock(isDark: false),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeSaveScreenshot(tester, key, 'phone-control-glow-and-capsule-compare.png');
    });

    testWidgets('2) LIGHT | DARK: Single-Line Liquid Glass Supplement Keyboard Input Dock',
        (tester) async {
      if (!shouldCapture) return;
      tester.view.physicalSize = const Size(1720, 1940);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final key = GlobalKey();
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _buildRealFontTheme(Brightness.dark),
          home: Scaffold(
            backgroundColor: const Color(0xFF0A0E14),
            body: Center(
              child: RepaintBoundary(
                key: key,
                child: Container(
                  width: 840,
                  height: 932,
                  color: const Color(0xFF0A0E14),
                  padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
                  child: Column(
                    children: [
                      const Row(
                        children: [
                          Expanded(
                            child: _CompareColumnHeader(
                              tag: 'LIGHT · 随时补充',
                              tagColor: Color(0xFFF4C57A),
                              title: '单行贴键盘顶边 · 零暗幕不挡上半屏',
                            ),
                          ),
                          SizedBox(width: 16),
                          Expanded(
                            child: _CompareColumnHeader(
                              tag: 'DARK · 输入与反馈',
                              tagColor: Color(0xFF64B5F6),
                              title: '深色液态玻璃层次 · 发送后先收键盘再派发',
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Expanded(
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            _PhoneMockFrame(
                              isDark: false,
                              overlay: const _SupplementKeyboardOverlay(
                                isDark: false,
                                inputText: '帮我改选顺丰包邮的那家，先别付款',
                                showSentFeedbackTop: false,
                              ),
                              child: const _RealisticTargetAppMock(isDark: false),
                            ),
                            const SizedBox(width: 16),
                            _PhoneMockFrame(
                              isDark: true,
                              overlay: const _SupplementKeyboardOverlay(
                                isDark: true,
                                inputText: '把收货备注改成「放驿站即可」',
                                showSentFeedbackTop: true,
                              ),
                              child: const _RealisticTargetAppMock(isDark: true),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeSaveScreenshot(tester, key, 'phone-control-capsule-keyboard-input.png');
    });

    testWidgets('3) BEFORE | AFTER: Flutter PhoneControlView iOS 27 Visual Upgrade',
        (tester) async {
      if (!shouldCapture) return;
      tester.view.physicalSize = const Size(1720, 1940);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final ctrl = _TestPhoneController(
        (base) => base.copyWith(
          connectionPhase: ConnectionPhase.connected,
          activeSessionId: 'sess-demo',
          phoneLiveActive: true,
          phoneLiveApp: '美团外卖',
          phoneLiveAction: '正在筛选「评分 4.8+」店铺',
          phoneLiveSteps: 3,
          phoneShowEdgeAurora: true,
          phoneShowGestureFx: true,
          phoneAutoReturn: true,
          nativePermissions: const NativePermissionsStatus(
            accessibilityEnabled: true,
            overlayGranted: true,
            batteryOptIgnored: true,
          ),
        ),
      );

      final key = GlobalKey();
      final themedLight = _buildRealFontTheme(Brightness.light);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [appProvider.overrideWith((_) => ctrl)],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: themedLight,
            home: Scaffold(
              backgroundColor: const Color(0xFF0A0E14),
              body: Center(
                child: RepaintBoundary(
                  key: key,
                  child: Container(
                    width: 840,
                    height: 932,
                    color: const Color(0xFF0A0E14),
                    padding: const EdgeInsets.fromLTRB(18, 22, 18, 18),
                    child: Column(
                      children: [
                        const Row(
                          children: [
                            Expanded(
                              child: _CompareColumnHeader(
                                tag: 'BEFORE',
                                tagColor: Color(0xFFF26B7A),
                                title: '旧版操作手机页：实色图标块 + 嵌套边框卡片',
                              ),
                            ),
                            SizedBox(width: 16),
                            Expanded(
                              child: _CompareColumnHeader(
                                tag: 'AFTER',
                                tagColor: Color(0xFF5EEAD4),
                                title: '新版 iOS 27 基元：微磨砂徽标 + 流光预览 + 随时补充',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Expanded(
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              _PhoneMockFrame(
                                isDark: false,
                                child: const _LegacyPhoneControlMock(),
                              ),
                              const SizedBox(width: 16),
                              _PhoneMockFrame(
                                isDark: false,
                                child: Container(
                                  color: const Color(0xFFF2F6FB),
                                  child: Stack(
                                    children: [
                                      const Positioned.fill(
                                        child: SingleChildScrollView(
                                          physics: NeverScrollableScrollPhysics(),
                                          padding: EdgeInsets.fromLTRB(14, 72, 14, 18),
                                          child: PhoneControlView(isAndroidOverride: true),
                                        ),
                                      ),
                                      Positioned(
                                        top: 0,
                                        left: 0,
                                        right: 0,
                                        child: GrassBagUnifiedHeader(
                                          title: '操控手机',
                                          tier: GrassBagGlassTier.frosted,
                                          onBack: () {},
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _maybeSaveScreenshot(tester, key, 'phone-control-app-ui-compare.png');
    });
  });
}

// =============================================================================
// Visual Comparison Helper Widgets (Test-only, never shipped in app binary)
// =============================================================================

class _CompareColumnHeader extends StatelessWidget {
  const _CompareColumnHeader({
    required this.tag,
    required this.tagColor,
    required this.title,
  });

  final String tag;
  final Color tagColor;
  final String title;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: tagColor.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: tagColor.withValues(alpha: 0.45), width: 0.8),
          ),
          child: Text(
            tag,
            style: TextStyle(
              fontFamily: 'HiraginoSansGB',
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: tagColor,
            ),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontFamily: 'HiraginoSansGB',
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              color: Color(0xFFD9E3EE),
            ),
          ),
        ),
      ],
    );
  }
}

class _PhoneMockFrame extends StatelessWidget {
  const _PhoneMockFrame({
    required this.child,
    required this.isDark,
    this.overlay,
  });

  final Widget child;
  final bool isDark;
  final Widget? overlay;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 390,
      height: 844,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(42),
        border: Border.all(color: const Color(0xFF2B3544), width: 2.5),
        boxShadow: const [
          BoxShadow(color: Color(0x66000000), blurRadius: 26, offset: Offset(0, 12)),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(39.5),
        child: Stack(
          fit: StackFit.expand,
          children: [
            child,
            if (overlay != null) overlay!,
          ],
        ),
      ),
    );
  }
}

class _RealisticTargetAppMock extends StatelessWidget {
  const _RealisticTargetAppMock({required this.isDark});

  final bool isDark;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF11161F) : const Color(0xFFF6F7F9);
    final card = isDark ? const Color(0xFF1B2330) : Colors.white;
    final fg = isDark ? const Color(0xFFF2F6FA) : const Color(0xFF141B24);
    final sub = isDark ? const Color(0xFF93A3B8) : const Color(0xFF6B7785);
    final border = isDark ? const Color(0x14FFFFFF) : const Color(0x12000000);

    return Container(
      color: bg,
      child: Column(
        children: [
          // Status bar
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 12, 24, 6),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  '23:38',
                  style: TextStyle(
                    fontFamily: 'HiraginoSansGB',
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
                Row(
                  children: [
                    Icon(CupertinoIcons.wifi, size: 13, color: fg),
                    const SizedBox(width: 6),
                    Icon(CupertinoIcons.battery_75_percent, size: 16, color: fg),
                  ],
                ),
              ],
            ),
          ),
          // App search bar (sits well below top safe capsule!)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 46, 16, 12),
            child: Container(
              height: 40,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: card,
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: border),
              ),
              child: Row(
                children: [
                  Icon(CupertinoIcons.search, size: 16, color: sub),
                  const SizedBox(width: 8),
                  Text(
                    '搜索：降噪蓝牙耳机 · 顺丰包邮',
                    style: TextStyle(fontFamily: 'HiraginoSansGB', fontSize: 13, color: sub),
                  ),
                ],
              ),
            ),
          ),
          // Filter chips
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                for (final tag in ['综合推荐', '销量优先', '评分 4.8+', '顺丰包邮'])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: tag == '评分 4.8+'
                            ? const Color(0xFF0A84FF).withValues(alpha: 0.14)
                            : card,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: border),
                      ),
                      child: Text(
                        tag,
                        style: TextStyle(
                          fontFamily: 'HiraginoSansGB',
                          fontSize: 11.5,
                          fontWeight: tag == '评分 4.8+' ? FontWeight.w600 : FontWeight.w400,
                          color: tag == '评分 4.8+' ? const Color(0xFF0A84FF) : sub,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // Product list cards
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                children: [
                  for (final item in const [
                    ('Pro 主动降噪耳机 旗舰版', '顺丰次日达 · 评分 4.9 · 月销 2.4万', '¥ 899', Color(0xFF3B82F6)),
                    ('Studio 头戴式空间音频耳机', '官方旗舰店 · 满减立减 ¥120', '¥ 1,299', Color(0xFF8B5CF6)),
                    ('Air 轻盈半入耳无线耳机', '顺丰包邮 · 30天无忧退换', '¥ 459', Color(0xFF10B981)),
                    ('Hi-Res 金标动圈降噪耳机', '当日发货 · 赠保护壳', '¥ 699', Color(0xFFF59E0B)),
                  ])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 11),
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: card,
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: border),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 64,
                              height: 64,
                              decoration: BoxDecoration(
                                color: item.$4.withValues(alpha: isDark ? 0.22 : 0.12),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: Icon(CupertinoIcons.headphones, size: 28, color: item.$4),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.$1,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: 'HiraginoSansGB',
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: fg,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    item.$2,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontFamily: 'HiraginoSansGB',
                                      fontSize: 11.5,
                                      color: sub,
                                    ),
                                  ),
                                  const SizedBox(height: 6),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        item.$3,
                                        style: const TextStyle(
                                          fontFamily: 'HiraginoSansGB',
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w700,
                                          color: Color(0xFFE05246),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 10,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF0A84FF).withValues(alpha: 0.12),
                                          borderRadius: BorderRadius.circular(999),
                                        ),
                                        child: const Text(
                                          '加入购物车',
                                          style: TextStyle(
                                            fontFamily: 'HiraginoSansGB',
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF0A84FF),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // Bottom tab bar
          Container(
            height: 64,
            padding: const EdgeInsets.only(bottom: 10),
            decoration: BoxDecoration(
              color: card,
              border: Border(top: BorderSide(color: border)),
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceAround,
              children: [
                for (final tab in const [
                  (CupertinoIcons.house_fill, '首页', true),
                  (CupertinoIcons.square_grid_2x2, '分类', false),
                  (CupertinoIcons.cart, '购物车', false),
                  (CupertinoIcons.person, '我的', false),
                ])
                  Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        tab.$1,
                        size: 20,
                        color: tab.$3 ? const Color(0xFF0A84FF) : sub,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        tab.$2,
                        style: TextStyle(
                          fontFamily: 'HiraginoSansGB',
                          fontSize: 10.5,
                          color: tab.$3 ? const Color(0xFF0A84FF) : sub,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Old harsh rectangle teal stroke + bulky bottom dark plastic capsule with 135° diagonal glare.
class _OldGlowAndCapsuleOverlay extends StatelessWidget {
  const _OldGlowAndCapsuleOverlay();

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        // Old thin flat 2.4dp teal/green rectangle border with hardcoded 22px corner mismatch
        IgnorePointer(
          child: Container(
            margin: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: const Color(0xCC27C2BA),
                width: 3.0,
              ),
            ),
          ),
        ),
        // Old bulky 48dp opaque dark capsule covering lower content with diagonal plastic bevel
        Positioned(
          left: 30,
          right: 30,
          bottom: 158,
          child: Container(
            height: 48,
            padding: const EdgeInsets.symmetric(horizontal: 7),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [Color(0xF01C2B38), Color(0xF60E161E)],
              ),
              border: Border.all(color: const Color(0xAA8EC8E8), width: 1.5),
              boxShadow: const [
                BoxShadow(color: Color(0x70000000), blurRadius: 16, offset: Offset(0, 8)),
              ],
            ),
            child: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFF27C2BA).withValues(alpha: 0.25),
                    border: Border.all(color: const Color(0xFF27C2BA), width: 1.6),
                  ),
                  child: const Icon(CupertinoIcons.circle_fill, size: 10, color: Color(0xFF27C2BA)),
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '正在点击「加入购物车」',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'HiraginoSansGB',
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ),
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.white.withValues(alpha: 0.16),
                    border: Border.all(color: Colors.white.withValues(alpha: 0.35)),
                  ),
                  child: const Icon(CupertinoIcons.pause_fill, size: 14, color: Colors.white),
                ),
                const SizedBox(width: 6),
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: const Color(0xFFF26B7A).withValues(alpha: 0.28),
                    border: Border.all(color: const Color(0xFFF26B7A)),
                  ),
                  child: const Icon(CupertinoIcons.stop_fill, size: 13, color: Color(0xFFF26B7A)),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// New Apple Intelligence dual-layer organic rounded-corner screen aurora + sleek 38dp top liquid glass capsule.
class _NewOrganicGlowAndTopCapsuleOverlay extends StatelessWidget {
  const _NewOrganicGlowAndTopCapsuleOverlay({
    required this.isDark,
    required this.statusText,
  });

  final bool isDark;
  final String statusText;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        IgnorePointer(
          child: CustomPaint(
            painter: const _FullScreenOrganicAuroraPainter(
              cornerRadius: 39.5,
              isListening: false,
            ),
          ),
        ),
        // Sleek 38dp Liquid Glass Capsule docked cleanly at top safe zone
        Positioned(
          top: 38,
          left: 34,
          right: 34,
          child: Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(19),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
                child: Container(
                  height: 38,
                  padding: const EdgeInsets.fromLTRB(6, 0, 5, 0),
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(19),
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: isDark
                          ? const [Color(0xCE131D29), Color(0xD80B121B)]
                          : const [Color(0xD8FBFDFF), Color(0xE2EEF4FA)],
                    ),
                    border: Border.all(
                      color: isDark
                          ? Colors.white.withValues(alpha: 0.18)
                          : const Color(0x1E0E1E32),
                      width: 0.75,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: isDark ? 0.34 : 0.12),
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Soft breathing status dot medallion
                      Container(
                        width: 24,
                        height: 24,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFF64B5F6)
                              .withValues(alpha: isDark ? 0.22 : 0.15),
                        ),
                        alignment: Alignment.center,
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: const BoxDecoration(
                            shape: BoxShape.circle,
                            color: Color(0xFF64B5F6),
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                      Flexible(
                        child: Text(
                          statusText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'HiraginoSansGB',
                            fontSize: 12.2,
                            fontWeight: FontWeight.w600,
                            color: isDark ? const Color(0xFFF5F9FC) : const Color(0xFF0F1D26),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      // Keyboard supplement button
                      Container(
                        width: 27,
                        height: 27,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.10)
                              : const Color(0x110E1E32),
                          border: Border.all(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.14)
                                : const Color(0x160E1E32),
                            width: 0.65,
                          ),
                        ),
                        child: Icon(
                          CupertinoIcons.keyboard,
                          size: 13.5,
                          color: isDark ? const Color(0xFFF5F9FC) : const Color(0xFF0F1D26),
                        ),
                      ),
                      const SizedBox(width: 5),
                      // Restrained stop button
                      Container(
                        width: 27,
                        height: 27,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: const Color(0xFFE85D6A).withValues(alpha: isDark ? 0.22 : 0.13),
                          border: Border.all(
                            color: const Color(0xFFE85D6A).withValues(alpha: isDark ? 0.45 : 0.32),
                            width: 0.65,
                          ),
                        ),
                        child: Icon(
                          CupertinoIcons.stop_fill,
                          size: 11,
                          color: isDark ? const Color(0xFFF47B7B) : const Color(0xFFD63E4D),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _FullScreenOrganicAuroraPainter extends CustomPainter {
  const _FullScreenOrganicAuroraPainter({
    required this.cornerRadius,
    required this.isListening,
  });

  final double cornerRadius;
  final bool isListening;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final clipRRect = RRect.fromRectAndRadius(rect, Radius.circular(cornerRadius));
    final colors = isListening
        ? const [
            Color(0xFFF4C57A),
            Color(0xFFFCE7C2),
            Color(0xFFF0A68A),
            Color(0xFFFFF8EE),
            Color(0xFFF4C57A),
          ]
        : const [
            Color(0xFF64B5F6),
            Color(0xFF9B8AFB),
            Color(0xFF5EEAD4),
            Color(0xFFF2F7FF),
            Color(0xFF64B5F6),
          ];

    final shader = SweepGradient(
      colors: colors,
      stops: const [0.0, 0.28, 0.56, 0.80, 1.0],
      transform: const GradientRotation(math.pi * 0.18),
    ).createShader(rect);

    canvas.save();
    canvas.clipRRect(clipRRect);

    // Layer 1: Wide ultra-soft feathered inner glow (22dp, low opacity 0.24)
    final innerGlowPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 22.0
      ..shader = shader
      ..color = Colors.white.withValues(alpha: 0.24)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 15.0);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect.deflate(2.5), Radius.circular(cornerRadius - 2.5)),
      innerGlowPaint,
    );

    // Layer 2: Delicate luminous outer edge rim hugging physical rounded corners (2.8dp)
    final outerRimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.8
      ..shader = shader
      ..color = Colors.white.withValues(alpha: 0.74)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.4);
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect.deflate(1.4), Radius.circular(cornerRadius - 1.4)),
      outerRimPaint,
    );

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _FullScreenOrganicAuroraPainter oldDelegate) =>
      oldDelegate.cornerRadius != cornerRadius || oldDelegate.isListening != isListening;
}

class _SupplementKeyboardOverlay extends StatelessWidget {
  const _SupplementKeyboardOverlay({
    required this.isDark,
    required this.inputText,
    required this.showSentFeedbackTop,
  });

  final bool isDark;
  final String inputText;
  final bool showSentFeedbackTop;

  @override
  Widget build(BuildContext context) {
    final kbBg = isDark ? const Color(0xFF1A1F27) : const Color(0xFFD6DBE3);
    final keyBg = isDark ? const Color(0xFF2D3440) : Colors.white;
    final keyFg = isDark ? const Color(0xFFF3F6FA) : const Color(0xFF141B24);

    return Stack(
      fit: StackFit.expand,
      children: [
        // Warm amber listening organic edge aurora (ZERO dark scrim!)
        IgnorePointer(
          child: CustomPaint(
            painter: const _FullScreenOrganicAuroraPainter(
              cornerRadius: 39.5,
              isListening: true,
            ),
          ),
        ),
        // Optional post-send top capsule confirmation preview badge on dark panel
        if (showSentFeedbackTop)
          const Positioned(
            top: 38,
            left: 56,
            right: 56,
            child: _SentFeedbackTopPill(),
          ),
        // Single-line compact 48dp liquid glass input bar + realistic IME keyboard at bottom
        Align(
          alignment: Alignment.bottomCenter,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Single-line compact Liquid Glass Supplement Input Dock (flush above keyboard!)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(24),
                  child: BackdropFilter(
                    filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                    child: Container(
                      height: 48,
                      padding: const EdgeInsets.fromLTRB(13, 0, 7, 0),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(24),
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: isDark
                              ? const [Color(0xD4141F2C), Color(0xDF0B121B)]
                              : const [Color(0xDEFBFDFF), Color(0xE8EEF4FA)],
                        ),
                        border: Border.all(
                          color: isDark
                              ? Colors.white.withValues(alpha: 0.20)
                              : const Color(0x220E1E32),
                          width: 0.75,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: isDark ? 0.38 : 0.14),
                            blurRadius: 18,
                            offset: const Offset(0, 6),
                          ),
                        ],
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(0xFFF4C57A),
                            ),
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Text(
                              inputText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'HiraginoSansGB',
                                fontSize: 13.2,
                                fontWeight: FontWeight.w500,
                                color: isDark ? const Color(0xFFF5F9FC) : const Color(0xFF0F1D26),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          // Primary Send button
                          Container(
                            width: 31,
                            height: 31,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: const Color(0xFF0D8A86).withValues(alpha: isDark ? 0.35 : 0.92),
                            ),
                            child: const Icon(
                              CupertinoIcons.arrow_up,
                              size: 15,
                              color: Colors.white,
                            ),
                          ),
                          const SizedBox(width: 5),
                          // Compact Close button
                          Container(
                            width: 27,
                            height: 27,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isDark
                                  ? Colors.white.withValues(alpha: 0.10)
                                  : const Color(0x120E1E32),
                            ),
                            child: Icon(
                              CupertinoIcons.xmark,
                              size: 12.5,
                              color: isDark ? const Color(0xFFB2C2CF) : const Color(0xFF495E6D),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              // Realistic System Soft Keyboard Mock
              Container(
                width: double.infinity,
                color: kbBg,
                padding: const EdgeInsets.fromLTRB(5, 8, 5, 22),
                child: Column(
                  children: [
                    // Suggestion bar
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceAround,
                        children: [
                          for (final s in ['先别下单', '换下一家', '截个图给我'])
                            Text(
                              s,
                              style: TextStyle(
                                fontFamily: 'HiraginoSansGB',
                                fontSize: 12.5,
                                color: keyFg.withValues(alpha: 0.84),
                              ),
                            ),
                        ],
                      ),
                    ),
                    _kbRow(['Q', 'W', 'E', 'R', 'T', 'Y', 'U', 'I', 'O', 'P'], keyBg, keyFg),
                    const SizedBox(height: 7),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      child: _kbRow(['A', 'S', 'D', 'F', 'G', 'H', 'J', 'K', 'L'], keyBg, keyFg),
                    ),
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        _specialKey('⇧', 40, keyBg, keyFg),
                        const SizedBox(width: 5),
                        Expanded(
                          child: _kbRow(['Z', 'X', 'C', 'V', 'B', 'N', 'M'], keyBg, keyFg),
                        ),
                        const SizedBox(width: 5),
                        _specialKey('⌫', 40, keyBg, keyFg),
                      ],
                    ),
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        _specialKey('123', 48, keyBg, keyFg),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Container(
                            height: 38,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: keyBg,
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Text(
                              '空格',
                              style: TextStyle(
                                fontFamily: 'HiraginoSansGB',
                                fontSize: 12.5,
                                color: keyFg,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          width: 72,
                          height: 38,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: const Color(0xFF0A84FF),
                            borderRadius: BorderRadius.circular(7),
                          ),
                          child: const Text(
                            '发送',
                            style: TextStyle(
                              fontFamily: 'HiraginoSansGB',
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _kbRow(List<String> letters, Color keyBg, Color keyFg) {
    return Row(
      children: [
        for (var i = 0; i < letters.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            child: Container(
              height: 38,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: keyBg,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                letters[i],
                style: TextStyle(
                  fontFamily: 'HiraginoSansGB',
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  color: keyFg,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _specialKey(String label, double width, Color keyBg, Color keyFg) {
    return Container(
      width: width,
      height: 38,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: keyBg.withValues(alpha: 0.78),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: TextStyle(fontFamily: 'HiraginoSansGB', fontSize: 13, color: keyFg),
      ),
    );
  }
}

class _SentFeedbackTopPill extends StatelessWidget {
  const _SentFeedbackTopPill();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Container(
        height: 34,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(17),
          color: const Color(0xD8111B26),
          border: Border.all(
            color: const Color(0xFF34D399).withValues(alpha: 0.45),
            width: 0.75,
          ),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(CupertinoIcons.checkmark_circle_fill, size: 14, color: Color(0xFF34D399)),
            SizedBox(width: 6),
            Text(
              '发送后自动收起键盘 · ✓ 已补充给 AI',
              style: TextStyle(
                fontFamily: 'HiraginoSansGB',
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                color: Color(0xFF6EE7B7),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FakeIosAppBar extends StatelessWidget {
  const _FakeIosAppBar({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 8),
      child: Row(
        children: [
          const Icon(CupertinoIcons.chevron_back, size: 20, color: Color(0xFF0D8A86)),
          const SizedBox(width: 4),
          const Text(
            '设置',
            style: TextStyle(fontFamily: 'HiraginoSansGB', fontSize: 14, color: Color(0xFF0D8A86)),
          ),
          Expanded(
            child: Text(
              title,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: 'HiraginoSansGB',
                fontSize: 16,
                fontWeight: FontWeight.w700,
                color: Color(0xFF0F1D26),
              ),
            ),
          ),
          const SizedBox(width: 46),
        ],
      ),
    );
  }
}

/// Authentic legacy reconstruction of PhoneControlView BEFORE the iOS 27 upgrade.
class _LegacyPhoneControlMock extends StatelessWidget {
  const _LegacyPhoneControlMock();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: const Color(0xFFEDF4FB),
      child: Column(
        children: [
          const _FakeIosAppBar(title: '操控手机'),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Old Hero Card with solid heavy icon block + boxed inner-well status chip
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(color: const Color(0x240E1E32), width: 1.2),
                      boxShadow: const [
                        BoxShadow(color: Color(0x140E1E32), blurRadius: 12, offset: Offset(0, 4)),
                      ],
                    ),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                color: const Color(0xFF0D8A86),
                                borderRadius: BorderRadius.circular(14),
                              ),
                              child: const Icon(
                                CupertinoIcons.hand_draw_fill,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      const Expanded(
                                        child: Text(
                                          '正在操控手机 · 第 3 步',
                                          style: TextStyle(
                                            fontFamily: 'HiraginoSansGB',
                                            fontSize: 15,
                                            fontWeight: FontWeight.w700,
                                            color: Color(0xFF0F1D26),
                                          ),
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 9,
                                          vertical: 3,
                                        ),
                                        decoration: BoxDecoration(
                                          color: const Color(0x200D8A86),
                                          borderRadius: BorderRadius.circular(999),
                                          border: Border.all(color: const Color(0x440D8A86)),
                                        ),
                                        child: const Text(
                                          '运行中',
                                          style: TextStyle(
                                            fontFamily: 'HiraginoSansGB',
                                            fontSize: 11,
                                            fontWeight: FontWeight.w600,
                                            color: Color(0xFF0D8A86),
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  const Text(
                                    '美团外卖 · 正在筛选「评分 4.8+」店铺',
                                    style: TextStyle(
                                      fontFamily: 'HiraginoSansGB',
                                      fontSize: 12,
                                      color: Color(0xFF6B7E8C),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Row(
                          children: [
                            Expanded(
                              child: Container(
                                height: 38,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: const Color(0xFFF0F4F8),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: const Color(0x280E1E32)),
                                ),
                                child: const Text(
                                  '暂停操控',
                                  style: TextStyle(
                                    fontFamily: 'HiraginoSansGB',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF0F1D26),
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 9),
                            Expanded(
                              child: Container(
                                height: 38,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: const Color(0x1EE04856),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: const Color(0x55E04856)),
                                ),
                                child: const Text(
                                  '紧急急停',
                                  style: TextStyle(
                                    fontFamily: 'HiraginoSansGB',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFFC93B4B),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  // Old solid icon blocks section
                  Container(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: const Color(0x200E1E32)),
                    ),
                    child: Column(
                      children: [
                        for (final row in const [
                          (CupertinoIcons.arrow_uturn_left_circle_fill, Color(0xFF0D8A86), '完成后自动返回', '任务结束后切回 GrassBag'),
                          (CupertinoIcons.rays, Color(0xFF1F87C4), '屏幕边缘光晕', '操控期间在屏幕四周显示状态光晕'),
                          (CupertinoIcons.hand_point_right_fill, Color(0xFF199567), '触控轨迹反馈', '显示点击波纹、滑动轨迹与输入提示'),
                        ])
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                            child: Row(
                              children: [
                                Container(
                                  width: 32,
                                  height: 32,
                                  decoration: BoxDecoration(
                                    color: row.$2,
                                    borderRadius: BorderRadius.circular(9),
                                  ),
                                  child: Icon(row.$1, color: Colors.white, size: 16),
                                ),
                                const SizedBox(width: 11),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        row.$3,
                                        style: const TextStyle(
                                          fontFamily: 'HiraginoSansGB',
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                          color: Color(0xFF0F1D26),
                                        ),
                                      ),
                                      Text(
                                        row.$4,
                                        style: const TextStyle(
                                          fontFamily: 'HiraginoSansGB',
                                          fontSize: 11.5,
                                          color: Color(0xFF6B7E8C),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                CupertinoSwitch(value: true, onChanged: (_) {}),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  // Old boxed audit empty row
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: const Color(0x200E1E32)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 30,
                          height: 30,
                          decoration: BoxDecoration(
                            color: const Color(0x186B7E8C),
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: const Icon(
                            CupertinoIcons.doc_text_search,
                            size: 14,
                            color: Color(0xFF6B7E8C),
                          ),
                        ),
                        const SizedBox(width: 11),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '暂无审计记录',
                                style: TextStyle(
                                  fontFamily: 'HiraginoSansGB',
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF0F1D26),
                                ),
                              ),
                              Text(
                                '读屏、点击或拦截记录会显示在这里',
                                style: TextStyle(
                                  fontFamily: 'HiraginoSansGB',
                                  fontSize: 11.5,
                                  color: Color(0xFF6B7E8C),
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
            ),
          ),
        ],
      ),
    );
  }
}
