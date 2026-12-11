import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:grassbag/ui_adapter/ui_viewport.dart';

Widget _wrapMacApp(
  Widget child, {
  required ProviderContainer container,
  Size size = const Size(1200, 800),
  Brightness brightness = Brightness.dark,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final matTheme = tokens.toMaterialTheme().copyWith(platform: TargetPlatform.macOS);
  return UncontrolledProviderScope(
    container: container,
    child: MediaQuery(
      data: MediaQueryData(size: size, platformBrightness: brightness),
      child: MaterialApp(
        theme: matTheme,
        home: GrassBagGlassTierScope(
          tier: GrassBagGlassTier.frosted,
          child: child,
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  test('ManagedHost.sanitizeDshVersion rejects bogus surface names and scrubs macOS Ubuntu default', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    expect(ManagedHost.sanitizeDshVersion('desktop'), isNull);
    expect(ManagedHost.sanitizeDshVersion('unknown'), isNull);
    expect(ManagedHost.sanitizeDshVersion('lan-bridge'), isNull);
    expect(ManagedHost.sanitizeDshVersion('检测中'), isNull);
    expect(ManagedHost.sanitizeDshVersion('未启动'), isNull);
    expect(ManagedHost.sanitizeDshVersion('0.2.2-rc.5'), '0.2.2-rc.5');

    final scrubbed = ManagedHost.fromJson(const {
      'id': 'local',
      'isLocal': true,
      'name': '本机 Mac',
      'address': 'http://127.0.0.1:3081',
      'dshVersion': 'desktop',
      'dshLatest': 'desktop',
      'containerVersion': 'Ubuntu 24.04.5 · Node 24.22.3',
      'containerLatest': 'Ubuntu 24.04.5 · Node 24.22.3',
    });
    expect(scrubbed.dshVersion, '检测中');
    expect(scrubbed.containerVersion, 'macOS（检测中）');
  });

  testWidgets(
    'macOS Settings split-view centers right-pane detail title and avoids vdesktop/Ubuntu defaults',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.state = ctrl.state.copyWith(
      glassTier: GrassBagGlassTier.solid,
      hosts: [
        ctrl.state.localHost.copyWith(
          dshVersion: 'desktop',
          containerVersion: 'macOS 15.4 (Apple Silicon) · Node 24.1.0',
          lastError: '已发现本机 DSH Desktop（http://127.0.0.1:3081），请粘贴配对链接或令牌完成一次授权',
          lastErrorCode: 'needs_auth',
        ),
      ],
    );

    await tester.pumpWidget(
      _wrapMacApp(
        SettingsPage(
          initialSection: SettingsSection.hosts,
          initialHostDetailId: 'local',
          onOpenWebUi: () {},
        ),
        container: container,
        size: const Size(1200, 800),
      ),
    );
    await tester.pumpAndSettle();

    final titlePillFinder = find.byKey(const ValueKey('settings-detail-title-pill'));
    expect(titlePillFinder, findsOneWidget);

    const metrics = GbViewportMetrics(
      size: Size(1200, 800),
      viewPadding: EdgeInsets.zero,
      platform: GbPlatformKind.macos,
      isMacFullScreen: false,
    );
    final navWidth = metrics.settingsNavWidth;
    final rightPaneCenterX = navWidth + (1200.0 - navWidth) / 2.0;
    final titleRect = tester.getRect(titlePillFinder);
    expect(
      (titleRect.center.dx - rightPaneCenterX).abs(),
      lessThanOrEqualTo(2.0),
      reason: 'Expected right-pane title pill to be centered at x=$rightPaneCenterX, got ${titleRect.center.dx}',
    );

    // Must never render "当前 vdesktop" or Android Ubuntu container string on macOS
    expect(find.textContaining('vdesktop'), findsNothing);
    expect(find.textContaining('Ubuntu 24.04.5'), findsNothing);
    expect(find.text('macOS 15.4 (Apple Silicon) · Node 24.1.0'), findsOneWidget);
    expect(find.text('本机就绪'), findsOneWidget);
    expect(find.text('填写令牌'), findsOneWidget);
    expect(find.text('扫描连接'), findsOneWidget);
  });

  testWidgets(
    'macOS docked sidebar header keeps full GrassBag title unclipped at 280px and 240px',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      tester.view.physicalSize = const Size(1200, 760);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final width in [280.0, 240.0]) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.solid);

      await tester.pumpWidget(
        _wrapMacApp(
          Scaffold(
            body: SizedBox(
              width: width,
              height: 760,
              child: SessionsSidebar(
                isTabletDocked: true,
                dockedWidth: width,
                onOpenTerminal: () {},
                onOpenFeatures: () {},
                onOpenSettings: () {},
                onOpenHostsSettings: () {},
              ),
            ),
          ),
          container: container,
          size: const Size(1200, 760),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      final brandFinder = find.text('GrassBag');
      expect(brandFinder, findsOneWidget);
      final brandRect = tester.getRect(brandFinder);
      expect(
        brandRect.width,
        greaterThanOrEqualTo(60.0),
        reason: 'Brand wordmark should not crush to Gr... at sidebar width $width (got ${brandRect.width})',
      );
      expect(find.byKey(const ValueKey('drawer-temp-chat-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-new-chat-btn')), findsOneWidget);
    }
  });

  testWidgets(
    'macOS composer pill disables GlassGlow spotlight artifact',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      tester.view.physicalSize = const Size(1100, 720);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.frosted);

    final textCtrl = TextEditingController();
    final focusNode = FocusNode();
    addTearDown(() {
      textCtrl.dispose();
      focusNode.dispose();
    });

    await tester.pumpWidget(
      _wrapMacApp(
        Scaffold(
          body: Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposerDock(
              controller: textCtrl,
              focusNode: focusNode,
              onOpenTerminal: () {},
            ),
          ),
        ),
        container: container,
        size: const Size(1100, 720),
      ),
    );
    await tester.pumpAndSettle();

    final pillFinder = find.byKey(const ValueKey('composer-pill'));
    expect(pillFinder, findsOneWidget);
    final pillWidget = tester.widget<GrassBagGlass>(pillFinder);
    expect(pillWidget.interactiveGlow, isFalse);
    expect(
      find.descendant(of: pillFinder, matching: find.byType(GlassGlow)),
      findsNothing,
    );
  });
}
